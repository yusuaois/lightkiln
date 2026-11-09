import 'dart:async';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import '../../services/sr/sr_service.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/document/document.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/watermark_config.dart';
import '../../native/raw_bridge.dart';
import '../../services/image/image_loader.dart';
import '../../services/image/source_probe.dart';
import '../graph/pass_manifest.dart';
import '../graph/purpose_table.dart';
import '../graph/render_executor.dart';
import '../graph/shader_registry.dart';
import '../graph/v2/doc_executor.dart';
import '../graph/v2/doc_purposes.dart';
import '../pixel_convert.dart';
import 'exif_writer.dart';
import 'export_template.dart';
import 'watermark_exporter.dart';

enum ExportFormat { png, jpeg }

extension ExportFormatExt on ExportFormat {
  String get extension => switch (this) {
    ExportFormat.png => 'png',
    ExportFormat.jpeg => 'jpg',
  };
}

typedef ExportProgress = void Function(double fraction, String stage);

/// 水印边框合成（[WatermarkExporter.composite] 的签名）
typedef WatermarkCompositor =
    Future<ui.Image> Function({
      required ui.Image fullResImage,
      required WatermarkConfig config,
      required RawMetadata? metadata,
    });

/// 取消检查回调：返回 true 表示该任务已被取消，应中止
typedef CancelCheck = bool Function();

/// 导出被取消时抛出
class ExportCancelledException implements Exception {
  const ExportCancelledException();
  @override
  String toString() => 'ExportCancelledException';
}

/// 全分辨率导出
///
/// 解码 → 转 8-bit sRGB → [Purpose.export] 渲染（与预览同一张渲染图，降噪也是同一个 GPU
/// 节点）→ 超分 → 水印 → 编码 → 写文件。任何一步失败整个任务失败，不导出缺效果的图
///
/// LUT、曲线：执行器按本图 params 里的 LUT 名和曲线解析
///
/// 中断：[isCancelled] 在各阶段之间检查；命中则抛 [ExportCancelledException]
/// 中断粒度为阶段间（解码后 / 渲染后 / 编码后），最坏等当前阶段结束
class Exporter {
  Exporter._();

  static void _checkCancel(CancelCheck? isCancelled) {
    if (isCancelled?.call() ?? false) throw const ExportCancelledException();
  }

  static Future<File> exportFullRes({
    required String inputPath,
    required String outputDir,
    required String filenameTemplate,
    required int seq,
    required Set<String> usedNames,
    required ExportFormat format,
    required ShaderRegistry shaders,
    required AdjustmentParams params,
    int jpegQuality = 95,
    bool writeExif = true,
    ExportProgress? onProgress,
    CancelCheck? isCancelled,
    WatermarkConfig? watermarkConfig,

    /// 超分服务，测试时换成假的；默认 [SrService.instance]
    SrService? srService,

    /// 这次导出的清单（渲染图 + 导出阶段）
    void Function(PassManifest manifest)? onManifest,

    /// 水印合成，测试时换成假的；默认 [WatermarkExporter.composite]
    @visibleForTesting WatermarkCompositor? watermarkCompositor,
  }) async {
    _checkCancel(isCancelled);
    onProgress?.call(0.05, tr('exportDecodingImage'));

    final ui.Image sourceImage;
    final RawMetadata metadata;

    if (RawFormats.isStandard(inputPath)) {
      final (image, meta) = await ImageLoader.decodeFull(inputPath);
      sourceImage = image;
      metadata = meta;
    } else {
      // RAW：解码 16-bit linear → 8-bit sRGB
      final raw = await RawBridge.decodeFull(inputPath);
      metadata = raw.metadata;
      onProgress?.call(0.40, tr('exportTransformingColorSpace'));
      sourceImage = await PixelConvert.rawToImage(raw);
    }

    final RenderResult result;
    try {
      _checkCancel(isCancelled); // 解码后检查点
      onProgress?.call(0.80, tr('exportRenderingImage'));
      result = await RenderExecutor.renderOnce(
        shaders,
        RenderRequest(
          document: params,
          purpose: Purpose.export,
          source: sourceImage,
        ),
      );
    } finally {
      // 源图渲染后即可释放
      sourceImage.dispose();
    }
    // 导出的渲染图必须与同一份文档在预览里的渲染图一致（只差 LOD）
    assert(
      result.manifest.sameGraphAs(
        RenderExecutor.plan(params, Purpose.viewport),
      ),
      '导出清单与预览清单不一致：${result.manifest}',
    );
    return _finish(
      output: result.image,
      srEnabled: params.srEnabled,
      onStages: (stages) {
        final manifest = result.manifest.withOutputStages(stages);
        dev.log('[Export] $manifest');
        onManifest?.call(manifest);
      },
      inputPath: inputPath,
      outputDir: outputDir,
      filenameTemplate: filenameTemplate,
      seq: seq,
      usedNames: usedNames,
      format: format,
      metadata: metadata,
      jpegQuality: jpegQuality,
      writeExif: writeExif,
      onProgress: onProgress,
      isCancelled: isCancelled,
      watermarkConfig: watermarkConfig,
      srService: srService,
      watermarkCompositor: watermarkCompositor,
    );
  }

