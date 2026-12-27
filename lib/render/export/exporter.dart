import 'dart:async';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import '../../services/sr/sr_service.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/document/document.dart';
import '../../core/models/watermark_config.dart';
import '../../native/raw_bridge.dart';
import '../../services/debug/file_facts.dart';
import '../../services/debug/task_log.dart';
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

/// Signature of [WatermarkExporter.composite]. Returns a new canvas and does not dispose [image].
typedef WatermarkCompositor =
    Future<ExportPixels> Function({
      required ExportPixels image,
      required WatermarkConfig config,
      required RawMetadata? metadata,
      bool Function()? isCancelled,
    });

/// Returns true when the task was cancelled and must stop.
typedef CancelCheck = bool Function();

/// Thrown when an export is cancelled.
class ExportCancelledException implements Exception {
  const ExportCancelledException();
  @override
  String toString() => 'ExportCancelledException';
}

/// Maximum edge of an export block, in pixels of the output layer.
///
/// The cost depends on the number of passes and stroke draws, not on pixels: smaller blocks are
/// slower, larger ones use more memory without being faster.
const int kExportBlockEdge = 2048;

/// Exports photos at full resolution.
///
/// Stages: decode → render with [DocPurpose.export] (same graph as the preview) → super-resolution
/// → watermark → encode → write. A failure in any stage fails the export; an image without its
/// effects is never written. Super-resolution does not start when memory is short
/// ([SrInsufficientMemoryException]).
///
/// The output layer is rendered in blocks of at most [kExportBlockEdge], each read back into one
/// CPU buffer ([ExportPixels]) that the later stages work on. No texture has the size of the
/// output, which may exceed the maximum texture size.
///
/// `isCancelled` is checked between stages, render nodes and watermark tiles, and throws
/// [ExportCancelledException]. Everything intermediate is released on failure and cancellation.
class Exporter {
  Exporter._();

  /// Replaces [kExportBlockEdge] in tests. Null uses the constant and the maximum texture size.
  @visibleForTesting
  static int? debugBlockEdge;

  /// Number of blocks of the last [renderPixels].
  @visibleForTesting
  static int debugLastBlocks = 0;

  static void _checkCancel(CancelCheck? isCancelled) {
    if (isCancelled?.call() ?? false) throw const ExportCancelledException();
  }

  /// Exports a photo from a full-size decode (AHD for RAW).
  ///
  /// A null [document] exports the photo unedited, on its decoded grid. When the document was made
  /// for another grid, it is scaled to this one, like in the preview.
  ///
  /// Tells [log] the stage and how far it is. The caller ends it.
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
    TaskLog? log,

