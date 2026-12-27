import 'dart:async';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import '../../services/sr/sr_service.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/document/document.dart';
import '../../core/models/watermark_config.dart';
import '../../native/raw_bridge.dart';
import '../../services/image/image_loader.dart';
import '../../services/image/raw_full_decode.dart';
import '../../services/image/source_probe.dart';
import '../gpu_limits.dart';
import '../graph/shader_registry.dart';
import '../graph/v2/doc_executor.dart';
import '../graph/v2/doc_purposes.dart';
import '../source_pixels.dart';
import '../tiles/tile_id.dart';
import 'exif_writer.dart';
import 'export_pixels.dart';
import '../../persistence/new_file.dart';
import 'export_template.dart';
import 'png_encoder.dart';
import 'watermark_exporter.dart';

enum ExportFormat { png, jpeg }

extension ExportFormatExt on ExportFormat {
  String get extension => switch (this) {
    ExportFormat.png => 'png',
    ExportFormat.jpeg => 'jpg',
  };
}

typedef ExportProgress = void Function(double fraction, String stage);

/// 水印边框合成（[WatermarkExporter.composite] 的签名）：[image] 不由它释放，返回新分配的画布
typedef WatermarkCompositor =
    Future<ExportPixels> Function({
      required ExportPixels image,
      required WatermarkConfig config,
      required RawMetadata? metadata,
      bool Function()? isCancelled,
    });

/// 取消检查回调：返回 true 表示该任务已被取消，应中止
typedef CancelCheck = bool Function();

/// 导出被取消时抛出
class ExportCancelledException implements Exception {
  const ExportCancelledException();
  @override
  String toString() => 'ExportCancelledException';
}

/// 导出逐块渲染时一块的边长上限（输出层的像素）。
///
/// 手机（2304FPN6DC，Impeller）上量的（`docs/plan/06-stage6-plan.md`「6f 的选型」）：成本由 pass 数和笔画的
/// draw 数决定，不是像素数。512 的 tile 每块都要把十几个 pass 跑一遍，24MP 带 500 笔的文档 6.9–7.3 s；2048 的
/// 块 2.9 s，比整图一次渲染（3.1–3.4 s）还快，可用内存只降 0.3–0.5 GB（整图降 1.4–1.6 GB，2000 笔时整图直接
/// 失败）；4096 的块不更快，内存多用两倍
const int kExportBlockEdge = 2048;

/// 全分辨率导出
///
/// 解码 → 转 8-bit sRGB → [DocPurpose.export] 渲染（与预览同一张渲染图）→ 超分 → 水印 → 编码 →
/// 写文件。任何一步失败整个任务失败，不导出缺效果的图。超分要的内存超过系统此刻的可用内存时不开始
/// （[SrInsufficientMemoryException]），同样是任务失败
///
/// 渲染逐块进行（阶段 6 子步骤 f）：输出层分成不超过 [kExportBlockEdge] 的块，每块渲染完读回、拷进一块 CPU
/// 缓冲（[ExportPixels]），显存里除了源图只有一块的中间结果；之后的超分、水印、编码都在这块缓冲上做，不再有
/// 整幅输出那么大的纹理，所以输出可以超过 GPU 的最大纹理边长。任何一块失败整次导出失败，不会写出拼了一半的图
///
/// LUT、曲线：执行器按文档里的 LUT 名和曲线解析
///
/// 中断：[isCancelled] 在各阶段之间、渲染的节点之间、水印的块之间检查；命中则抛 [ExportCancelledException]。
/// 取消、失败时中间结果（源图、块的纹理、CPU 缓冲）都已释放
class Exporter {
  Exporter._();

  /// 测试用：代替 [kExportBlockEdge]（小图上也能测到多块）。null = 按常量和最大纹理边长
  @visibleForTesting
  static int? debugBlockEdge;

  /// 上一次 [renderPixels] 分了几块（测试用）
  @visibleForTesting
  static int debugLastBlocks = 0;

  static void _checkCancel(CancelCheck? isCancelled) {
    if (isCancelled?.call() ?? false) throw const ExportCancelledException();
  }

