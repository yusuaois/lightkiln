// Block-by-block export. Also runs on devices (export group of the device suite):
//   flutter run test/render/export/export_blocks_test.dart -d windows
//   flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=export
//
// - Blocks match the whole image bit for bit: `Exporter.renderPixels` (output layer split into
//   blocks, one batch per block, read back into a CPU buffer) against `DocRenderExecutor.render`,
//   however the layer is split.
// - Export matches the preview at the same LOD bit for bit: the whole-image preview (render,
//   viewport) and the hi-res tiles (renderTiles).
// - Batches do not repeat work: each retouch stroke computes its patch once and each heal stroke
//   its membranes once, and brush coverage is rasterized at most once per component and batch. A
//   single block uploads only the region it reads.
// - Cancellation and failures throw the matching exception, release the CPU buffer and all images
//   of the export, and write no file.
// - When the output exceeds the maximum texture size, the whole-image render fails
//   (TextureTooLarge) and the export succeeds with the same result as without the limit.
// - Through the real `Exporter.exportDocument`, the decoded PNG matches the whole-image render bit
//   for bit, and the JPEG matches the reference encoding byte for byte.
//
// The tests use small blocks (Exporter.debugBlockEdge), so a 768×512 image is split into more than
// ten.

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/render/export/export_pixels.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/gpu_limits.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/services/image/image_loader.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../v2/retouch_region_test.dart' show hardRetouch, withLongClone;

const int _w = 768, _h = 512;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Compares two RGBA buffers of the same size: number of differing pixels, largest difference,
/// first position.
String? _diff(Uint8List a, Uint8List b, int width) {
  if (a.length != b.length) return 'lengths differ: ${a.length} / ${b.length}';
  var n = 0, max = 0;
  String? first;
  for (var i = 0; i < a.length; i += 4) {
    var m = 0;
    for (var c = 0; c < 4; c++) {
      m = math.max(m, (a[i + c] - b[i + c]).abs());
    }
    if (m == 0) continue;
    n++;
    max = math.max(max, m);
    first ??= '(${(i ~/ 4) % width}, ${(i ~/ 4) ~/ width}): ${a.sublist(i, i + 4)} / ${b.sublist(i, i + 4)}';
  }
  return n == 0 ? null : '$n pixels differ, by at most $max levels; first at $first';
}

/// Images created and not yet disposed while this listens. Every `ui.Image` handle counts, clones
/// too.
class _LiveImages {
  final _live = Set<ui.Image>.identity();
  final _prevCreate = ui.Image.onCreate, _prevDispose = ui.Image.onDispose;

  /// Number of handles created so far, to confirm that the callback counts.
  int created = 0;

  _LiveImages() {
    ui.Image.onCreate = (image) {
      created++;
      _live.add(image);
    };
    ui.Image.onDispose = _live.remove;
  }

  int get count => _live.length;

  /// Sizes of the live handles. The one a pacer marker reads back is 1×1.
  String describe() => [for (final i in _live) '${i.width}×${i.height}'].join(', ');

