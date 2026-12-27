// How intermediates are rasterized. Also runs on devices (rasterApi group of the device suite):
//   flutter run test/render/v2/raster_api_equivalence_test.dart -d windows
//
// Skia uses `Picture.toImageSync`, which keeps the result on the GPU, and Impeller
// `Picture.toImage` (_useSyncRaster in intermediate_format.dart). A test hook runs both paths on
// every backend.
// - Both give the same bytes, for every sample document × viewport at LOD 0 / 1 / 2, export, mask
//   view and the guide in canonical space.
// - No shader is alive after a render. A `FragmentShader` holds the images bound to it, so without
//   releasing it their textures stay even after dispose.
// - Targets beyond the maximum texture size fail with TextureTooLarge, where the engine would only
//   return a wrong image. Creating an image from pixels fails too when the engine changes its size.
// - An image can be read back after settlePass, and the detected maximum texture size is at least
//   4096.
// - Chains are cut: a `toImageSync` image holds its inputs, so all textures of a chain stay until
//   its last image is released. Results handed out, checkpoints and cached coverage are therefore
//   detached into independent images with the same bytes (detachImage), and a chain is cut midway
//   when it exceeds kChainBudgetBytes. Images from toImage are independent anyway.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/gpu_limits.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/graph/v2/named_uniforms.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 768, _h = 512;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Position of the first byte that differs, or -1.
int _firstDiff(Uint8List a, Uint8List b) {
  if (a.length != b.length) return 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return i;
  }
  return -1;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final docs = sampleDocs(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 4);
    source = CanonicalSource(image, sourceOf(_w, _h));
    // Test the sample document that uses refine with edge-aware refinement on. The app keeps it
    // off.
    DocGraphBuilder.debugEdgeRefine = true;
  });

  tearDownAll(() {
    debugUseSyncRaster = null;
    GpuLimits.debugMaxTextureSize = null;
    image.dispose();
    DocGraphBuilder.debugEdgeRefine = false;
  });

  /// Renders with toImage when [async] is true, otherwise with toImageSync.
  Future<Uint8List> render(EditDocument doc, DocPurpose purpose, {int? lod, NodeId? mask, required bool async}) async {
    debugUseSyncRaster = !async;
    try {
      final r = await DocRenderExecutor(shaders).render(
        DocRenderRequest(document: doc, purpose: purpose, source: source, outputLod: lod, maskLocal: mask),
      );
      try {
        return await _bytes(r.image);
      } finally {
        r.dispose();
      }
    } finally {
      debugUseSyncRaster = null;
    }
  }

  group('toImageSync matches toImage (byte for byte)', () {
    tearDown(() => debugUseSyncRaster = null);

    for (final name in docs.keys) {
      test(name, () async {
        final doc = docs[name]!;
        final cases = <(String, Future<Uint8List> Function(bool))>[
          for (final k in [0, 1, 2]) ('viewport k=$k', (a) => render(doc, DocPurpose.viewport, lod: k, async: a)),
          ('export', (a) => render(doc, DocPurpose.export, async: a)),
          ('samGuide', (a) => render(doc, DocPurpose.samGuide, async: a)),
          for (final l in doc.locals.where((l) => l.enabled && !l.isPlaceholder).take(2))
            ('maskView ${l.id.value}', (a) => render(doc, DocPurpose.maskView, lod: 1, mask: l.id, async: a)),
        ];
        for (final (label, run) in cases) {
          final before = await run(true);
          final after = await run(false);
          expect(after.length, before.length, reason: '$name $label: sizes differ');
          expect(_firstDiff(before, after), -1, reason: '$name $label: the two ways to rasterize give different results');
        }
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  });

  group('shaders are released after use', () {
    test('no NamedUniforms is alive after rendering each sample document', () async {
      var counted = false;
      assert(() {
        counted = true;
        return true;
      }());
      if (!counted) return; // Counted only in builds with asserts.
      for (final name in docs.keys) {
        final live = NamedUniforms.debugLiveCount;
        for (final k in [0, 2]) {
          (await render(docs[name]!, DocPurpose.viewport, lod: k, async: false));
        }
        expect(NamedUniforms.debugLiveCount, live, reason: '$name: some shaders were not released after the render');
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('beyond the maximum texture size', () {
    test('target too large: rasterizePass throws TextureTooLarge instead of returning a wrong image', () async {
      GpuLimits.debugMaxTextureSize = 64;
      addTearDown(() => GpuLimits.debugMaxTextureSize = null);
      await expectLater(
        drawToImage(128, 8, (c) => c.drawPaint(ui.Paint()..color = const ui.Color(0xFF336699))),
        throwsA(isA<TextureTooLarge>()),
      );
      // Within the limit it works as usual.
      final ok = await drawToImage(64, 8, (c) => c.drawPaint(ui.Paint()..color = const ui.Color(0xFF336699)));
      expect((await _bytes(ok)).sublist(0, 4), [0x33, 0x66, 0x99, 0xFF]);
      ok.dispose();
    });

    test('the whole render fails (no pass is skipped, no black image)', () async {
      GpuLimits.debugMaxTextureSize = 256;
      addTearDown(() => GpuLimits.debugMaxTextureSize = null);
      await expectLater(
        render(docs['develop']!, DocPurpose.viewport, lod: 0, async: false),
        throwsA(isA<TextureTooLarge>()),
      );
      GpuLimits.debugMaxTextureSize = null;
      final live = NamedUniforms.debugLiveCount;
      (await render(docs['develop']!, DocPurpose.viewport, lod: 0, async: false));
      expect(NamedUniforms.debugLiveCount, live);
    });

    test('image from pixels: fails when the engine returns another size than requested', () async {
      final c = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List(8 * 4 * 4), 8, 4, ui.PixelFormat.rgba8888, c.complete);
      final img = await c.future;
      expect(checkDecodedSize(img, 8, 4), same(img));
      expect(() => checkDecodedSize(img, 20000, 4), throwsA(isA<TextureTooLarge>()));
    });
  });

  group('results of deferred passes: a failure to rasterize shows only after the task has run (verifyDeferredPasses)', () {
    tearDown(() {
      debugUseSyncRaster = null;
      debugFailDeferredPass = null;
    });

    for (final sync in [true, false]) {
      test('${sync ? 'toImageSync' : 'toImage'} path: finds failures among the passes queued before the check and does not report good ones', () async {
        debugUseSyncRaster = sync;
        expect(deferredResultsNeedMark, !sync);
        // A deferred pass; [fail] makes it really fail to rasterize (debugFailDeferredPass).
        Future<ui.Image> pass({bool fail = false}) async {
          debugFailDeferredPass = (w, h) => fail;
          try {
            return await drawToImage(8, 8, deferred: true, (c) => c.drawPaint(ui.Paint()..color = const ui.Color(0xFF336699)));
          } finally {
            debugFailDeferredPass = null;
          }
        }

        final bad = await pass(fail: true);
        final good = await pass();
        // The check need not be awaited at once: when it completes, all tasks queued before it have
        // run.
        final check = verifyDeferredPasses([good, bad]);
        final later = await pass();
        expect(isRasterizationFailure(await check), isTrue, reason: 'one of them failed');
        expect(isRasterizationFailure(await verifyDeferredPasses([bad])), isTrue);
        expect(isRasterizationFailure(await verifyDeferredPasses([bad, good])), isTrue);
        expect(await verifyDeferredPasses([good]), isNull, reason: 'good ones are not reported');
        // A fully transparent image is not a failed one.
        final blank = await drawToImage(8, 8, deferred: true, (c) {});
        // A pass that draws a good image, and a pass queued after the previous check.
        final merged = await drawToImage(8, 8, deferred: true, (c) => c.drawImage(good, ui.Offset.zero, ui.Paint()));
        expect(await verifyDeferredPasses([merged, later, blank, good]), isNull);
        expect(await rasterMark(), isNull, reason: 'the marker itself did not fail');
        if (ui.ImageFilter.isShaderFilterSupported) {
          // On Impeller (engine 3.44.1) `drawImage` does not report failures
          // (`DlDeferredImageGPUImpeller` does not override `get_error`), so verifyDeferredPasses
          // reads back a probe image there. If this starts to fail after a Flutter upgrade, the
          // engine reports them in `drawImage`, and Impeller can use a marker without a readback
          // too.
          expect(() => throwIfRasterizationFailed(bad), returnsNormally);
        } else {
          throwIfAnyRasterizationFailed([good]);
          expect(() => throwIfRasterizationFailed(bad), throwsA(isA<ui.PictureRasterizationException>()));
          expect(() => throwIfAnyRasterizationFailed([good, bad]), throwsA(isA<ui.PictureRasterizationException>()));
          expect(() => throwIfAnyRasterizationFailed([bad, good]), throwsA(isA<ui.PictureRasterizationException>()));
          throwIfAnyRasterizationFailed([merged, later, blank]);
        }
        for (final img in [bad, good, later, merged, blank]) {
          img.dispose();
        }
      });
    }
  });

  group('cutting chains', () {
    // Tested on the toImageSync path. On the toImage path detachImage returns the image unchanged
    // and the counts below do not apply.
    setUp(() => debugUseSyncRaster = true);
    tearDown(() => debugUseSyncRaster = null);

    test('toImage path: detachImage returns the same image', () async {
      debugUseSyncRaster = false;
      final a = await drawToImage(64, 64, (c) => c.drawPaint(ui.Paint()..color = const ui.Color(0xFF336699)));
      final n = debugDetachCount;
      final b = await detachImage(a);
      expect(b, same(a));
      expect(debugDetachCount, n);
      b.dispose();
    });

    test('detachImage: when the image already failed to rasterize (the engine reports it while recording), it still throws and releases the original', () async {
      addTearDown(() => debugFailDeferredPass = null);
      // Make a deferred pass really fail (with a size for which the engine cannot create a render
      // target), then wait for a pass queued behind it, so that its task has run.
      debugFailDeferredPass = (w, h) => true;
      final bad = await drawToImage(8, 8, deferred: true, (c) {});
      debugFailDeferredPass = null;
      final later = await drawToImage(8, 8, (c) {});
      await settlePass(later);
      later.dispose();
      expect(() => throwIfRasterizationFailed(bad), throwsA(isA<ui.PictureRasterizationException>()));
      await expectLater(detachImage(bad), throwsA(isA<ui.PictureRasterizationException>()));
      expect(bad.debugDisposed, isTrue, reason: 'the original was not released when detaching failed');
      // Impeller does not report failures in `drawImage` (see above), so this path exists only on
      // Skia.
    }, skip: ui.ImageFilter.isShaderFilterSupported ? 'Impeller does not report failed rasterization in drawImage' : null);

    test('detachImage returns a copy with the same bytes and releases the original', () async {
      final a = await drawToImage(300, 200, (c) {
        c.drawPaint(ui.Paint()..color = const ui.Color(0x80336699));
        c.drawRect(const ui.Rect.fromLTWH(10, 20, 100, 50), ui.Paint()..color = const ui.Color(0xFFEEDDCC));
      });
      final want = await _bytes(a);
      final n = debugDetachCount;
      final b = await detachImage(a);
      expect(debugDetachCount, n + 1);
      expect((b.width, b.height), (300, 200));
      expect(_firstDiff(want, await _bytes(b)), -1);
      expect(a.debugDisposed, isTrue);
      expect(debugChainBytes, 0);
      b.dispose();
    });

    test('every render detaches its result with detachImage', () async {
      final n = debugDetachCount;
      (await render(docs['locals']!, DocPurpose.viewport, lod: 1, async: false));
      debugUseSyncRaster = true;
      expect(debugDetachCount, greaterThan(n));
      expect(debugChainBytes, 0, reason: 'the chain should be cut at the end of a render');
    });

    test('the chain is cut midway when it exceeds kChainBudgetBytes', () async {
      // A pass of 2048² is 16 MB, so with a budget of 256 MB the result of pass 16 is detached.
      const size = 2048;
      await detachImage(await drawToImage(8, 8, (c) {})).then((i) => i.dispose()); // Resets the count.
      final n = debugDetachCount;
      var cur = await drawToImage(size, size, (c) => c.drawPaint(ui.Paint()..color = const ui.Color(0xFF102030)));
      for (var i = 1; i < 20; i++) {
        final prev = cur;
        cur = await drawToImage(size, size, (c) => c.drawImage(prev, ui.Offset.zero, ui.Paint()));
        prev.dispose();
        expect(debugChainBytes, lessThan(kChainBudgetBytes));
      }
      expect(debugDetachCount, n + 1);
      expect((await _bytes(cur)).sublist(0, 4), [0x10, 0x20, 0x30, 0xFF]);
      cur.dispose();
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('cached coverage and checkpoints are independent images: over 40 strokes in a row, the number of detaches per render does not grow', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      var doc = docs['locals']!;
      final brushLocal = doc.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
      final brush = brushLocal.components.whereType<BrushComponent>().first;
      final counts = <int>[];
      for (var i = 0; i < 40; i++) {
        doc = doc.updateLocal(brushLocal.id, (l) {
          final b = l.components.whereType<BrushComponent>().first;
          return l.updateComponent(
            brush.id,
            (_) => b.copyWith(
              strokes: [
                ...b.strokes,
                strokeOf('s_chain_$i', [Vec2(40.0 + 15 * i, 60), Vec2(60.0 + 15 * i, 300)], radius: 12),
              ],
            ),
          );
        });
        final n = debugDetachCount;
        final r = await ex.render(
          DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: 1),
        );
        r.dispose();
        counts.add(debugDetachCount - n);
      }
      // The first render stores the image after warp and the mask of every local adjustment. Each
      // later one detaches the final result, the coverage of the component (once more when it is
      // composed) and the mask of the local adjustment.
      final later = counts.skip(1);
      expect(later.reduce((a, b) => a > b ? a : b), lessThanOrEqualTo(4), reason: '$counts');
      expect(counts.last, lessThanOrEqualTo(counts[1] + 1), reason: '$counts');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });

  group('settlePass and detection', () {
    test('after settlePass the content is right and can be read back', () async {
      final r = ui.PictureRecorder();
      ui.Canvas(r).drawPaint(ui.Paint()..color = const ui.Color(0xFF204060));
      final pic = r.endRecording();
      final img = pic.toImageSync(300, 300);
      pic.dispose();
      await settlePass(img);
      final px = await _bytes(img);
      expect(px.sublist(0, 4), [0x20, 0x40, 0x60, 0xFF]);
      expect(px.sublist(px.length - 4), [0x20, 0x40, 0x60, 0xFF]);
      img.dispose();
    });

    test('the detected maximum texture size is 4096, 8192 or 16384', () async {
      final max = await GpuLimits.probe();
      expect([4096, 8192, 16384], contains(max));
      expect(GpuLimits.maxTextureSize, max);
    });
  });
}