  /// app 的导出（[DocPurpose.export]，与预览同一张渲染图，源图是全尺寸 AHD 解码）。
  ///
  /// [document] 为 null（没编辑过、没打开过的图）时按解码出的网格导出原图；文档记录的网格与
  /// 这次解码不符（Q8 只读）时按比例换过来导出，与预览显示的一致。渲染 → 超分 → 水印 → 编码 →
  /// 写文件，任何一步失败整个任务失败
  static Future<File> exportDocument({
    required String inputPath,
    required String outputDir,
    required String filenameTemplate,
    required int seq,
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
    // 开了超分：先看内存够不够（SrService.estimateFullBytes，与输出的像素数成正比）。明显不够时不必先花时间
    // 解码、渲染；真正开始超分之前 SrService 还会再查一次（那时渲染结果已经占着内存）。不够时抛
    // SrInsufficientMemoryException，任务失败：不导出没有超分的图，也不等系统来杀进程
    if (document != null && document.output.srEnabled) {
      final size = document.chain.outputSize;
      (srService ?? SrService.instance).ensureMemoryFor(size.width, size.height);
    }
    onProgress?.call(0.05, tr('exportDecodingImage'));

    // 源图：标准图是一整张图；RAW 是内存里的全尺寸像素（阶段 6 子步骤 g），渲染每一块时只上传它要读的那一块
    ui.Image? sourceImage;
    SourcePixels? sourcePixels;
    final RawMetadata metadata;
    final SourceInfo grid;
    if (RawFormats.isStandard(inputPath)) {
      final (image, meta) = await ImageLoader.decodeFull(inputPath);
      sourceImage = image;
      metadata = meta;
      grid =
          meta.standardSourceInfo() ?? SourceInfo(image.width, image.height);
    } else {
      // 原生侧直接出 8 位 sRGB（AHD），像素留在原生内存里：16 位的解码结果（61MP 是 366 MB）不进 Dart 堆，
      // 也没有整幅的全尺寸纹理（61MP 在 Android 上实际占约 0.5 GB，而且某一边可以超过最大纹理边长）
      // 经过全进程的全尺寸解码名额（Android 上同一时刻只有一次在解，`RawDecodeSlot`）：界面那边正在解的等它
      // 解完；界面那边空闲时取回像素的那一次让给导出
      final raw = await RawFullDecoder.decode(inputPath, ahd: true, preemptsIdle: true).result;
      sourcePixels = raw.pixels;
      metadata = raw.metadata;
      onProgress?.call(0.40, tr('exportTransformingColorSpace'));
      grid =
          metadata.rawSourceInfo(
            librawVersion: SourceProbe.librawVersion(),
            demosaic: Demosaic.ahd,
          ) ??
          SourceInfo(raw.pixels.width, raw.pixels.height);
    }

    var doc = document ?? EditDocument.original(grid);
    if (!doc.source.sameGrid(grid)) doc = doc.retarget(grid);

    final ({ExportPixels pixels, DocManifest manifest}) result;
    try {
      _checkCancel(isCancelled); // 解码后检查点
      final stage = tr('exportRenderingImage');
      onProgress?.call(_kRenderStart, stage);
      result = await renderPixels(
        shaders: shaders,
        document: doc,
        source: sourcePixels != null
            ? CanonicalSource.fromPixels(sourcePixels, doc.source)
            : CanonicalSource(sourceImage!, doc.source),
        isCancelled: isCancelled,
        onBlock: (done, total) =>
            onProgress?.call(_kRenderStart + (_kRenderEnd - _kRenderStart) * done / total, stage),
      );
    } finally {
      // 源图渲染后即可释放
      sourceImage?.dispose();
      sourcePixels?.release();
    }
    // 导出的渲染图必须与同一份文档在预览里的渲染图一致（只差 LOD）
    assert(
      result.manifest.sameGraphAs(
        DocRenderExecutor.plan(doc, DocPurpose.viewport),
      ),
      '导出清单与预览清单不一致：${result.manifest}',
    );
    return _finish(
      output: result.pixels,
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

  /// 进度条上渲染阶段占的一段
  static const _kRenderStart = 0.45;
  static const _kRenderEnd = 0.80;

  /// [document] 的导出渲染（[DocPurpose.export]，全尺寸）：逐块渲染，结果在一块 CPU 缓冲里（调用方释放）。
  ///
  /// 输出层均分成不超过 [kExportBlockEdge] 的块（[TileLayer.blocks]），每块一批
  /// （[DocRenderExecutor.renderRegions]）：规范空间的节点只算这一块要读的区域，画笔覆盖率在这一块的区域上
  /// 光栅化一次，修饰层的笔画补丁在块与块之间留着（每笔只算一次）。每个像素与整图一次渲染
  /// （[DocRenderExecutor.render]）逐位相同。
  ///
  /// [isCancelled] 命中时抛 [ExportCancelledException]；任何一块失败时异常原样抛出。两种情况下缓冲和显存里的
  /// 中间结果都已释放。[onBlock]：每渲染完一块调用一次
  /// 测试：上一次 [renderPixels] 里搜不到源点、因此没有画的污点修复笔画数
  @visibleForTesting
  static int debugLastUnresolvedSpotHeals = 0;

  /// Renders [document] block by block into one CPU buffer, which the caller disposes.
  ///
  /// Bit-identical to a whole-layer render. Calls [onBlock] after each block. Throws
  /// [ExportCancelledException] when [isCancelled] returns true.
  static Future<({ExportPixels pixels, DocManifest manifest})> renderPixels({
    required ShaderRegistry shaders,
    required EditDocument document,
    required CanonicalSource source,
    CancelCheck? isCancelled,
    void Function(int done, int total)? onBlock,
    @visibleForTesting int? debugOutputLod,
  }) async {
    final layer = TileLayer.output(document.chain.outputSize, debugOutputLod ?? 0);
    final blocks = layer.blocks(await _blockEdge());
    debugLastBlocks = blocks.length;
    final executor = DocRenderExecutor(shaders);
    final pixels = ExportPixels.allocate(layer.bounds.width, layer.bounds.height);
    try {
      // 还没有源点的污点修复（搜索回来之前存盘的文档、v1 迁移来的）：先在导出自己的源图上搜出来再渲染。渲染图里
      // 它们是跳过的；导出不经过界面，不能指望那一侧已经把源点写回文档。搜不到合适源点的笔画没有可画的东西
      // （界面那一侧会提示并把它撤掉）：记下来，不当作画过了
      final resolved = await executor.resolvePendingSpotHeals(document, source, isCancelled: isCancelled);
      debugLastUnresolvedSpotHeals = resolved.notFound.length;
      if (resolved.notFound.isNotEmpty) {
        dev.log('${resolved.notFound.length} spot-heal stroke(s) without a suitable source: not rendered', name: 'Exporter');
      }
      var done = 0;
      final manifest = await executor.renderRegions(
        DocRenderRequest(
          document: resolved.document,
          purpose: DocPurpose.export,
          source: source,
          isCancelled: isCancelled,
          // 测试钩子原样传下去
          // ignore: invalid_use_of_visible_for_testing_member
          debugOutputLod: debugOutputLod,
        ),
        [for (final b in blocks) [b]],
        (rect, image) async {
          final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (bd == null) throw StateError('导出：读回 $rect 失败');
          pixels.writeRect(rect, bd.buffer.asUint8List());
          onBlock?.call(++done, blocks.length);
        },
      );
      return (pixels: pixels, manifest: manifest);
    } on DocRenderCancelled {
      pixels.dispose();
      throw const ExportCancelledException();
    } catch (_) {
      pixels.dispose();
      rethrow;
    }
  }

  /// 一块的边长：不超过 [kExportBlockEdge]，也不超过最大纹理边长的一半（带锐化时一块要外扩 halo；
  /// 这一块读的规范层区域在旋转、拉直时比它大）
  static Future<int> _blockEdge() async {
    final debug = debugBlockEdge;
    if (debug != null) return debug;
    final max = GpuLimits.maxTextureSize ?? await GpuLimits.probe();
    return math.max(256, math.min(kExportBlockEdge, max ~/ 2));
  }

  /// 渲染之后的导出阶段：超分 → 水印 → 编码 → 写文件。[output] 归这里所有
  static Future<File> _finish({
    required ExportPixels output,
    required bool srEnabled,
    required void Function(List<String> stages) onStages,
    required String inputPath,
    required String outputDir,
    required String filenameTemplate,
    required int seq,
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
    // 当前这一步的结果：换成下一步的结果时释放旧的，最后（成功、失败、取消）释放剩下的那一份
    var current = output;
    try {
      _checkCancel(isCancelled); // 渲染后检查点

      // 超分辨率后处理
      if (srEnabled) {
        onProgress?.call(0.83, tr('exportSuperRes'));

        // 另一个导出的超分还在跑时排队等待；失败抛 SrFailedException，
        // 让任务失败，不导出没有超分的图
        final SrIsolateResult upscaled;
        try {
          upscaled = await (srService ?? SrService.instance).upscaleFull(
            rgba: current.bytes,
            width: current.width,
            height: current.height,
            onProgress: (p) {
              onProgress?.call(0.83 + p * 0.07, '${tr('exportSuperRes')} ${(p * 100).floor()}%');
            },
            isCancelled: isCancelled,
          );
        } on SrCancelledException {
          throw const ExportCancelledException();
        }
        final next = ExportPixels.copyOf(upscaled.bytes, upscaled.width, upscaled.height);
        current.dispose();
        current = next;
        outputStages.add('superResolution');
      }

      // 水印边框合成：失败让任务失败，不导出没有水印的图
      if (watermarkConfig != null && watermarkConfig.enabled) {
        onProgress?.call(0.91, tr("exportWatermarkBorder"));
        final ExportPixels composited;
        try {
          composited = await (watermarkCompositor ?? WatermarkExporter.composite)(
            image: current,
            config: watermarkConfig,
            metadata: metadata,
            isCancelled: isCancelled,
          );
        } on WatermarkCancelled {
          throw const ExportCancelledException();
        }
        current.dispose();
        current = composited;
        outputStages.add('watermark');
      }
      outputStages.add('encode:${format.extension}');
      onStages(outputStages);

      // 文件名：模板 + metadata
      final base = ExportTemplate.apply(
        template: filenameTemplate,
        originalName: ExportTemplate.stripExtension(p.basename(inputPath)),
        seq: seq,
        metadata: metadata,
        outWidth: current.width,
        outHeight: current.height,
      );

      final writeMeta = writeExif && _hasValidMetadata(metadata);
      final bytes = await _encode(
        current.address,
        current.width,
        current.height,
        format,
        jpegQuality,
        writeMeta ? metadata : null,
      );

      _checkCancel(isCancelled); // 编码后检查点（写文件前）

      onProgress?.call(0.95, tr('writingFile'));
      final file = await NewFile.create(
        dir: outputDir,
        base: base,
        extension: format.extension,
        write: (file) => file.writeAsBytes(bytes),
      );
      onProgress?.call(1.0, tr('completed'));
      return file;
    } finally {
      current.dispose();
    }
  }

  static bool _hasValidMetadata(RawMetadata m) =>
      m.cameraModel.trim().isNotEmpty ||
      m.cameraMake.trim().isNotEmpty ||
      m.iso > 0 ||
      m.timestamp != null;

  /// 在后台 isolate 里编码。整幅图在堆外（[ExportPixels]），只把地址传过去：不拷贝。
  /// 调用方在返回之前不能释放那块缓冲（isolate 跑完才返回）
  static Future<Uint8List> _encode(
    int address,
    int width,
    int height,
    ExportFormat format,
    int jpegQuality,
    RawMetadata? exifMetadata,
  ) {
    switch (format) {
      case ExportFormat.png:
        return Isolate.run(
          () => encodePng(ExportPixels.view(address, width, height).bytes, width, height),
        );
      case ExportFormat.jpeg:
        return Isolate.run(() {
          final rgba = ExportPixels.view(address, width, height).bytes;
          // image 包要自己的一份像素：直接建成 RGB（导出的图不透明，JPEG 也没有 alpha），比 RGBA 少四分之一
          final image = img_pkg.Image(width: width, height: height, numChannels: 3);
          final rgb = image.data!.toUint8List();
          for (var s = 0, d = 0; s < rgba.length; s += 4, d += 3) {
            rgb[d] = rgba[s];
            rgb[d + 1] = rgba[s + 1];
            rgb[d + 2] = rgba[s + 2];
          }
          if (exifMetadata != null) {
            writeExifToImage(image, exifMetadata);
          }
          return img_pkg.encodeJpg(image, quality: jpegQuality);
        });
    }
  }
}
