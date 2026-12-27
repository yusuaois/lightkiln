// Yielding at the source level. Spot heal search computes its canonical layer from full-size pixels
// with checkpoints between blocks and before scaling, and uploads m = 0 in blocks and composes
// them. With yielding, without, and with one upload the bytes are the same. Other renders neither
// yield nor split there (`_Run.yieldingBlock` is on only for the search and for preloading the
// source).
//
// After a cancel during the search, only cached images are alive, and searching again on the same
// cache matches a search from the start.
//
// The host is Skia, where detaching reads back and m = 0 is uploaded at once by default.
// `debugBlockLevel0` turns on the path with blocks and `DocRenderExecutor.debugSourceBlock` makes
// them smaller; Impeller on devices uses blocks by default.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;

const _w = 1300, _h = 900;

Future<Uint8List> _bytes(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

int _diff(Uint8List a, Uint8List b) {
  if (a.length != b.length) return -1;
  var n = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) n++;
  }
  return n;
}

EditDocument _doc() => EditDocument(
  source: sourceOf(_w, _h),
  develop: const DevelopParams(denoiseLuma: 30),
  retouch: RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r'),
        strokes: [
          RetouchStroke(
            stroke: strokeOf('c', const [Vec2(500, 400), Vec2(620, 430)], radius: 24, hardness: 0.7),
            toolId: 'clone',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(160, -120)),
          ),
          RetouchStroke(
            stroke: strokeOf('h', const [Vec2(900, 600), Vec2(960, 640)], radius: 18, hardness: 0.6),
            toolId: 'heal',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(-200, 80)),
          ),
        ],
      ),
    ],
  ),
);