  /// Waits up to [ms] milliseconds until no handle is alive.
  ///
  /// Every marker of the pacer reads back a 1×1 image without being awaited, so the last one or two
  /// may still be pending when a render returns, especially after a cancellation or an error. A
  /// real leak never reaches zero.
  Future<void> settle({int ms = 2000}) async {
    for (var i = 0; i < ms ~/ 5 && _live.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  void stop() {
    ui.Image.onCreate = _prevCreate;
    ui.Image.onDispose = _prevDispose;
  }
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final docs = {
    ...sampleDocs(_w, _h),
    'hard': hardRetouch(),
    'hard+denoise': hardRetouch(denoise: 40),
    'hard+long': withLongClone(hardRetouch()),
  };

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 4);
    source = CanonicalSource(image, sourceOf(_w, _h));
    // Test the sample document that uses refine with edge-aware refinement on. The app keeps it
    // off.
    DocGraphBuilder.debugEdgeRefine = true;
  });

  setUp(() => Exporter.debugBlockEdge = 200);

  tearDown(() {
    Exporter.debugBlockEdge = null;
    GpuLimits.debugMaxTextureSize = null;
  });

  tearDownAll(() {
    image.dispose();
    DocGraphBuilder.debugEdgeRefine = false;
  });

  /// Renders the whole layer at once.
  Future<(Uint8List, int, int)> whole(EditDocument doc, DocPurpose purpose, {int? lod, int? debugLod}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: purpose, source: source, outputLod: lod, debugOutputLod: debugLod),
    );
    try {
      return (await _bytes(r.image), r.image.width, r.image.height);
    } finally {
      r.dispose();
    }
  }

  /// Renders block by block and returns a copy of the pixels. The buffer is already released.
  Future<(Uint8List, int, int)> blocks(EditDocument doc, {int? debugLod}) async {
    final r = await Exporter.renderPixels(shaders: shaders, document: doc, source: source, debugOutputLod: debugLod);
    try {
      expect(r.manifest.region, 'rects:${Exporter.debugLastBlocks}');
      return (Uint8List.fromList(r.pixels.bytes), r.pixels.width, r.pixels.height);
    } finally {
      r.pixels.dispose();
    }
  }

  group('blocks match the whole image bit for bit', () {
    for (final name in docs.keys) {
      test('$name: LOD 0 / 1', () async {
        final doc = docs[name]!;
        for (final lod in [0, 1]) {
          Exporter.debugBlockEdge = lod == 0 ? 200 : 120;
          final (wb, ww, wh) = await whole(doc, DocPurpose.export, debugLod: lod);
          final (bb, bw, bh) = await blocks(doc, debugLod: lod);
          expect((bw, bh), (ww, wh));
          expect(Exporter.debugLastBlocks, greaterThan(3), reason: 'the layer was not split into several blocks');
          expect(_diff(wb, bb, ww), isNull, reason: '$name LOD $lod');
        }
      }, timeout: const Timeout(Duration(minutes: 2)));
    }

    test('the result does not depend on the split (edge 130 / 333 / one block for the whole layer)', () async {
      for (final name in ['everything', 'hard+denoise', 'sharpen']) {
        final doc = docs[name]!;
        Uint8List? ref;
        for (final edge in [130, 333, 4096]) {
          Exporter.debugBlockEdge = edge;
          final (b, w, _) = await blocks(doc);
          ref ??= b;
          expect(_diff(ref, b, w), isNull, reason: '$name, edge $edge');
        }
        expect(Exporter.debugLastBlocks, 1);
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('TileLayer.blocks covers the layer without overlap, respects the edge limit, and sizes differ by at most 1', () {
      for (final (w, h, edge) in [(6024, 4016, 2048), (8256, 5504, 2048), (9504, 6336, 2048), (768, 512, 200), (5, 3, 2048), (2048, 2049, 2048)]) {
        final layer = TileLayer(TileSpace.output, 0, TileRect(0, 0, w, h));
        final bs = layer.blocks(edge);
        var area = 0;
        for (final b in bs) {
          expect(b.width, inInclusiveRange(1, edge));
          expect(b.height, inInclusiveRange(1, edge));
          expect(layer.bounds.contains(b), isTrue);
          area += b.area;
          for (final o in bs) {
            if (!identical(o, b)) expect(o.overlaps(b), isFalse);
          }
        }
        expect(area, w * h);
        expect(bs.length, ((w + edge - 1) ~/ edge) * ((h + edge - 1) ~/ edge));
        final widths = {for (final b in bs) b.width}, heights = {for (final b in bs) b.height};
        expect(widths.reduce(math.max) - widths.reduce(math.min), lessThanOrEqualTo(1));
        expect(heights.reduce(math.max) - heights.reduce(math.min), lessThanOrEqualTo(1));
      }
    });
  });

  group('export matches the preview at the same LOD bit for bit', () {
    test('matches the whole-image preview (render, viewport)', () async {
      for (final name in docs.keys) {
        final doc = docs[name]!;
        for (final lod in [1, 2]) {
          Exporter.debugBlockEdge = 150 >> (lod - 1);
          final (vb, vw, vh) = await whole(doc, DocPurpose.viewport, lod: lod);
          final (eb, ew, eh) = await blocks(doc, debugLod: lod);
          expect((ew, eh), (vw, vh));
          expect(_diff(vb, eb, vw), isNull, reason: '$name LOD $lod');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('matches the hi-res tiles (renderTiles)', () async {
      TileLayer.debugTileEdge = 160;
      TileLayer.debugSingleTileMaxEdge = 256;
      addTearDown(() {
        TileLayer.debugTileEdge = null;
        TileLayer.debugSingleTileMaxEdge = null;
      });
      for (final name in ['everything', 'hard+denoise', 'locals', 'sharpen', 'grain']) {
        final doc = docs[name]!;
        final (eb, ew, _) = await blocks(doc, debugLod: 0);
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        final tiles = <TileId, ui.Image>{};
        try {
          await DocRenderExecutor(shaders, cache: TileCache()).renderTiles(
            DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: 0),
            layer.tiles,
            (id, img) => tiles[id] = img,
          );
          expect(tiles.length, greaterThan(3));
          for (final e in tiles.entries) {
            final r = layer.rectOf(e.key);
            final tb = await _bytes(e.value);
            final part = Uint8List(r.area * 4);
            for (var y = 0; y < r.height; y++) {
              part.setRange(y * r.width * 4, (y + 1) * r.width * 4, eb, ((r.top + y) * ew + r.left) * 4);
            }
            expect(_diff(part, tb, r.width), isNull, reason: '$name ${e.key}');
          }
        } finally {
          for (final img in tiles.values) {
            img.dispose();
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('batches do not repeat work', () {
    test('retouch layers: patches and membranes are computed once, as in a single batch, and later batches take them from the cache', () async {
      final doc = docs['hard']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.export, 0);
      final req = DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source);
      Future<DocRenderExecutor> run(List<List<TileRect>> batches) async {
        final ex = DocRenderExecutor(shaders);
        await ex.renderRegions(req, batches, (_, _) async {});
        return ex;
      }

      final one = await run([layer.blocks(200)]);
      final many = await run([for (final b in layer.blocks(200)) [b]]);
      expect(one.debugPatchesComputed, greaterThan(14));
      expect(many.debugPatchesComputed, one.debugPatchesComputed);
      expect(many.debugMembranesComputed, one.debugMembranesComputed);
      expect(many.debugPatchHits, greaterThan(0));
      // This executor has no cache that outlives a request: patches and membranes are released at
      // its end, and the next request computes them again.
      await many.renderRegions(req, [layer.blocks(200)], (_, _) async {});
      expect(many.debugPatchesComputed, 2 * one.debugPatchesComputed);
    });

    test('brush coverage: rasterized at most once per brush component and batch, without the cache that outlives a request', () async {
      final doc = docs['locals']!; // 1 brush component, 3 strokes
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.export, 0);
      final req = DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source);
      final ex = DocRenderExecutor(shaders);
      final n = layer.blocks(200).length;

      var r0 = StrokeRasterizer.debugTotalRasterizations, d0 = StrokeRasterizer.debugTotalDraws;
      await ex.renderRegions(req, [for (final b in layer.blocks(200)) [b]], (_, _) async {});
      final perBlock = StrokeRasterizer.debugTotalRasterizations - r0;
      final perBlockDraws = StrokeRasterizer.debugTotalDraws - d0;
      expect(perBlock, inInclusiveRange(1, n));
      expect(perBlockDraws, lessThanOrEqualTo(3 * n));
      expect(ex.cache, isNull, reason: 'the export executor has no cache that outlives a request, so it keeps no coverage');

      // Put the blocks of a row into one batch: the row shares one coverage region.
      final rows = <int, List<TileRect>>{};
      for (final b in layer.blocks(200)) {
        rows.putIfAbsent(b.top, () => []).add(b);
      }
      r0 = StrokeRasterizer.debugTotalRasterizations;
      await ex.renderRegions(req, rows.values, (_, _) async {});
      expect(StrokeRasterizer.debugTotalRasterizations - r0, inInclusiveRange(1, rows.length));
    });

    test('a tiny crop with a single block uploads only the cropped region', () async {
      final pixels = SourcePixels.copyOf(await _bytes(image), _w, _h);
      Future<Uint8List> export(int edge) async {
        Exporter.debugBlockEdge = edge;
        final r = await Exporter.renderPixels(
          shaders: shaders,
          document: EditDocument(
            source: sourceOf(_w, _h),
            geometry: const DocumentGeometry(crop: CropBox(x: 0.1, y: 0.2, width: 0.3, height: 0.3)),
          ),
          source: CanonicalSource.fromPixels(pixels, sourceOf(_w, _h)),
        );
        final out = Uint8List.fromList(r.pixels.bytes);
        r.pixels.dispose();
        return out;
      }

      final want = await export(100);
      expect(Exporter.debugLastBlocks, greaterThan(1));
      final before = SourcePixels.debugUploadedPixels;
      final got = await export(400);
      expect(Exporter.debugLastBlocks, 1);
      expect(SourcePixels.debugUploadedPixels - before, lessThan(_w * _h));
      expect(_diff(got, want, (_w * 0.3).round()), isNull);
      pixels.release();
    });
  });

  group('cancellation and failure release all intermediate resources', () {
    test('cancelling halfway through rendering throws ExportCancelledException and releases the buffer and images', () async {
      final doc = docs['everything']!;
      // Run once to the end first, so that what a process creates only once (placeholder images and
      // the like) does not count below.
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      final buffers = ExportPixels.debugLiveCount;
      final live = _LiveImages();
      addTearDown(live.stop);
      var done = 0;
      await expectLater(
        Exporter.renderPixels(
          shaders: shaders,
          document: doc,
          source: source,
          isCancelled: () => done >= 3,
          onBlock: (d, _) => done = d,
        ),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(done, 3);
      expect(ExportPixels.debugLiveCount, buffers);
      expect(live.created, greaterThan(20), reason: 'the image creation callback does not count');
      final early = live.count == 0 ? null : live.describe();
      await live.settle();
      // ignore: avoid_print
      if (early != null) print('readbacks still pending at the moment of cancellation: $early');
      expect(live.count, 0, reason: 'images still alive after the cancellation');
    });

    test('when a block fails, the exception is rethrown as is (strict) and the buffer and images are released', () async {
      for (final name in ['everything', 'hard+denoise']) {
        final doc = docs[name]!;
        (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
        final buffers = ExportPixels.debugLiveCount;
        final live = _LiveImages();
        try {
          await expectLater(
            Exporter.renderPixels(
              shaders: shaders,
              document: doc,
              source: source,
              // After the second block every render target exceeds the maximum texture size.
              onBlock: (d, _) {
                if (d == 2) GpuLimits.debugMaxTextureSize = 4;
              },
            ),
            throwsA(isA<TextureTooLarge>()),
            reason: name,
          );
          expect(ExportPixels.debugLiveCount, buffers, reason: name);
          await live.settle();
          expect(live.count, 0, reason: '$name: images still alive after the failure');
        } finally {
          live.stop();
          GpuLimits.debugMaxTextureSize = null;
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a successful export leaves no image either, only the buffer handed to the caller', () async {
      final doc = docs['hard+denoise']!;
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      final buffers = ExportPixels.debugLiveCount;
      final live = _LiveImages();
      addTearDown(live.stop);
      final r = await Exporter.renderPixels(shaders: shaders, document: doc, source: source);
      expect(live.created, greaterThan(50));
      await live.settle();
      expect(live.count, 0);
      expect(ExportPixels.debugLiveCount, buffers + 1);
      r.pixels.dispose();
      expect(ExportPixels.debugLiveCount, buffers);
    });
  });

  group('output larger than the maximum texture size', () {
    test('the whole-image render fails, and exporting by blocks gives the same result as without the limit', () async {
      for (final name in ['everything', 'locals', 'sharpen', 'denoise', 'retouch']) {
        final doc = docs[name]!;
        Exporter.debugBlockEdge = 4096;
        final (ref, rw, rh) = await blocks(doc);
        // With a limit of 400 the 768×512 output layer does not fit in one texture. The block edge
        // is half the limit.
        Exporter.debugBlockEdge = null;
        GpuLimits.debugMaxTextureSize = 400;
        await expectLater(whole(doc, DocPurpose.export), throwsA(isA<TextureTooLarge>()), reason: name);
        final (b, w, h) = await blocks(doc);
        GpuLimits.debugMaxTextureSize = null;
        expect(math.max(rw, rh), greaterThan(400));
        expect((w, h), (rw, rh));
        expect(Exporter.debugLastBlocks, greaterThan(3));
        expect(_diff(ref, b, w), isNull, reason: name);
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('the probed limit decides the block edge (at most half the limit and at most kExportBlockEdge)', () async {
      final doc = docs['neutral']!;
      Exporter.debugBlockEdge = null;
      GpuLimits.debugMaxTextureSize = 600;
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      expect(Exporter.debugLastBlocks, 3 * 2); // edge 300: 768×512 → 3×2
      GpuLimits.debugMaxTextureSize = 16384;
      (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
      expect(Exporter.debugLastBlocks, 1); // edge 2048
    });
  });

  group('Exporter.exportDocument', () {
    late Directory tmp;
    late String input;
    const iw = 600, ih = 400;
    const doc = EditDocument(
      source: SourceInfo(iw, ih),
      develop: DevelopParams(exposure: 0.3, contrast: 20, sharpenAmount: 50, sharpenRadius: 1.2),
      geometry: DocumentGeometry(orient: OrientGeometry(straighten: 2)),
    );

    setUpAll(() async {
      tmp = Directory.systemTemp.createTempSync('lightkiln_export_blocks_');
      input = p.join(tmp.path, 'in.png');
      final src = await photoLikeSource(iw, ih, sensorNoise: 3);
      final png = await src.toByteData(format: ui.ImageByteFormat.png);
      File(input).writeAsBytesSync(png!.buffer.asUint8List());
      src.dispose();
    });

    tearDownAll(() => tmp.deleteSync(recursive: true));

    /// Whole-image render on a source decoded the same way as for the export.
    Future<(Uint8List, int, int)> reference() async {
      final (src, _) = await ImageLoader.decodeFull(input);
      try {
        final r = await DocRenderExecutor(shaders).render(
          DocRenderRequest(
            document: doc,
            purpose: DocPurpose.export,
            source: CanonicalSource(src, doc.source),
          ),
        );
        try {
          return (await _bytes(r.image), r.image.width, r.image.height);
        } finally {
          r.dispose();
        }
      } finally {
        src.dispose();
      }
    }

    Future<File> export(
      String name,
      ExportFormat format, {
      CancelCheck? isCancelled,
      ExportProgress? onProgress,
      void Function(DocManifest)? onManifest,
    }) => Exporter.exportDocument(
      inputPath: input,
      outputDir: tmp.path,
      filenameTemplate: name,
      seq: 0,
      format: format,
      shaders: shaders,
      document: doc,
      writeExif: false,
      isCancelled: isCancelled,
      onProgress: onProgress,
      onManifest: onManifest,
    );

    test('PNG: the decoded file matches the whole-image render bit for bit, the manifest lists blocks and the encoding stage, and progress never goes back', () async {
      Exporter.debugBlockEdge = 150;
      final (ref, rw, rh) = await reference();
      DocManifest? manifest;
      final progress = <double>[];
      final f = await export('png_out', ExportFormat.png, onManifest: (m) => manifest = m, onProgress: (v, _) => progress.add(v));
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final out = (await codec.getNextFrame()).image;
      addTearDown(out.dispose);
      expect((out.width, out.height), (rw, rh));
      expect(_diff(ref, await _bytes(out), rw), isNull);
      expect(manifest!.region, startsWith('rects:'));
      expect(Exporter.debugLastBlocks, greaterThan(3));
      expect(manifest!.outputStages, ['encode:png']);
      expect(manifest!.sameGraphAs(DocRenderExecutor.plan(doc, DocPurpose.viewport)), isTrue);
      for (var i = 1; i < progress.length; i++) {
        expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
      }
      expect(progress.last, 1.0);
    });

    test('JPEG: matches the reference encoding (the whole RGBA image passed to package:image) byte for byte', () async {
      Exporter.debugBlockEdge = 150;
      final (ref, rw, rh) = await reference();
      final f = await export('jpg_out', ExportFormat.jpeg);
      final legacy = img_pkg.encodeJpg(
        img_pkg.Image.fromBytes(width: rw, height: rh, bytes: ref.buffer, order: img_pkg.ChannelOrder.rgba),
        quality: 95,
      );
      expect(f.readAsBytesSync(), legacy);
    });

    test('cancelling while rendering writes no file and releases the buffer, and a later export works', () async {
      Exporter.debugBlockEdge = 150;
      final buffers = ExportPixels.debugLiveCount;
      var cancel = false;
      await expectLater(
        export(
          'cancelled',
          ExportFormat.png,
          isCancelled: () => cancel,
          // Cancel when the progress of the rendering stage is halfway.
          onProgress: (v, _) {
            if (v > 0.6 && v < 0.8) cancel = true;
          },
        ),
        throwsA(isA<ExportCancelledException>()),
      );
      expect(File(p.join(tmp.path, 'cancelled.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, buffers);
      expect((await export('after_cancel', ExportFormat.png)).existsSync(), isTrue);
      expect(ExportPixels.debugLiveCount, buffers);
    });

    test('when a block fails the whole export fails and no partial image is written', () async {
      Exporter.debugBlockEdge = 150;
      final buffers = ExportPixels.debugLiveCount;
      await expectLater(
        export(
          'failed',
          ExportFormat.png,
          onProgress: (v, _) {
            if (v > 0.6 && v < 0.8) GpuLimits.debugMaxTextureSize = 4;
          },
        ),
        throwsA(isA<TextureTooLarge>()),
      );
      GpuLimits.debugMaxTextureSize = null;
      expect(File(p.join(tmp.path, 'failed.png')).existsSync(), isFalse);
      expect(ExportPixels.debugLiveCount, buffers);
    });

    test('an output larger than the maximum texture size can be exported (PNG / JPEG)', () async {
      Exporter.debugBlockEdge = 4096;
      final (ref, rw, rh) = await reference();
      Exporter.debugBlockEdge = null;
      // Lower the limit only after the source has been decoded: decoding would shrink a photo that
      // exceeds it.
      Future<File> limited(ExportFormat format) async {
        final file = await export(
          'small_limit',
          format,
          onProgress: (v, _) {
            if (v > 0.05) GpuLimits.debugMaxTextureSize = 300;
          },
        );
        GpuLimits.debugMaxTextureSize = null;
        return file;
      }

      final f = await limited(ExportFormat.png);
      expect(Exporter.debugLastBlocks, greaterThan(3));
      final j = await limited(ExportFormat.jpeg);
      expect(math.max(rw, rh), greaterThan(300));
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final out = (await codec.getNextFrame()).image;
      addTearDown(out.dispose);
      expect((out.width, out.height), (rw, rh));
      expect(_diff(ref, await _bytes(out), rw), isNull);
      final decoded = img_pkg.decodeJpg(j.readAsBytesSync())!;
      expect((decoded.width, decoded.height), (rw, rh));
    });
  });

  test('pass counts add up: passes of the export = number of blocks × passes per block', () async {
    // sharpen: warp + blur + sharpen = 3 passes per block. The develop pass does not run because
    // its parameters are neutral (DocDevelopNode.isNeutral), and storing the block is not a pass.
    final doc = docs['sharpen']!;
    Exporter.debugBlockEdge = 200;
    final before = debugPassCount;
    (await Exporter.renderPixels(shaders: shaders, document: doc, source: source)).pixels.dispose();
    expect(debugPassCount - before, Exporter.debugLastBlocks * 3);
  });
}