    /// Manifest of this export: render graph and export stages.
    void Function(DocManifest manifest)? onManifest,
    @visibleForTesting WatermarkCompositor? watermarkCompositor,
  }) async {
    _checkCancel(isCancelled);
    // Checks the memory for super-resolution before spending time on decoding and rendering.
    // SrService checks again right before it starts.
    if (document != null && document.output.srEnabled) {
      final size = document.chain.outputSize;
      (srService ?? SrService.instance).ensureMemoryFor(size.width, size.height);
    }
    log?.stage('decode');
    onProgress?.call(0.05, tr('exportDecodingImage'));

    // A standard photo is one image. A RAW stays in memory at full size, and each block uploads
    // only what it reads.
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
      // Decodes to 8-bit sRGB in native memory, without a full-size texture or a 16-bit copy in the
      // Dart heap. On Android, only one full-size decode runs at a time (RawDecodeSlot). The export
      // waits for one that is needed on screen and preempts an idle reload.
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
      _checkCancel(isCancelled);
      final stage = tr('exportRenderingImage');
      log?.stage('render');
      onProgress?.call(_kRenderStart, stage);
      result = await renderPixels(
        shaders: shaders,
        document: doc,
        source: sourcePixels != null
            ? CanonicalSource.fromPixels(sourcePixels, doc.source)
            : CanonicalSource(sourceImage!, doc.source),
        isCancelled: isCancelled,
        onBlock: (done, total) {
          log?.detail = '$done of $total blocks';
          onProgress?.call(_kRenderStart + (_kRenderEnd - _kRenderStart) * done / total, stage);
        },
      );
    } finally {
      // The source is no longer needed after rendering.
      sourceImage?.dispose();
      sourcePixels?.release();
    }
    // The export must use the same render graph as the preview, apart from the LOD.
    assert(
      result.manifest.sameGraphAs(
        DocRenderExecutor.plan(doc, DocPurpose.viewport),
      ),
      'export and preview manifests differ: ${result.manifest}',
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
      log: log,
      watermarkCompositor: watermarkCompositor,
    );
  }

  /// Range of the progress bar that rendering takes.
  static const _kRenderStart = 0.45;
  static const _kRenderEnd = 0.80;

  /// Number of spot heal strokes without a source in the last [renderPixels], which were not drawn.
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
      // Spot heals without a source, from files saved before the search returned or migrated from
      // v1, are skipped by the render graph. Search them here on the export's own source.
      final resolved = await executor.resolvePendingSpotHeals(document, source, isCancelled: isCancelled);
      debugLastUnresolvedSpotHeals = resolved.notFound.length;
      if (resolved.notFound.isNotEmpty) {
        debugPrint('[Export] left out ${resolved.notFound.length} spot heal strokes without a suitable source');
      }
      var done = 0;
      final manifest = await executor.renderRegions(
        DocRenderRequest(
          document: resolved.document,
          purpose: DocPurpose.export,
          source: source,
          isCancelled: isCancelled,
          // ignore: invalid_use_of_visible_for_testing_member
          debugOutputLod: debugOutputLod,
        ),
        [for (final b in blocks) [b]],
        (rect, image) async {
          final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (bd == null) throw StateError('export: reading back $rect failed');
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

  /// Returns the block edge: at most [kExportBlockEdge] and half the maximum texture size, because
  /// a block reads more than its own size (sharpen halo, rotation).
  static Future<int> _blockEdge() async {
    final debug = debugBlockEdge;
    if (debug != null) return debug;
    final max = GpuLimits.maxTextureSize ?? await GpuLimits.probe();
    return math.max(256, math.min(kExportBlockEdge, max ~/ 2));
  }

  /// Runs the stages after rendering: super-resolution, watermark, encoding and writing. Takes
  /// ownership of [output].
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
    required TaskLog? log,
    required WatermarkCompositor? watermarkCompositor,
  }) async {
    final outputStages = <String>[];
    // Result of the current stage. Replacing it releases the previous one; the last one is released
    // at the end in every case.
    var current = output;
    try {
      _checkCancel(isCancelled);

      // Super-resolution
      if (srEnabled) {
        log?.stage('super-resolution');
        onProgress?.call(0.83, tr('exportSuperRes'));

        // Waits for another export's super-resolution. A failure throws SrFailedException and fails
        // the task.
        final SrIsolateResult upscaled;
        try {
          upscaled = await (srService ?? SrService.instance).upscaleFull(
            rgba: current.bytes,
            width: current.width,
            height: current.height,
            onProgress: (p) {
              log?.detail = '${(p * 100).floor()}%';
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

      // Watermark. A failure fails the task.
      if (watermarkConfig != null && watermarkConfig.enabled) {
        log?.stage('watermark');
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

      final base = ExportTemplate.apply(
        template: filenameTemplate,
        originalName: ExportTemplate.stripExtension(p.basename(inputPath)),
        seq: seq,
        metadata: metadata,
        outWidth: current.width,
        outHeight: current.height,
      );

      log?.stage('encode');
      final writeMeta = writeExif && _hasValidMetadata(metadata);
      final bytes = await _encode(
        current.address,
        current.width,
        current.height,
        format,
        jpegQuality,
        writeMeta ? metadata : null,
      );

      _checkCancel(isCancelled); // Last check before writing the file

      log?.stage('write');
      log?.detail = '${current.width}x${current.height}, ${bytesForLog(bytes.length)}';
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

  /// Encodes in a background isolate, which gets only the address of the pixels. The caller must
  /// keep the buffer until this returns.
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
          // The image package needs its own copy. RGB takes a quarter less than RGBA; exported
          // images are opaque and JPEG has no alpha.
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