/// Waits up to 2 seconds until only the cached images are alive. On devices, readbacks for pacing
/// hold a 1×1 image each and release it a little later.
Future<void> _settled(LiveImages live, TileCache cache) async {
  for (var i = 0; i < 400 && live.count != cache.length; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image, level;
  late SourcePixels pixels;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 8, sensorNoise: 2);
    pixels = await sourcePixelsOf(image);
    // Like a RAW: the image at hand is level 1, with the full-size pixels attached.
    level = await pyramidLevelFromPixels(shaders, pixels, 1);
    SourcePixels.attach(level, pixels);
  });

  tearDown(() {
    debugBlockLevel0 = null;
    DocRenderExecutor.debugSourceBlock = null;
  });

  tearDownAll(() {
    image.dispose();
    level.dispose();
  });

  test('pyramid in blocks: pausing between blocks matches not pausing; m = 0 composed from blocks matches one upload (whole layer, a region)', () async {
    final whole0 = await pixels.upload(const TileRect(0, 0, _w, _h));
    final ref0 = await _bytes(whole0);
    whole0.dispose();
    const region = TileRect(130, 70, 1090, 830);
    final regionImg = await pixels.upload(region);
    final refRegion = await _bytes(regionImg);
    regionImg.dispose();
    for (final m in [0, 1, 2]) {
      for (final r in [null, region]) {
        debugBlockLevel0 = null;
        final plain = await pyramidLevelFromPixels(shaders, pixels, m, block: 256, region: m == 0 ? r : null);
        final plainBytes = await _bytes(plain);
        plain.dispose();
        debugBlockLevel0 = true;
        var paused = 0;
        final yielded = await pyramidLevelFromPixels(
          shaders,
          pixels,
          m,
          block: 256,
          region: m == 0 ? r : null,
          blockLevel0: true,
          checkpoint: () async {
            paused++;
            await Future<void>.delayed(const Duration(milliseconds: 2));
          },
        );
        final yieldedBytes = await _bytes(yielded);
        yielded.dispose();
        final what = 'm = $m${m == 0 && r != null ? ', region $r' : ''}';
        expect(paused, greaterThan(2), reason: '$what: should pause between blocks');
        expect(_diff(yieldedBytes, plainBytes), 0, reason: '$what: with pauses ≠ without');
        if (m == 0) expect(_diff(yieldedBytes, r == null ? ref0 : refRegion), 0, reason: '$what: composed from blocks ≠ one upload');
      }
    }
  });

  test('spot heal search: at the source level (a frame that is not a pyramid level, finer than the image at hand), pausing at every checkpoint matches not pausing and one upload', () async {
    final doc = _doc();
    // Radius 10 C px: the frame of the search is scaled so that the radius becomes 8 pixels. It is
    // not a pyramid level and is finer than level 1 at hand.
    final spot = RetouchStroke(
      stroke: strokeOf('s', const [Vec2(640, 300), Vec2(680, 310)], radius: 10, hardness: 0.6),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final d = doc.copyWith(
      retouch: RetouchStack(
        layers: [doc.retouch.layers.single.copyWith(strokes: [...doc.retouch.layers.single.strokes, spot])],
      ),
    );
    final frame = DocRenderExecutor.spotSearchFrame(d.source, spot.stroke);
    expect(frame.width > level.width && frame.width < _w, isTrue, reason: '$frame should be finer than the image at hand and coarser than full size');
    var pauses = 0;
    Future<(Uint8List, Vec2?)> search({required bool yieldEverywhere}) async {
      pauses = 0;
      Uint8List? got;
      DocRenderExecutor.debugSpotInput = (rgba, f, w) => got = Uint8List.fromList(rgba);
      try {
        final offset = await DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 256 << 20)).searchSpotHeal(
          d,
          spot.id,
          CanonicalSource(level, d.source),
          pause: yieldEverywhere
              ? () {
                  pauses++;
                  return Future<void>.delayed(const Duration(milliseconds: 1));
                }
              : null,
        );
        return (got!, offset);
      } finally {
        DocRenderExecutor.debugSpotInput = null;
      }
    }

    DocRenderExecutor.spotScoreInIsolate = false;
    try {
      debugBlockLevel0 = false;
      final (whole, wholeOffset) = await search(yieldEverywhere: false);
      final wholePauses = (await search(yieldEverywhere: true), pauses).$2;
      debugBlockLevel0 = true;
      DocRenderExecutor.debugSourceBlock = 256;
      final (plain, plainOffset) = await search(yieldEverywhere: false);
      final (yielded, yieldedOffset) = await search(yieldEverywhere: true);
      expect(_diff(plain, whole), 0, reason: 'upload in blocks ≠ one upload (the block read back)');
      expect(_diff(yielded, plain), 0, reason: 'with pauses ≠ without (the block read back)');
      expect([plainOffset, yieldedOffset], [wholeOffset, wholeOffset]);
      // 1300×900 in blocks of 256 is 6 × 4: 23 more checkpoints between blocks, and one before
      // scaling.
      expect(pauses, greaterThanOrEqualTo(wholePauses + 23), reason: 'should pause between blocks ($wholePauses times with one upload)');
    } finally {
      DocRenderExecutor.spotScoreInIsolate = true;
    }
  });

  test('other renders do not yield or split: a whole-layer render with a frame that is not a pyramid level pauses as often as before', () async {
    final doc = _doc();
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), 1061, 735);
    var pauses = 0;
    Future<Uint8List> run() async {
      final r = await DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 256 << 20)).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.historySnapshot,
          source: CanonicalSource(level, doc.source),
          canonicalFrame: frame,
          pause: () {
            pauses++;
            return null;
          },
        ),
      );
      final b = await _bytes(r.image);
      r.image.dispose();
      return b;
    }

    debugBlockLevel0 = false;
    final whole = await run();
    final wholePauses = pauses;
    pauses = 0;
    debugBlockLevel0 = true;
    DocRenderExecutor.debugSourceBlock = 256;
    final again = await run();
    expect(pauses, wholePauses, reason: 'a whole-layer render should not pause between source blocks');
    expect(_diff(again, whole), 0);
  });

  test('cancel during the search (between source blocks, and on the whole-layer path): only cached images are alive; searching again on the same cache matches a search from the start', () async {
    final doc = _doc();
    final spot = RetouchStroke(
      stroke: strokeOf('s', const [Vec2(640, 300), Vec2(680, 310)], radius: 10, hardness: 0.6),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final d = doc.copyWith(
      retouch: RetouchStack(
        layers: [doc.retouch.layers.single.copyWith(strokes: [...doc.retouch.layers.single.strokes, spot])],
      ),
    );
    // Cancel at checkpoint [cancelAt] (0: never).
    var cancelAt = 0, pauses = 0;
    var cancelled = false;
    Future<(Uint8List, Vec2?)> search(TileCache cache) async {
      pauses = 0;
      cancelled = false;
      Uint8List? got;
      DocRenderExecutor.debugSpotInput = (rgba, f, w) => got = Uint8List.fromList(rgba);
      try {
        final offset = await DocRenderExecutor(shaders, cache: cache).searchSpotHeal(
          d,
          spot.id,
          CanonicalSource(level, d.source),
          isCancelled: () => cancelled,
          pause: () {
            if (++pauses != cancelAt) return null;
            cancelled = true;
            return Future<void>.value();
          },
        );
        return (got!, offset);
      } finally {
        DocRenderExecutor.debugSpotInput = null;
      }
    }

    DocRenderExecutor.spotScoreInIsolate = false;
    debugBlockLevel0 = true;
    DocRenderExecutor.debugSourceBlock = 256;
    try {
      for (final whole in [false, true]) {
        DocRenderExecutor.debugSpotWholeLayer = whole;
        cancelAt = 0;
        final (ref, refOffset) = await search(TileCache(budgetBytes: 256 << 20));
        final total = pauses;
        // 1300×900 in blocks of 256 is 6 × 4: 23 checkpoints between blocks.
        expect(total, greaterThan(23), reason: 'whole=$whole');
        // Every third checkpoint and the last one.
        for (final k in [for (var k = 1; k < total; k += 3) k, total]) {
          final what = 'whole=$whole, cancelled at checkpoint $k / $total';
          final cache = TileCache(budgetBytes: 256 << 20);
          final live = LiveImages();
          try {
            cancelAt = k;
            await expectLater(search(cache), throwsA(isA<DocRenderCancelled>()), reason: what);
            await _settled(live, cache);
            expect(live.count, cache.length, reason: '$what: only cached images are alive');
            cancelAt = 0;
            final (got, offset) = await search(cache);
            expect(_diff(got, ref), 0, reason: '$what: the block read back after continuing ≠ a search from the start');
            expect(offset, refOffset, reason: what);
            await _settled(live, cache);
            expect(live.count, cache.length, reason: what);
            cache.clear();
            expect(live.count, 0, reason: what);
          } finally {
            live.stop();
          }
        }
      }
    } finally {
      DocRenderExecutor.debugSpotWholeLayer = null;
      DocRenderExecutor.spotScoreInIsolate = true;
    }
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('preloading the source: uploads blocks of 1024 and pauses between them; a cancel leaves no image, and the next try matches one upload', () async {
    debugBlockLevel0 = true;
    final doc = EditDocument(source: sourceOf(_w, _h));
    var cancelled = false;
    Future<int> prewarm(TileCache cache, {bool cancel = false}) async {
      cancelled = false;
      final before = SourcePixels.debugUploadedPixels;
      final job = DocRenderExecutor(shaders, cache: cache).prewarmSource(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(level, doc.source),
          outputLod: 0,
          prefetch: true,
          isCancelled: () => cancelled,
          pause: () {
            cancelled = cancel;
            return cancel ? Future<void>.value() : null;
          },
        ),
        const TileRect(100, 100, 1250, 880),
      );
      cancel ? await expectLater(job, throwsA(isA<DocRenderCancelled>())) : await job;
      return SourcePixels.debugUploadedPixels - before;
    }

    final cache = TileCache(budgetBytes: 256 << 20);
    final live = LiveImages();
    try {
      expect(await prewarm(cache, cancel: true), 1024 * _h, reason: 'stopped before the second block');
      await _settled(live, cache);
      expect((live.count, cache.length), (0, 0));
      expect(await prewarm(cache), _w * _h);
      await _settled(live, cache);
      expect((live.count, cache.length), (1, 1));
      final got = await _bytes(cache.debugImages.single.$2);
      expect(_diff(got, await _bytes(image)), 0);
      expect(await prewarm(cache), 0, reason: 'already in the cache');
    } finally {
      live.stop();
      cache.clear();
    }
  });
}