  /// 5c 起 app 的导出：新管线（[DocPurpose.export]，与预览同一张渲染图，源图是全尺寸 AHD 解码）。
  ///
  /// [document] 为 null（没编辑过、没打开过的图）时按解码出的网格导出原图；文档记录的网格与
  /// 这次解码不符（Q8 只读）时按比例换过来导出，与预览显示的一致。其余与 [exportFullRes] 相同：
  /// 渲染 → 超分 → 水印 → 编码 → 写文件，任何一步失败整个任务失败
  static Future<File> exportDocument({
    required String inputPath,
    required String outputDir,
    required String filenameTemplate,
    required int seq,
    required Set<String> usedNames,
    required ExportFormat format,
    required ShaderRegistry shaders,
    required EditDocument? document,
    int jpegQuality = 95,
    bool writeExif = true,
    ExportProgress? onProgress,
    CancelCheck? isCancelled,
    WatermarkConfig? watermarkConfig,
    SrService? srService,

    /// 这次导出的清单（渲染图 + 导出阶段）
    void Function(DocManifest manifest)? onManifest,
    @visibleForTesting WatermarkCompositor? watermarkCompositor,
  }) async {
    _checkCancel(isCancelled);
    onProgress?.call(0.05, tr('exportDecodingImage'));

    final ui.Image sourceImage;
    final RawMetadata metadata;
    final SourceInfo grid;
    if (RawFormats.isStandard(inputPath)) {
      final (image, meta) = await ImageLoader.decodeFull(inputPath);
      sourceImage = image;
      metadata = meta;
      grid =
          meta.standardSourceInfo() ?? SourceInfo(image.width, image.height);
    } else {
      final raw = await RawBridge.decodeFull(inputPath);
      metadata = raw.metadata;
      onProgress?.call(0.40, tr('exportTransformingColorSpace'));
      sourceImage = await PixelConvert.rawToImage(raw);
      grid =
          metadata.rawSourceInfo(
            librawVersion: SourceProbe.librawVersion(),
            demosaic: Demosaic.ahd,
          ) ??
          SourceInfo(sourceImage.width, sourceImage.height);
    }

    var doc = document ?? EditDocument.original(grid);
    if (!doc.source.sameGrid(grid)) doc = doc.retarget(grid);

    final DocRenderResult result;
    try {
      _checkCancel(isCancelled); // 解码后检查点
      onProgress?.call(0.80, tr('exportRenderingImage'));
      result = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.export,
          source: CanonicalSource(sourceImage, doc.source),
        ),
      );
    } finally {
      // 源图渲染后即可释放
      sourceImage.dispose();
    }
    // 导出的渲染图必须与同一份文档在预览里的渲染图一致（只差 LOD）
    assert(
      result.manifest.sameGraphAs(
        DocRenderExecutor.plan(doc, DocPurpose.viewport),
      ),
      '导出清单与预览清单不一致：${result.manifest}',
    );
    return _finish(
      output: result.image,
      srEnabled: doc.output.srEnabled,
      onStages: (stages) {
        final manifest = result.manifest.withOutputStages(stages);
        dev.log('[Export] $manifest');
        onManifest?.call(manifest);
      },
      inputPath: inputPath,
      outputDir: outputDir,
      filenameTemplate: filenameTemplate,
      seq: seq,
      usedNames: usedNames,
      format: format,
      metadata: metadata,
      jpegQuality: jpegQuality,
      writeExif: writeExif,
      onProgress: onProgress,
      isCancelled: isCancelled,
      watermarkConfig: watermarkConfig,
      srService: srService,
      watermarkCompositor: watermarkCompositor,
    );
  }

  /// 渲染之后的导出阶段：超分 → 水印 → 编码 → 写文件。[output] 归这里所有
  static Future<File> _finish({
    required ui.Image output,
    required bool srEnabled,
    required void Function(List<String> stages) onStages,
    required String inputPath,
    required String outputDir,
    required String filenameTemplate,
    required int seq,
    required Set<String> usedNames,
    required ExportFormat format,
    required RawMetadata metadata,
    required int jpegQuality,
    required bool writeExif,
    required ExportProgress? onProgress,
    required CancelCheck? isCancelled,
    required WatermarkConfig? watermarkConfig,
    required SrService? srService,
    required WatermarkCompositor? watermarkCompositor,
  }) async {
    final outputStages = <String>[];
    var outputHandedOver = false;

    try {
      _checkCancel(isCancelled); // 渲染后检查点

      // 超分辨率后处理
      ui.Image finalOutput = output;
      if (srEnabled) {
        _checkCancel(isCancelled);
        onProgress?.call(0.83, tr('exportSuperRes'));

        // 另一个导出的超分还在跑时排队等待；失败抛 SrFailedException，
        // 让任务失败，不导出没有超分的图
        final ui.Image upscaled;
        try {
          upscaled = await (srService ?? SrService.instance).upscaleFull(
            source: output,
            onProgress: (p) {
              onProgress?.call(0.83 + p * 0.07, tr('exportSuperRes'));
            },
            isCancelled: isCancelled,
          );
        } on SrCancelledException {
          throw const ExportCancelledException();
        }
        output.dispose();
        outputHandedOver = true;
        finalOutput = upscaled;
        outputStages.add('superResolution');
      }

      // 水印边框合成：失败让任务失败，不导出没有水印的图
      if (watermarkConfig != null && watermarkConfig.enabled) {
        onProgress?.call(0.85, tr("exportWatermarkBorder"));
        final ui.Image composited;
        try {
          composited = await (watermarkCompositor ?? WatermarkExporter.composite)(
            fullResImage: finalOutput,
            config: watermarkConfig,
            metadata: metadata,
          );
        } catch (_) {
          if (outputHandedOver) finalOutput.dispose();
          rethrow;
        }
        finalOutput.dispose();
        outputHandedOver = true;
        finalOutput = composited;
        outputStages.add('watermark');
      }
      outputStages.add('encode:${format.extension}');
      onStages(outputStages);
      outputHandedOver = true;

      try {
        // 文件名：模板 + metadata + 去重
        final base = ExportTemplate.apply(
          template: filenameTemplate,
          originalName: ExportTemplate.stripExtension(p.basename(inputPath)),
          seq: seq,
          metadata: metadata,
          outWidth: finalOutput.width,
          outHeight: finalOutput.height,
        );
        final filename = ExportTemplate.ensureUnique(
          base: base,
          extension: format.extension,
          used: usedNames,
        );
        final outputPath = p.join(outputDir, filename);

        final writeMeta =
            !(watermarkConfig?.enabled ?? false) &&
            writeExif &&
            _hasValidMetadata(metadata);
        final bytes = await _encode(
          finalOutput,
          format,
          jpegQuality,
          writeMeta ? metadata : null,
        );

        _checkCancel(isCancelled); // 编码后检查点（写文件前）

        onProgress?.call(0.95, tr('writingFile'));
        final file = File(outputPath);
        await file.writeAsBytes(bytes);
        onProgress?.call(1.0, tr('completed'));
        return file;
      } finally {
        finalOutput.dispose();
      }
    } catch (_) {
      // 超分 / 水印之前失败时，output 还没有交给下一步
      if (!outputHandedOver) output.dispose();
      rethrow;
    }
  }

  static bool _hasValidMetadata(RawMetadata m) =>
      m.cameraModel.trim().isNotEmpty ||
      m.cameraMake.trim().isNotEmpty ||
      m.iso > 0 ||
      m.timestamp != null;

  static Future<Uint8List> _encode(
    ui.Image output,
    ExportFormat format,
    int jpegQuality,
    RawMetadata? exifMetadata,
  ) async {
    switch (format) {
      case ExportFormat.png:
        final bd = await output.toByteData(format: ui.ImageByteFormat.png);
        return bd!.buffer.asUint8List();
      case ExportFormat.jpeg:
        final bd = await output.toByteData(format: ui.ImageByteFormat.rawRgba);
        final w = output.width, h = output.height;
        final buffer = bd!.buffer;
        return Isolate.run(() {
          final image = img_pkg.Image.fromBytes(
            width: w,
            height: h,
            bytes: buffer,
            order: img_pkg.ChannelOrder.rgba,
          );
          if (exifMetadata != null) {
            writeExifToImage(image, exifMetadata);
          }
          return img_pkg.encodeJpg(image, quality: jpegQuality);
        });
    }
  }
}
