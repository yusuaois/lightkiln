// Scheduling of the preview area: priorities and yielding (RenderScheduler), LOD and delay of the
// base layer (preview), preloading, and the order in which pictures change during continuous edits.
// For the rules of showing tiles see viewport_render_state_test.dart, for random sequences
// render/v2/schedule_random_test.dart.
//
// - RenderScheduler: a task waits at its checkpoints for those with higher priority. During an
//   interaction preloading is canceled and the limit of the per-frame backlog is lower. Detection
//   of the idle state.
// - Base layer: after it is attached it gives a draft, then the real frame, and tells the overlay.
//   Its LOD is the finer of the level of the preview quality and the one that covers the physical
//   pixels of the screen. During a drag it follows the dragging edge. The preview quality "low"
//   does not match the screen.
// - The document changes while tiles cover the viewport: the tiles change first (shownDoc is the
//   new document), and the base layer waits until idle, or is drawn at once when zooming out makes
//   it visible. When the output geometry changes while the preview is not on screen, the old base
//   layer is dropped and a new one drawn on return.
// - Preloading: when everything visible is sharp and the app is idle, the ring of tiles around the
//   viewport goes to the cache at preload priority, not to the screen. A pan shows them from the
//   cache without a render, and once shown they are normal entries. Nothing is preloaded during an
//   interaction. The side of the movement comes first, with one more row.
// - Continuous edits (the next stroke comes before the previous one is rendered): intermediate
//   states reach the screen too, and the document shown advances in the order of the commits,
//   instead of everything appearing when they stop.
// - Coarser tiles during a slider drag (the default on Android): only once parameters change. The
//   level changes only when the batch is complete, so the viewport stays covered. Tiles of the drag
//   equal the cold render of their level, and after the release the original level is back and
//   equals the cold render. Nothing is coarser when the next level is the base layer.
// - Preloading switches itself off by the measured time per tile, taken after each side. Above the
//   limit it stops drawing the ring and measures one side again after a while. Batches that add
//   newly visible tiles are recorded but not part of the estimate.
// - Photos with a level too large for one texture (very wide ones; wide-range photos at half that
//   size, since a pixel takes two texels): the base layer falls back to a level that fits, and the
//   visible tiles are complete as usual.
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/render/gpu_limits.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/utils/monotonic.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';
import 'helpers/wide_samples.dart';

const int _w = 480, _h = 320;

/// Display size: at zoom 1 the picture takes about 120×80 physical pixels (just enough for the base
/// at LOD 2), 2× needs LOD 1 and 4× LOD 0.
const _display = Size(40, 80 / 3);

/// Waits until [ok] is true. Returns false on a timeout.
Future<bool> until(bool Function() ok, {int timeoutMs = 20000}) async {
  final sw = Stopwatch()..start();
  while (!ok()) {
    if (sw.elapsedMilliseconds > timeoutMs) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ui.Image image;
  late EditDocument doc;

  final coarseDefault = ViewportRenderNotifier.dragCoarserTiles;
  final maxTileMsDefault = ViewportRenderNotifier.prefetchMaxTileMs;

  setUpAll(() async {
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    doc = sampleDocs(_w, _h)['locals']!;
    ViewportRenderNotifier.debugWarmup = false;
  });
  tearDownAll(() {
    ViewportRenderNotifier.debugWarmup = true;
    image.dispose();
  });
  // Most cases run without coarser tiles and with the ring always drawn, since on the host the
  // software rasterizer needs more time per tile than the limit that switches preloading off, and
  // coarser tiles are the default on Android. The cases for these two turn them on.
  setUp(() {
    ViewportRenderNotifier.dragCoarserTiles = false;
    ViewportRenderNotifier.prefetchMaxTileMs = double.infinity;
    addTearDown(() {
      ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    });
  });
  setUp(() {
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
  });

  Future<ViewportHarness> harness({bool attach = true, bool matchScreen = false}) async {
    final h = await ViewportHarness.create(
      image: image,
      display: _display,
      idleEdge: 130,
      draggingEdge: 70,
      matchScreen: matchScreen,
      attach: attach,
    );
    addTearDown(h.dispose);
    return h;
  }

  EditDocument exposed(EditDocument d, double v) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  /// The zoom that selects output LOD [lod]. It depends on the DPR of the test environment (3.0 on
  /// the host, others on phones and Windows), so it cannot be a constant.
  double zoomFor(ViewportHarness h, EditDocument d, int lod) {
    for (var z = 1.0; z < 64; z *= 1.19) {
      if (h.displayLod(d, z) == lod) return z;
    }
    fail('no zoom selects LOD $lod');
  }

  group('RenderScheduler', () {
    test('a task of low priority waits at its checkpoint for those of higher priority, but not for equal or lower ones', () async {
      final s = RenderScheduler();
      final preview = s.begin(RenderLane.preview);
      final prefetch = s.begin(RenderLane.prefetch);
      expect(preview.pause(), isNull);
      final wait = prefetch.pause();
      expect(wait, isNotNull, reason: 'a preview is being drawn: preloading waits');
      final visible = s.begin(RenderLane.visible);
      final previewWait = preview.pause();
      expect(previewWait, isNotNull, reason: 'visible tiles are being drawn: the preview waits');
      expect(visible.pause(), isNull);
      var prefetchWoke = false, previewWoke = false;
      unawaited(wait!.then((_) => prefetchWoke = true));
      unawaited(previewWait!.then((_) => previewWoke = true));
      visible.end();
      await Future<void>.delayed(Duration.zero);
      expect(previewWoke, isFalse, reason: 'a visible batch has just ended: the frame that shows it goes first');
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(previewWoke, isTrue);
      expect(prefetchWoke, isFalse, reason: 'the preview has not ended yet');
      preview.end();
      await Future<void>.delayed(Duration.zero);
      expect(prefetchWoke, isFalse);
      expect(prefetch.pause(), isNotNull, reason: 'the preview has just ended: a new request waits too');
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(prefetchWoke, isTrue);
      expect(prefetch.pause(), isNull);
      prefetch.end();
      prefetch.end(); // An extra call does no harm.
      expect(s.debugActiveTasks, 0);
      expect(s.debugWaiting, 0);
    });

    test('a task that puts nothing on screen ends (presents: false): lower ones go on at once without a grace period', () async {
      final s = RenderScheduler();
      final visible = s.begin(RenderLane.visible);
      final preview = s.begin(RenderLane.preview);
      final wait = preview.pause();
      expect(wait, isNotNull);
      var woke = false;
      unawaited(wait!.then((_) => woke = true));
      visible.end(presents: false);
      await Future<void>.delayed(Duration.zero);
      expect(woke, isTrue, reason: 'a batch that changed nothing on screen has ended: waiting tasks go on at once');
      expect(preview.pause(), isNull);
      // It does not affect the grace period left by tasks that ended before.
      final again = s.begin(RenderLane.visible)..end();
      expect(preview.pause(), isNotNull, reason: 'a batch that changes the screen has just ended: waits as usual');
      s.begin(RenderLane.visible).end(presents: false);
      expect(preview.pause(), isNotNull, reason: 'the grace period of the previous batch is still running');
      again.end();
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(preview.pause(), isNull);
      preview.end();
      expect(s.debugActiveTasks, 0);
      expect(s.debugWaiting, 0);
    });

    test('interaction: preloading is canceled, visible tiles are not; the per-frame backlog limit is lower while painting, but not during a slider drag', () {
      final s = RenderScheduler();
      addTearDown(() => GpuPacer.backlogMs = GpuPacer.kDefaultBacklogMs);
      final prefetch = s.begin(RenderLane.prefetch);
      final visible = s.begin(RenderLane.visible);
      expect(prefetch.cancelled, isFalse);
      s.interactionBegan();
      expect(s.interacting, isTrue);
      expect(prefetch.cancelled, isTrue);
      expect(visible.cancelled, isFalse);
      expect(GpuPacer.backlogMs, GpuPacer.kInteractiveBacklogMs);
      s.interactionEnded();
      expect(prefetch.cancelled, isFalse);
      expect(GpuPacer.backlogMs, GpuPacer.kDefaultBacklogMs);
      s.setDragging(true);
      expect(s.interacting, isTrue);
      expect(prefetch.cancelled, isTrue);
      expect(GpuPacer.backlogMs, GpuPacer.kDefaultBacklogMs);
      s.setDragging(false);
      visible.end();
      expect(GpuPacer.backlogMs, GpuPacer.kInteractiveBacklogMs, reason: 'only preloading is drawing, so the backlog limit is lower');
      prefetch.end();
      expect(GpuPacer.backlogMs, GpuPacer.kDefaultBacklogMs);
    });

    test('idle: no interaction, visible render or preview, for a while', () async {
      final s = RenderScheduler();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(s.idleFor(const Duration(milliseconds: 20)), isTrue);
      final t = s.begin(RenderLane.visible);
      expect(s.canPrefetch, isFalse);
      expect(s.idleFor(Duration.zero), isFalse);
      t.end();
      expect(s.canPrefetch, isTrue);
      expect(s.idleFor(const Duration(milliseconds: 40)), isFalse, reason: 'has just ended: not idle for long enough');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(s.idleFor(const Duration(milliseconds: 40)), isTrue);
      // Background renders do not count as busy.
      final b = s.begin(RenderLane.background);
      expect(s.idleFor(const Duration(milliseconds: 40)), isTrue);
      b.end();
    });

    test('the grace period and the idle time use the monotonic clock, not the system time', () async {
      // With DateTime.now(), setting the system time back by an hour would extend the grace period
      // by an hour, so that histograms and preloading stay paused, and the time since the last work
      // would be negative and never count as idle. Replace the monotonic clock by a fake one to see
      // that the scheduler uses only it.
      var now = const Duration(seconds: 100);
      debugMonotonicNow = () => now;
      addTearDown(() => debugMonotonicNow = null);
      final s = RenderScheduler();
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isTrue, reason: 'has not been busy yet');

      final visible = s.begin(RenderLane.visible);
      final background = s.begin(RenderLane.background);
      expect(background.pause(), isNotNull, reason: 'visible tiles are being drawn');
      visible.end();
      // Just ended: still waits during the grace period.
      expect(background.pause(), isNotNull, reason: 'the frame that shows it goes first');
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isFalse);
      // The grace period is over. Only the monotonic clock has moved, and the system time does not
      // matter.
      now += RenderScheduler.kPresentGrace + const Duration(milliseconds: 1);
      expect(background.pause(), isNull, reason: 'the grace period has passed on the monotonic clock');
      background.end();
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isFalse, reason: 'less than 500 ms since the last work');
      now += RenderScheduler.kIdleBeforePrefetch;
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isTrue);
      // The clock stands still, so the grace period never ends (DateTime is not used).
      final v2 = s.begin(RenderLane.visible);
      final b2 = s.begin(RenderLane.background);
      v2.end();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(b2.pause(), isNotNull, reason: 'the fake clock did not move, so the grace period is not over (80 ms of real time do not count)');
      now += const Duration(milliseconds: 50);
      expect(b2.pause(), isNull);
      b2.end();
    });

    test('the grace period ends exactly at the check: a task told to wait is always woken (the clock passes the end between two reads)', () async {
      // The scheduler checks whether the grace period is still running and then computes how long
      // the timer needs. If each read the clock on its own and the grace period ended in between,
      // the first would say "wait" and the second would set no timer, since the time has passed.
      // The waiting task would then never be woken unless another task ended. Use a clock that
      // advances 2 µs per read.
      var now = const Duration(seconds: 100);
      var step = Duration.zero;
      debugMonotonicNow = () {
        final t = now;
        now += step;
        return t;
      };
      addTearDown(() => debugMonotonicNow = null);
      const us = Duration(microseconds: 1);

      // At the moment of asking whether to wait (`pause`).
      final s = RenderScheduler();
      final visible = s.begin(RenderLane.visible);
      final preview = s.begin(RenderLane.preview);
      visible.end(); // the grace period ends at now + kPresentGrace
      now += RenderScheduler.kPresentGrace - us; // 1 µs before the end
      step = us * 2;
      final wait = preview.pause();
      expect(wait, isNotNull, reason: 'still in the grace period: must wait');
      step = Duration.zero;
      now += const Duration(seconds: 1);
      var woke = false;
      unawaited(wait!.then((_) => woke = true));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(woke, isTrue, reason: 'the grace period ended after the decision to wait, and nobody woke the task');
      preview.end();
      expect(s.debugWaiting, 0);
    });

    test('the grace period, extended by a task that ended later, ends exactly when the timer fires: the waiting task is woken all the same', () async {
      var now = const Duration(seconds: 100);
      var step = Duration.zero;
      debugMonotonicNow = () {
        final t = now;
        now += step;
        return t;
      };
      addTearDown(() => debugMonotonicNow = null);
      const us = Duration(microseconds: 1);
      // At the moment when the timer fires (`_wake`). It was set for the end before the extension.
      final s2 = RenderScheduler();
      final v1 = s2.begin(RenderLane.visible);
      final p1 = s2.begin(RenderLane.preview), p2 = s2.begin(RenderLane.preview);
      v1.end();
      final w1 = p1.pause(), w2 = p2.pause(); // the timer is set for the grace period at this moment
      expect(w1 != null && w2 != null, isTrue);
      final v2 = s2.begin(RenderLane.visible);
      now += const Duration(microseconds: 1500);
      final extended = now + RenderScheduler.kPresentGrace;
      v2.end(); // extends the grace period by 1.5 ms
      // The real timer fires after about 41 ms. The fake clock is then 1 µs before the end of the
      // extended grace period and advances 2 µs per read.
      now = extended - us;
      step = us * 2;
      var woke2 = 0;
      unawaited(w1!.then((_) => woke2++));
      unawaited(w2!.then((_) => woke2++));
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 30));
      step = Duration.zero;
      now += const Duration(seconds: 1);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(woke2, 2, reason: 'the timer fired and decided to wait on without setting another timer, so nobody woke the task');
      p1.end();
      p2.end();
      expect(s2.debugWaiting, 0);
    });

    test('histogram and thumbnails (background level): wait for visible tiles and the preview but not for preloading; an interaction does not cancel them; turn() waits for its turn', () async {
      final s = RenderScheduler();
      final prefetch = s.begin(RenderLane.prefetch);
      final background = s.begin(RenderLane.background);
      expect(background.pause(), isNull, reason: 'preloading is drawing: the background level does not wait');
      expect(prefetch.pause(), isNotNull, reason: 'the background level is drawing: preloading waits');
      s.interactionBegan();
      expect(background.cancelled, isFalse);
      expect(prefetch.cancelled, isTrue);
      s.interactionEnded();
      final preview = s.begin(RenderLane.preview);
      var turned = false;
      unawaited(background.turn().then((_) => turned = true));
      await Future<void>.delayed(Duration.zero);
      expect(turned, isFalse, reason: 'the preview is being drawn');
      // A visible batch starts when the preview ends: keep waiting.
      final visible = s.begin(RenderLane.visible);
      preview.end();
      await Future<void>.delayed(Duration.zero);
      expect(turned, isFalse, reason: 'visible tiles are being drawn');
      visible.end();
      await Future<void>.delayed(Duration.zero);
      expect(turned, isFalse, reason: 'the frame that shows this batch goes first');
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(turned, isTrue);
      background.end();
      prefetch.end();
      expect(s.debugActiveTasks, 0);
      // The preloading task that asked before: the background level has just ended, so it is
      // released a little later.
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(s.debugWaiting, 0);
    });
  });

  group('base layer', () {
    test('gives an image and tells the overlay after it is attached; rules for its LOD', () async {
      final h = await harness();
      final c = h.container;
      final gen0 = c.read(renderedPreviewGenerationProvider);
      h.setDoc(doc);
      await h.quiet(what: 'first frame');

      expect(h.state.base, isNotNull);
      expect(identical(h.state.baseDoc, doc), isTrue);
      expect(identical(h.state.shownDoc, doc), isTrue, reason: 'no tiles: the picture is the base layer');
      expect(identical(c.read(lastRenderedDocumentProvider), doc), isTrue);
      expect(c.read(developOutputProvider), isNotNull);
      expect(c.read(renderedPreviewGenerationProvider) - gen0, greaterThanOrEqualTo(2), reason: 'one draft and one real frame');
      expect((h.state.base!.width, h.state.base!.height), (120, 80), reason: 'preview edge 130: LOD 2');
      await h.expectShowsCurrent('first frame');

      // The dragging edge applies during a drag (70 → LOD 3).
      expect(h.notifier.baseLodFor(doc, dragging: false), 2);
      expect(h.notifier.baseLodFor(doc, dragging: true), 3);

      // The picture has more physical pixels on screen than this level, so it matches the screen
      // with a finer one.
      c.read(previewEdgesProvider.notifier).set((idle: 130, dragging: 70, matchScreen: true));
      // The screen needs 180×120 physical pixels: LOD 2 has 120×80, which is not enough, and LOD 1
      // has 240×160. Derive the display size from the DPR of this device, since a fixed size would
      // need too few pixels at a low DPR.
      final big = Size(180 / h.dpr, 120 / h.dpr);
      c.read(hiResDisplaySizeProvider.notifier).set(big);
      final need = (big.width * h.dpr, big.height * h.dpr);
      final lod = h.notifier.baseLodFor(doc, dragging: false);
      expect(lod, lessThan(2), reason: 'the screen needs ${need.$1}×${need.$2} pixels');
      expect(_w / (1 << lod), greaterThanOrEqualTo(need.$1), reason: 'the base layer has at least the physical pixels of the screen');
      expect(_w / (1 << (lod + 1)), lessThan(need.$1), reason: 'and is not finer than needed');
      await h.quiet(what: 'match the screen');
      expect(h.state.base!.width, (_w / (1 << lod)).ceil());
      expect(h.notifier.baseLodFor(doc, dragging: true), 3, reason: 'may be some levels coarser during a drag');

      // Preview quality "low" saves power on purpose and does not match the screen.
      c.read(previewEdgesProvider.notifier).set((idle: 130, dragging: 70, matchScreen: false));
      expect(h.notifier.baseLodFor(doc, dragging: false), 2);
      await h.quiet(what: 'low quality');
      expect(h.state.base!.width, 120);
    });

    test('the base layer is not drawn while the main preview is not on screen; when the output geometry changes meanwhile, the old base layer is dropped', () async {
      final h = await harness();
      h.setDoc(doc);
      await h.quiet();
      final before = h.state.base;
      expect(before, isNotNull);
      h.notifier.detachBase();
      // Off screen with only a change of the adjustments: the base layer is kept to bridge the
      // return.
      h.setDoc(exposed(doc, 0.4));
      await h.quiet();
      expect(identical(h.state.base, before), isTrue, reason: 'off screen: not drawn');
      // Crop: the frame has changed, and the old base layer must not be stretched into it.
      final cropped = doc.copyWith(
        geometry: doc.geometry.copyWith(crop: const CropBox(x: 0.1, y: 0.1, width: 0.5, height: 0.8)),
      );
      h.setDoc(cropped);
      expect(h.state.base, isNull);
      h.notifier.attachBase();
      await h.quiet();
      expect(identical(h.state.baseDoc, cropped), isTrue);
      await h.expectShowsCurrent('back to the main preview');
    });

    test('the next photo is awaited until it is drawn, but not while the main preview is not on screen', () async {
      final h = await harness();
      final photo = h.container.read(activeFilePathProvider.notifier);
      h.setDoc(doc);
      expect(h.notifier.awaitsBase, isTrue);
      await h.quiet(what: 'first photo');
      expect(h.notifier.awaitsBase, isFalse);
      await photo.set('b.jpg');
      expect(h.notifier.awaitsBase, isTrue);
      h.setDoc(exposed(doc, 0.5));
      await h.quiet(what: 'second photo');
      expect(h.notifier.awaitsBase, isFalse);
      h.notifier.detachBase();
      await photo.set('c.jpg');
      expect(h.notifier.awaitsBase, isFalse);
    });
  });

  test('RAW from the decode cache, whose pixels come later: the next finer source level is warmed up once the pixels arrive', () async {
    // The source of a RAW is a reduced image (level m of the pyramid) plus the full-size pixels.
    // After the first real frame of the base layer, the next finer level (m − 1) is warmed up when
    // idle. An image from the decode cache has no pixels at first, so nothing can be warmed up. It
    // must not count as done then, since the pixels are attached to the same image later.
    const fw = 960, fh = 640;
    final info = sourceOf(fw, fh);
    final full = await photoLikeSource(fw, fh);
    final bytes = (await full.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    full.dispose();
    final px = SourcePixels.copyOf(bytes, fw, fh);
    final shaders = await loadShaderRegistry();
    // The UI holds level 2 (240×160), so the next finer level is 1.
    final level = await pyramidLevelFromPixels(shaders, px, 2);
    SourcePixels.attach(level, null);
    addTearDown(() {
      SourcePixels.attach(level, null);
      level.dispose();
      px.release();
    });
    final h = await ViewportHarness.create(image: level, display: const Size(240, 160));
    addTearDown(h.dispose);
    final cache = h.container.read(renderCacheProvider);
    final d = EditDocument(source: info, develop: const DevelopParams(exposure: 0.2));
    h.setDoc(d);
    await h.quiet(what: 'first frame without pixels');
    expect(h.state.base, isNotNull);

    // The pixels arrive, attached to the same image. In the app hiResSourceProvider changes then,
    // and the base layer checks again. Here another way makes it run again.
    SourcePixels.attach(level, px);
    h.container.read(previewEdgesProvider.notifier).set((idle: 2400, dragging: 800, matchScreen: true));
    await h.quiet(what: 'pixels attached');
    final again = await DocRenderExecutor(h.shaders, cache: cache).prewarmFinerLevel(CanonicalSource(level, info));
    expect(again, isFalse, reason: 'the next finer level must be in the cache (warmed up after the pixels arrived)');
    expect(cache.countOf(CacheKind.sourceLevel), greaterThan(0));
  });

  group('base layer covered by tiles', () {
    test('the tiles change first and the base layer waits until idle; it is drawn at once after zooming out', () async {
      final h = await harness();
      final p1 = doc, p2 = exposed(doc, 0.3), p3 = exposed(doc, 0.6);
      h.setDoc(p1);
      h.view(4);
      await h.quiet(what: 'zoom in');
      expect(h.state.complete, isTrue);
      expect(identical(h.state.baseDoc, p1), isTrue);

      final sw = Stopwatch()..start();
      h.setDoc(p2);
      expect(await until(() => h.state.complete), isTrue);
      expect(identical(h.state.shownDoc, p2), isTrue, reason: 'the tiles are visible and already show the new document');
      if (sw.elapsed < ViewportRenderNotifier.kHiddenBaseDelay) {
        expect(identical(h.state.baseDoc, p1), isTrue, reason: 'the base layer is covered, so there is no hurry');
      }
      await h.quiet(what: 'idle');
      expect(sw.elapsed, greaterThanOrEqualTo(ViewportRenderNotifier.kHiddenBaseDelay));
      expect(identical(h.state.baseDoc, p2), isTrue, reason: 'idle: the base layer catches up');
      await h.expectShowsCurrent('idle');

      // Zoom out right after the change: the base layer is visible again and does not wait for idle
      // time.
      h.setDoc(p3);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final sw2 = Stopwatch()..start();
      h.view(1);
      expect(await until(() => identical(h.state.baseDoc, p3)), isTrue);
      expect(sw2.elapsed, lessThan(ViewportRenderNotifier.kHiddenBaseDelay), reason: 'visible again: drawn at once');
      await h.quiet();
      await h.expectShowsCurrent('zoomed out');
    });
  });

  group('preloading', () {
    DocRenderRequest req(ViewportHarness h, EditDocument d, int lod) => DocRenderRequest(
      document: d,
      purpose: DocPurpose.viewport,
      source: CanonicalSource(h.image, d.source),
      outputLod: lod,
    );

    test('the ring of tiles around the viewport goes to the cache and not to the screen; a pan shows them at once, and once shown they are normal entries', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      h.setDoc(doc);
      h.view(4, const Offset(0.5, 0.5));
      await h.quiet(what: 'zoomed in, preloaded');
      final lod = h.displayLod(doc, 4);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
      final visible = h.visible(doc, lod);
      expect(h.state.tiles.keys.toSet(), visible.toSet());
      final ring = prefetchStrips(layer, visible, Offset.zero).expand((s) => s).toSet();
      expect(ring, isNotEmpty);
      expect(ring.intersection(visible.toSet()), isEmpty);
      expect(h.notifier.debugPrefetched, greaterThan(0));
      final keys = await DocRenderExecutor(h.shaders).tileKeys(req(h, doc, lod), ring);
      for (final id in ring) {
        expect(cache.contains(CacheKind.finalTile, keys[id]!), isTrue, reason: '$id must be preloaded');
        expect(h.state.tiles.containsKey(id), isFalse, reason: '$id is outside the viewport, so it is not on screen');
      }
      expect(cache.prioritiesOf(CacheKind.finalTile), contains(CachePriority.prefetch));

      // Pan by one tile: what becomes visible is all in the ring and is shown from the cache.
      final puts = cache.putsOf(CacheKind.finalTile);
      final step = 64 / layer.bounds.width;
      h.view(4, Offset(0.5 + step, 0.5));
      expect(await until(() => h.state.complete, timeoutMs: 5000), isTrue);
      final now = h.visible(doc, lod).toSet();
      expect(now.difference(visible.toSet()), isNotEmpty, reason: 'the pan reveals new tiles');
      expect(now.difference(visible.toSet()).difference(ring), isEmpty, reason: 'all newly visible tiles were preloaded');
      expect(cache.putsOf(CacheKind.finalTile), puts, reason: 'nothing was rendered again');
      await h.expectShowsCurrent('panned to a preloaded area');
      // Shown before, so evicted like normal entries, after preloaded ones that were never shown.
      final shownKeys = await DocRenderExecutor(h.shaders).tileKeys(req(h, doc, lod), now);
      for (final id in now) {
        expect(cache.contains(CacheKind.finalTile, shownKeys[id]!), isTrue);
      }
      await h.quiet(what: 'panned');
    });

    test('a document change while zoomed in: drawing the covered base layer does not make preloading wait again, and the run scheduled when the visible batch was complete takes place', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(4, const Offset(0.5, 0.5));
      await h.quiet(what: 'zoomed in, preloaded');
      expect(h.state.base, isNotNull);
      final arms = h.notifier.debugPrefetchArms;
      h.notifier.debugPrefetched = -1;
      final d1 = doc.copyWith(develop: doc.develop.copyWith(exposure: doc.develop.exposure + 0.2));
      h.setDoc(d1);
      await h.quiet(what: 'exposure changed');
      expect(identical(h.state.baseDoc, d1), isTrue, reason: 'the covered base layer was drawn when idle');
      expect(h.notifier.debugPrefetchArms - arms, 1, reason: 'drawing the covered base layer scheduled another preloading');
      expect(h.notifier.debugPrefetched, isNot(-1), reason: 'nothing was preloaded');
      await h.expectShowsCurrent('exposure changed');
      // With the base layer visible (a change after zooming out to fit), it is scheduled after the
      // base layer as usual.
      h.view(1);
      await h.quiet(what: 'smaller scale');
      final arms1 = h.notifier.debugPrefetchArms;
      h.setDoc(doc);
      await h.quiet(what: 'changed back at fit');
      expect(h.notifier.debugPrefetchArms - arms1, greaterThanOrEqualTo(1));
      await h.expectShowsCurrent('changed back at fit');
    });

    test('no preloading during an interaction, only after its end and once idle', () async {
      final h = await harness();
      h.setDoc(doc);
      h.scheduler.interactionBegan();
      h.view(4, const Offset(0.4, 0.5));
      expect(await until(() => h.state.complete), isTrue);
      h.notifier.debugPrefetched = -1;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(h.notifier.debugPrefetched, -1, reason: 'no preloading while painting');
      h.scheduler.interactionEnded();
      await h.quiet(what: 'interaction ended');
      expect(h.notifier.debugPrefetched, greaterThan(0));
    });

    test('the ring is split by side: the side of the movement comes first with one more row; none for a level with a single tile', () {
      final layer = TileLayer.output(const Size2i(640, 640), 0); // 10×10 tiles of 64
      List<TileId> t(Iterable<(int, int)> cells) => [for (final c in cells) TileId(TileSpace.output, 0, c.$1, c.$2)];
      final visible = t([(4, 4), (5, 4), (4, 5), (5, 5)]);
      final still = prefetchStrips(layer, visible, Offset.zero);
      final all = still.expand((s) => s).toSet();
      expect(all.length, 12, reason: 'the ring around 2×2 has 12 tiles');
      expect(all.every((id) => id.ix >= 3 && id.ix <= 6 && id.iy >= 3 && id.iy <= 6), isTrue);
      // Pan to the right: the column on the right comes first, and there are two.
      final right = prefetchStrips(layer, visible, const Offset(10, 0));
      expect(right.first.map((id) => id.ix).toSet(), {6, 7});
      expect(right.first.map((id) => id.iy).toSet(), {4, 5});
      // At the edge of the level: a side without tiles outside does not appear.
      final corner = prefetchStrips(layer, t([(0, 0)]), Offset.zero).expand((s) => s).toSet();
      expect(corner, t([(1, 0), (0, 1), (1, 1)]).toSet());
      expect(prefetchStrips(TileLayer.output(const Size2i(90, 60), 0), t([(0, 0)]), Offset.zero), isEmpty);
    });
  });

  group('continuous edits', () {
    late ui.Image big;
    late EditDocument p0;
    const bw = 1600, bh = 1200;

    setUpAll(() async {
      big = await photoLikeSource(bw, bh, sensorNoise: 2);
      // A document that needs hundreds of milliseconds per tile level: lens correction plus a local
      // adjustment with a raster.
      const mw = 512, mh = 384;
      final mask = Uint8List(mw * mh);
      for (var y = 0; y < mh; y++) {
        for (var x = 0; x < mw ~/ 2; x++) {
          mask[y * mw + x] = 255;
        }
      }
      final asset = MaskAsset(mask, mw, mh);
      p0 = EditDocument(
        source: sourceOf(bw, bh),
        geometry: const DocumentGeometry(
          lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: 0.1),
        ),
        locals: [
          LocalAdjustment(
            id: const NodeId('l_sam'),
            components: [
              RasterComponent(
                id: const NodeId('c_sam'),
                asset: AssetRef(asset.id, mw, mh, mask),
                frame: RasterFrame.covering(bw.toDouble(), bh.toDouble(), mw, mh),
              ),
            ],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
          ),
        ],
      );
    });
    tearDownAll(() => big.dispose());

    EditDocument withClones(int n) => p0.copyWith(
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_test'),
            strokes: [
              for (var i = 0; i < n; i++)
                RetouchStroke(
                  stroke: Stroke(
                    id: NodeId('s_$i'),
                    radius: 0.04 * bw,
                    hardness: 1,
                    points: StrokePoints.fromVecs([Vec2((0.3 + 0.12 * i) * bw, 0.6 * bh)]),
                  ),
                  toolId: 'clone',
                  toolVersion: 1,
                  data: const OffsetToolData(Vec2(0, -0.3 * bh)),
                ),
            ],
          ),
        ],
      ),
    );

    test('the viewport changes while a batch is being replaced: it yields after one tile, also when the per-frame limit is on and the batch is handed over as a whole', () async {
      // A batch that replaces outdated tiles is handed over as a whole, and with the per-frame
      // limit on (Impeller) the executor keeps finished tiles until the end before calling onTile.
      // Counting onTile calls for "yield after at least one tile" would give 0 for such a batch,
      // and all tiles of the old viewport would be drawn. Force the per-frame limit on for the
      // host.
      GpuPacer.debugEnabled = true;
      ViewportRenderNotifier.debugPrefetch = false; // only the visible batch puts something in the cache
      addTearDown(() {
        GpuPacer.debugEnabled = null;
        ViewportRenderNotifier.debugPrefetch = true;
        DocRenderExecutor.debugStepDelay = null;
      });
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.3, 0.3));
      await h.quiet(what: 'zoom in');
      final old = h.visible(doc, 0);
      if (old.length < 3) {
        markTestSkipped('a screen has only ${old.length} tiles in this environment (low DPR): too few to interrupt');
        return;
      }
      // Slow down rendering and change the document: the whole batch is replaced.
      final next = exposed(doc, 0.3);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 10));
      final before = cache.putsOf(CacheKind.finalTile);
      h.setDoc(next);
      expect(await until(() => cache.putsOf(CacheKind.finalTile) > before), isTrue, reason: 'the batch has drawn its first tile');
      // Pan elsewhere: the tiles of the old viewport are not needed, so the batch must end at the
      // next checkpoint.
      h.view(z0, const Offset(0.7, 0.7));
      await h.quiet(what: 'panned');
      DocRenderExecutor.debugStepDelay = null;
      // How many tiles that are only in the old viewport were drawn and put in the cache.
      final now = h.visible(next, 0).toSet();
      final keys = DocRenderExecutor(h.shaders).debugKeys(
        DocRenderRequest(
          document: next,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(h.image, next.source),
          outputLod: 0,
        ),
        tiles: old,
      );
      final gone = [for (final id in old) if (!now.contains(id)) id];
      final rendered = gone.where((id) => cache.contains(CacheKind.finalTile, keys['final:$id']!)).length;
      expect(gone.length, greaterThanOrEqualTo(3), reason: 'panned far enough');
      expect(rendered, lessThanOrEqualTo(2), reason: 'the batch went on drawing tiles of the old viewport after it changed ($rendered / ${gone.length})');
      await h.expectShowsCurrent('panned');
    });

    test('the next stroke comes before the previous one is rendered: intermediate states reach the screen in the order of the commits', () async {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      // Base layer at LOD 2 (400×300), zoomed in to LOD 0, where the whole level is one tile
      // (1600×1200).
      final h = await ViewportHarness.create(image: big, display: const Size(100, 75), idleEdge: 400, draggingEdge: 200);
      addTearDown(h.dispose);
      final docs = [for (var i = 0; i <= 4; i++) withClones(i)];
      h.setDoc(docs[0]);
      var zoom = 1.0;
      while (h.displayLod(docs[0], zoom) > 0) {
        zoom *= 1.25;
      }
      h.view(zoom);
      await h.quiet(what: 'zoom in', timeoutMs: 180000);
      expect(h.state.complete, isTrue);

      // Time to render a tile level once, slowed down because GPU backends are fast.
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      final renderMs = await slowRendersTo(
        120,
        () => h.coldTiles(docs[1], 0, [const TileId(TileSpace.output, 0, 0, 0)]),
      );
      expect(renderMs, greaterThanOrEqualTo(120), reason: 'the render is too fast ($renderMs ms) to test this');

      // Documents shown on screen, in order.
      final shown = <int>[];
      final sub = h.container.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, next) {
        final i = docs.indexWhere((d) => identical(d, next));
        if (i >= 0 && (shown.isEmpty || shown.last != i)) shown.add(i);
      });
      addTearDown(sub.close);
      // Four strokes in a row, half a render apart, so that each one comes in the middle of the
      // render of the previous one.
      for (var i = 1; i <= 4; i++) {
        h.setDoc(docs[i]);
        await Future<void>.delayed(Duration(milliseconds: renderMs ~/ 2));
      }
      await h.quiet(what: 'stroke finished', timeoutMs: 180000);
      expect(shown.last, 4, reason: 'all four strokes in the end');
      for (var i = 1; i < shown.length; i++) {
        expect(shown[i], greaterThan(shown[i - 1]), reason: 'advances in the order of the commits: $shown');
      }
      expect(shown.length, greaterThanOrEqualTo(2), reason: 'intermediate states were shown too: $shown');
      expect(shown.first, lessThan(4), reason: 'not everything at once after the last one: $shown');
      await h.expectShowsCurrent('stroke finished');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  // A change of the document or the photo reaches the notifier an event loop turn later, or as soon
  // as something reads a provider derived from it. That can be the notifier itself, in the middle of
  // an update.
  group('a change that the notifier has not noticed yet', () {
    // Without common tiles: what is on screen would be compared with the state, which notices.
    const here = Offset(0.2, 0.2), there = Offset(0.8, 0.8);
    late EditDocument edited, warped;

    setUp(() {
      edited = exposed(doc, 0.3);
      warped = doc.copyWith(
        geometry: const DocumentGeometry(
          lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: 0.1),
        ),
      );
      ViewportRenderNotifier.debugRecordSelEvents = true;
      addTearDown(() {
        ViewportRenderNotifier.debugRecordSelEvents = false;
        DocRenderExecutor.debugStepDelay = null;
      });
    });

    /// Calls [change] so that the notifier learns of it only when it reads what has changed.
    void unnoticed(void Function() change) => runZoned(
      change,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, f) =>
            parent.createTimer(zone, duration + const Duration(seconds: 30), f),
      ),
    );

    /// Calls [act] and, after the viewport has settled, [check]. In between nothing is rendered after
    /// [render] completes, but results come from the cache. At the end [last] is on screen.
    Future<void> run(
      ViewportHarness h, {
      Future<void>? render,
      required Future<void> Function() act,
      required void Function(List<ViewportRenderState> states) check,
      required EditDocument last,
    }) async {
      final states = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, s) => states.add(s));
      final gate = Completer<void>();
      var closed = render == null;
      render?.then((_) => closed = true);
      DocRenderExecutor.debugStepDelay = () => closed ? gate.future : Future<void>.value();
      h.notifier.debugSelEvents.clear();
      try {
        await act();
        await render;
        await Future<void>.delayed(ViewportRenderNotifier.kViewSettle * 2);
        check(states);
      } finally {
        sub.close();
        gate.complete();
        DocRenderExecutor.debugStepDelay = null;
      }
      expect(identical(h.doc, last), isTrue);
      await h.quiet(what: 'after the change');
      await h.expectShowsCurrent('after the change');
    }

    /// Both places in the cache, [there] on screen.
    Future<(ViewportHarness, double)> visitedBoth() async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      for (final place in [here, there]) {
        h.view(zoom, place);
        await h.quiet(what: '$place');
      }
      expect(h.state.complete, isTrue);
      return (h, zoom);
    }

    test('missing tiles from the cache: the picture before an edit is not reported as sharp', () async {
      final (h, zoom) = await visitedBoth();
      await run(
        h,
        act: () async {
          h.view(zoom, here);
          unnoticed(() => h.setDoc(edited));
        },
        check: (states) => expect(states.where((s) => s.complete), isEmpty),
        last: edited,
      );
    });

    test('missing tiles from the cache: after a change of geometry the old ones are not shown', () async {
      final (h, zoom) = await visitedBoth();
      await run(
        h,
        act: () async {
          h.view(zoom, here);
          unnoticed(() => h.setDoc(warped));
        },
        check: (_) => expect(h.state.tiles, isEmpty),
        last: warped,
      );
    });

    test('a batch that is just finished: the same', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0), here);
      await h.quiet(what: 'zoomed in');
      addTearDown(() => DocRenderExecutor.debugAfterLastTile = null);
      final drawn = Completer<void>();
      DocRenderExecutor.debugAfterLastTile = () async {
        DocRenderExecutor.debugAfterLastTile = null;
        unnoticed(() => h.setDoc(warped));
        drawn.complete();
      };
      await run(
        h,
        render: drawn.future,
        act: () async => h.setDoc(edited),
        check: (_) => expect(h.state.tiles, isEmpty),
        last: warped,
      );
    });

    test('the viewport settles: one batch is started', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom, here);
      await h.quiet(what: 'zoomed in');
      await run(
        h,
        act: () async {
          h.view(zoom, there);
          await Future<void>.delayed(ViewportRenderNotifier.kViewSettle ~/ 2);
          unnoticed(() => h.setDoc(edited));
        },
        check: (_) => expect(h.notifier.debugSelEvents.where((e) => e.$1.startsWith('vb ')), hasLength(1)),
        last: edited,
      );
    });

    test('the preview quality changes: the base is rendered once', () async {
      final h = await harness();
      h.setDoc(doc);
      await h.quiet(what: 'whole picture');
      var renders = 0;
      final sub = h.container.listen(renderedPreviewGenerationProvider, (_, _) => renders++);
      addTearDown(sub.close);
      await run(
        h,
        act: () async {
          unnoticed(() => h.setDoc(edited));
          h.container.read(previewEdgesProvider.notifier).set((idle: 131, dragging: 70, matchScreen: false));
        },
        check: (_) => expect(renders, 0),
        last: edited,
      );
      expect(renders, 1);
    });

    test('the photo is closed while its base is being rendered: the picture does not come back', () async {
      final h = await harness();
      h.setDoc(doc);
      await h.quiet(what: 'whole picture');
      final closed = Completer<void>();
      DocRenderExecutor.debugStepDelay = () async {
        DocRenderExecutor.debugStepDelay = null;
        unnoticed(() => h.setImage(null));
        closed.complete();
      };
      h.setDoc(edited);
      await closed.future;
      // Not [ViewportHarness.quiet] yet: it reads the notifier, which then notices.
      expect(await until(() => DocRenderExecutor.debugLiveRuns == 0), isTrue);
      await h.quiet(what: 'closed');
      expect(h.state.base, isNull);
    });
  });

  group('coarser tiles during a slider drag', () {
    setUp(() => ViewportRenderNotifier.dragCoarserTiles = true);

    /// Whether the tiles of one level in [st] cover the viewport completely.
    bool covered(ViewportHarness h, ViewportRenderState st, EditDocument d) =>
        [0, 1].any((lod) => h.visible(d, lod).every(st.tiles.containsKey));

    test('coarser only once parameters change; the whole batch changes the level, and the viewport stays covered; during the drag it equals the cold render of the coarser level, and after the release the original level is back', () async {
      final h = await harness();
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0);
      await h.quiet(what: 'zoom in');
      expect(h.displayLod(doc, z0), 0);
      expect(h.notifier.baseLodFor(doc, dragging: false), 2);
      expect(h.state.complete, isTrue);
      expect(h.state.levels, {0});
      final fine = h.visible(doc, 0), coarse = h.visible(doc, 1);
      // In a very small viewport (low DPR) both levels can have the same number of visible tiles.
      expect(coarse.length, lessThanOrEqualTo(fine.length), reason: 'the coarser level has no more tiles');

      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);

      // The slider is held without a change of parameters: nothing changes.
      h.setDragging(true);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(h.state.levels, {0}, reason: 'no parameters changed yet: not coarser');
      expect(h.state.complete, isTrue);

      // Drag: several changes in a row.
      EditDocument? last;
      for (var i = 1; i <= 5; i++) {
        last = exposed(doc, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue, reason: 'the last value of the drag is on screen');
      expect(h.state.levels, {1}, reason: 'the drag draws a coarser level');
      expect(h.state.tiles.keys.toSet(), coarse.toSet());
      for (final st in seen) {
        expect(covered(h, st, doc), isTrue, reason: 'the base layer must not show through during a change of level: ${st.tiles.keys}');
        // Both levels are on screen together only for a moment. The old one is not released before
        // the new one is complete.
        if (st.levels.length == 1 && st.levels.single == 1) {
          expect(coarse.every(st.tiles.containsKey), isTrue, reason: 'changes only when the batch of the coarser level is complete');
        }
      }
      // Tiles of the drag equal the cold render of the coarser level with the request used while
      // dragging.
      final coldCoarse = await h.coldTiles(last!, 1, coarse, transient: true);
      for (final id in coarse) {
        expect(
          ViewportHarness.samePixels(await pixelsOf(h.state.tiles[id]!), coldCoarse[id]!),
          isTrue,
          reason: 'tile $id of the drag differs from the cold render',
        );
      }

      // Release: it does not count as sharp yet, and the original level comes back when its batch
      // is complete.
      seen.clear();
      final released = exposed(doc, 0.55);
      h.setDoc(released);
      h.setDragging(false);
      expect(h.state.complete, isFalse, reason: 'the tiles on screen are still coarser, so it does not count as sharp');
      await h.quiet(what: 'after release');
      expect(h.state.levels, {0});
      expect(h.state.complete, isTrue);
      for (final st in seen) {
        expect(covered(h, st, doc), isTrue, reason: 'the base layer must not show through while the level changes back: ${st.tiles.keys}');
        if (st.complete) expect(st.levels, {0}, reason: 'complete means the original level');
      }
      await h.expectShowsCurrent('after release');
    });

    test('not coarser when the next level is the base layer, or when the option is off', () async {
      final h = await harness();
      h.setDoc(doc);
      // Zoom in to LOD 1: the next coarser level is the base layer (LOD 2).
      h.view(zoomFor(h, doc, 1));
      await h.quiet(what: 'zoomed in 2×');
      expect(h.state.levels, {1});
      h.setDragging(true);
      final d1 = exposed(doc, 0.2);
      h.setDoc(d1);
      expect(await until(() => identical(h.state.shownDoc, d1)), isTrue);
      expect(h.state.levels, {1}, reason: 'no coarser level to use');
      h.setDragging(false);
      await h.quiet(what: 'release');
      await h.expectShowsCurrent('no coarser level to use');

      ViewportRenderNotifier.dragCoarserTiles = false;
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: 'zoomed in to LOD 0');
      h.setDragging(true);
      final d2 = exposed(doc, 0.4);
      h.setDoc(d2);
      expect(await until(() => identical(h.state.shownDoc, d2)), isTrue);
      expect(h.state.levels, {0}, reason: 'the option is off: the original level during the drag');
      h.setDragging(false);
      await h.quiet(what: 'release');
      await h.expectShowsCurrent('option off');
    });

    test('intermediate results of the coarser level are prepared when idle: no step of the drag computes warp or masks again, and what is prepared is not prepared twice', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      // A document whose masks do not depend on the exposure. A local adjustment with a luminance
      // range component reads the image after the adjustments, so its mask has to be computed in
      // every step anyway.
      final doc = sampleDocs(_w, _h)['locals']!;
      final plain = doc.copyWith(
        locals: [
          for (final l in doc.locals)
            if (!l.components.any((c) => c is LuminanceRangeComponent)) l,
        ],
      );
      expect(plain.locals.length, greaterThanOrEqualTo(2));
      h.setDoc(plain);
      h.view(zoomFor(h, plain, 0));
      await h.quiet(what: 'zoomed in, idle');
      final coarse = h.visible(plain, 1);
      expect(h.notifier.debugCoarsePrewarm.tiles, coarse.length, reason: 'all visible tiles of the coarser level were prepared');
      // The warp results of the coarser level and the coverage of the components in output space
      // are in the cache, under the keys of the request used while dragging. The cache holds the
      // coverage of each textured component (`covO:`), not the mask itself.
      final keys = DocRenderExecutor(h.shaders).debugKeys(
        DocRenderRequest(
          document: plain,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(h.image, plain.source),
          outputLod: 1,
          transient: true,
        ),
        tiles: coarse,
      );
      final masks = keys.keys.where((k) => k.startsWith('covO:')).toList();
      expect(masks, isNotEmpty, reason: 'the sample document has local adjustments with a brush');
      for (final e in keys.entries) {
        if (e.key.startsWith('warped:')) expect(cache.contains(CacheKind.warped, e.value), isTrue, reason: e.key);
        if (e.key.startsWith('covO:')) expect(cache.contains(CacheKind.mask, e.value), isTrue, reason: e.key);
      }

      // Drag: every step has only the passes after the adjustments, and no warp result or mask is
      // stored again.
      final warped = cache.putsOf(CacheKind.warped), mask = cache.putsOf(CacheKind.mask);
      h.setDragging(true);
      EditDocument? last;
      for (var i = 1; i <= 4; i++) {
        last = exposed(plain, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue);
      expect(h.state.levels, {1});
      expect(cache.putsOf(CacheKind.warped), warped, reason: 'warp is not computed again during the drag');
      expect(cache.putsOf(CacheKind.mask), mask, reason: 'masks are not computed again during the drag');
      h.setDoc(plain);
      h.setDragging(false);
      await h.quiet(what: 'released, idle');
      expect(h.notifier.debugCoarsePrewarm.tiles, 0, reason: 'what is prepared is not prepared again');
      await h.expectShowsCurrent('after release');
    });

    test('with a history restore: the coarser level prepared when idle includes the picture of the snapshot, and its sub-graph computes nothing during the drag or when the finer level is complete after the release', () async {
      final h = await harness();
      final d = historyRestoreDocs(_w, _h)['restore']!;
      h.setDoc(d);
      h.view(zoomFor(h, d, 0));
      await h.quiet(what: 'zoomed in, idle');
      expect(h.state.levels, {0});
      expect(h.notifier.debugCoarsePrewarm.tiles, greaterThan(0), reason: 'the coarser level was prepared when idle');
      final ex = h.notifier.debugExecutor!;
      final rects = ex.debugSnapshotRects;
      expect(rects, greaterThan(0));
      h.setDragging(true);
      EditDocument? last;
      for (var i = 1; i <= 5; i++) {
        last = exposed(d, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue);
      expect(h.state.levels, {1});
      expect(ex.debugSnapshotRects, rects, reason: 'the picture of the snapshot comes from the cache during the drag');
      // Release: the finer level is complete before the app is idle (the preloaded ring does not
      // store the picture of the snapshot and computes it again later).
      h.setDoc(exposed(d, 0.55));
      h.setDragging(false);
      expect(await until(() => h.state.complete && h.state.levels.length == 1 && h.state.levels.contains(0)), isTrue);
      expect(ex.debugSnapshotRects, rects, reason: 'the snapshot of the finer level comes from the cache too');
      await h.quiet(what: 'after release');
      await h.expectShowsCurrent('after release');
    });

    test('preparing the coarser level is a guest: with a full cache it neither evicts the coverage of components that are not being drawn nor promotes preloaded entries', () async {
      // On the level of the executor: a document with two brush adjustments renders LOD 0 normally,
      // which leaves the coverage of both components in the cache. Then limit the budget to exactly
      // that size and prepare the intermediate results of LOD 1 with the request used while
      // dragging.
      final h = await harness();
      final base = sampleDocs(_w, _h)['locals']!;
      final brushes = [for (final l in base.locals) if (l.components.any((c) => c is BrushComponent)) l];
      expect(brushes, isNotEmpty);
      final d = base.copyWith(
        locals: [
          ...base.locals,
          localOf('l_second', [
            BrushComponent(
              id: const NodeId('c_second'),
              strokes: [strokeOf('s_second', const [Vec2(60, 200), Vec2(260, 240)], radius: 30)],
            ),
          ], {'exposure': -0.4}),
        ],
      );
      DocRenderRequest req(int lod, {bool transient = false}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(h.image, d.source),
        outputLod: lod,
        transient: transient,
      );
      final layer0 = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      final layer1 = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 1);
      Future<TileCache> filled(int? budget) async {
        final cache = budget == null
            ? TileCache(availableMemory: () => null)
            : TileCache(budgetBytes: budget, availableMemory: () => null);
        addTearDown(cache.clear);
        // An entry at preload priority, like the finer source level that is warmed up when idle.
        final rec = ui.PictureRecorder();
        ui.Canvas(rec).drawPaint(ui.Paint()..color = const ui.Color(0xFF336699));
        final pic = rec.endRecording();
        final small = pic.toImageSync(64, 64);
        pic.dispose();
        cache.put(CacheKind.sourceLevel, 424242, small, priority: CachePriority.prefetch);
        final images = <ui.Image>[];
        await DocRenderExecutor(h.shaders, cache: cache).renderTiles(req(0), layer0.tiles, (_, img) => images.add(img));
        for (final img in images) {
          img.dispose();
        }
        return cache;
      }

      // Measure the full size and repeat with a budget of that size, so that the cache is full.
      final probe = await filled(null);
      final cache = await filled(probe.bytes + 1024);
      final coverage = cache.countOf(CacheKind.coverage);
      expect(coverage, greaterThanOrEqualTo(2), reason: 'both brush components have coverage');
      expect(cache.priorityOf(CacheKind.sourceLevel, 424242), CachePriority.prefetch);
      final evictedBefore = cache.evictions;

      final warm = await DocRenderExecutor(h.shaders, cache: cache).prewarmIntermediates(req(1, transient: true), layer1.tiles);
      expect(warm.rendered, greaterThan(0));
      expect(cache.evictions, greaterThan(evictedBefore), reason: 'the cache is full, so preparing needs other entries to make room');
      expect(cache.countOf(CacheKind.coverage), coverage, reason: 'preparing must not evict the brush coverage');
      final p = cache.priorityOf(CacheKind.sourceLevel, 424242);
      expect(p == null || p == CachePriority.prefetch, isTrue, reason: 'preloaded entries were not promoted to normal ones ($p)');
    });

    test('tiles already in the cache count as just used while the coarser level is prepared: with a full cache, storing other tiles does not evict them first', () async {
      // On the level of the executor: prepare the first half of the LOD 1 tiles, then render LOD 0
      // normally, which is newer. Limit the budget to exactly that size and prepare all of LOD 1.
      final h = await harness();
      final base = sampleDocs(_w, _h)['locals']!;
      final d = base.copyWith(
        locals: [
          for (final l in base.locals)
            if (!l.components.any((c) => c is LuminanceRangeComponent)) l,
        ],
      );
      DocRenderRequest req(int lod, {bool transient = false}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(h.image, d.source),
        outputLod: lod,
        transient: transient,
      );
      final layer0 = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      final tiles = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 1).tiles;
      expect(tiles.length, greaterThanOrEqualTo(4));
      final half = tiles.sublist(0, tiles.length ~/ 2);
      Future<TileCache> filled(int? budget) async {
        final cache = budget == null
            ? TileCache(availableMemory: () => null)
            : TileCache(budgetBytes: budget, availableMemory: () => null);
        addTearDown(cache.clear);
        final ex = DocRenderExecutor(h.shaders, cache: cache);
        final first = await ex.prewarmIntermediates(req(1, transient: true), half);
        expect(first.rendered, half.length);
        final images = <ui.Image>[];
        await ex.renderTiles(req(0), layer0.tiles, (_, img) => images.add(img));
        for (final img in images) {
          img.dispose();
        }
        return cache;
      }

      final probe = await filled(null);
      final cache = await filled(probe.bytes + 1024);
      final evictedBefore = cache.evictions;
      final warm = await DocRenderExecutor(h.shaders, cache: cache).prewarmIntermediates(req(1, transient: true), tiles);
      expect(warm.rendered, tiles.length - half.length, reason: 'the first half is prepared');
      expect(cache.evictions, greaterThan(evictedBefore), reason: 'the cache is full, so preparing needs other entries to make room');
      final gone = [for (final k in warm.keys) if (!cache.contains(k.$1, k.$2)) k];
      expect(gone, isEmpty, reason: '${gone.length} / ${warm.keys.length} prepared entries of the coarser level were evicted');
    });

    test('a slider drag does not prepare the coverage of the selected local adjustment for the coarser level', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      final d = sampleDocs(_w, _h)['locals']!;
      final selected = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
      h.setDoc(d);
      h.container.read(selectedLocalIdProvider.notifier).set(selected.id);
      h.view(zoomFor(h, d, 0));
      await h.quiet(what: 'zoomed in, selected, idle');
      expect(cache.countOf(CacheKind.coverage), greaterThan(0));
      // Drag: the intermediate results of the coarser level are prepared, so nothing must rasterize
      // coverage in this time.
      final puts = cache.putsOf(CacheKind.coverage);
      h.setDragging(true);
      EditDocument? last;
      for (var i = 1; i <= 4; i++) {
        last = exposed(d, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue);
      expect(h.state.levels, {1});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(cache.putsOf(CacheKind.coverage), puts, reason: 'coverage of the coarser level was stored as "being drawn" during the drag');
      h.setDoc(d);
      h.setDragging(false);
      await h.quiet(what: 'release');
      await h.expectShowsCurrent('after release');
    });

    test('dragging the tolerance of the auto mask: values that come too fast are skipped without readbacks or reference colors; after the release it equals the cold render', () async {
      final h = await harness();
      final d = sampleDocs(_w, _h)['locals']!;
      h.setDoc(withAutoMask(d));
      h.view(zoomFor(h, d, 0));
      await h.quiet(what: 'zoom in');
      final ex = h.notifier.debugExecutor!;
      final reads = ex.debugRefLevelReads, points = ex.debugRefPoints;
      expect(reads, greaterThan(0));
      final shown = <EditDocument>{};
      final sub = h.container.listen(viewportRenderProvider, (_, s) {
        if (s.shownDoc case final doc?) shown.add(doc);
      });
      addTearDown(sub.close);
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 10));
      h.setDragging(true);
      const n = 12;
      late EditDocument last;
      for (var i = 1; i <= n; i++) {
        h.setDoc(last = withAutoMask(d, tolerance: 0.2 + 0.02 * i));
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
      h.setDragging(false);
      DocRenderExecutor.debugStepDelay = null;
      await h.quiet(what: 'release');
      expect(identical(h.state.shownDoc, last), isTrue);
      expect(shown.length, lessThan(n ~/ 2));
      await h.expectShowsCurrent('after release');
      expect((ex.debugRefLevelReads, ex.debugRefPoints), (reads, points));
    });

    test('released while a batch of the coarser level is being drawn: draws the original level directly without waiting for it, and outdated tiles do not reach the screen', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: 'zoom in');
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      // Slow down rendering, so that the release comes in the middle of the coarser batch.
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      h.setDragging(true);
      final d1 = exposed(doc, 0.3);
      h.setDoc(d1);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final released = exposed(doc, 0.35);
      h.setDoc(released);
      h.setDragging(false);
      DocRenderExecutor.debugStepDelay = null;
      await h.quiet(what: 'after release');
      expect(h.state.levels, {0});
      await h.expectShowsCurrent('released in the middle of a batch');
    });

    // ---- Released after the last checkpoint of a coarser batch ----
    //
    // A coarser batch ends at the release through isCancelled (`coarse && !_coarse`), which is only
    // asked at checkpoints. When the release comes after the last one, the batch returns normally.
    // Its tiles must not reach the screen or be reported as sharp, or the picture would flash back
    // to the coarser level and stay there if the finer batch failed.
    //
    // Two ways to get there:
    // - The whole batch hits the cache (dragged back to a value drawn before), so it has no
    //   checkpoints.
    // - Between the end of the last tile and the handover, where a device waits for the GPU
    //   (`GpuPacer.whenDone`). A hook puts the release there.

    /// States [seen] after the release must not bring new tiles of the coarser level (LOD 1) to the
    /// screen, where [before] are the images on screen at the release. While coarser tiles are on
    /// screen it does not count as sharp.
    void expectNoCoarseAfterRelease(List<ViewportRenderState> seen, Set<ui.Image> before) {
      for (final st in seen) {
        for (final e in st.tiles.entries) {
          if (e.key.lod == 1 && !before.contains(e.value)) {
            fail('another tile of the coarser level reached the screen after the release: ${e.key} (tiles on screen: ${st.tiles.keys})');
          }
        }
        if (st.complete) expect(st.levels, {0}, reason: 'does not count as sharp while coarser tiles are on screen');
      }
    }

    test('released during a coarser batch that hits the cache completely: no flash back to the coarser level, and not reported as sharp', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: 'zoom in');
      h.setDragging(true);
      final d1 = exposed(doc, 0.2), d2 = exposed(doc, 0.4);
      h.setDoc(d1);
      expect(await until(() => identical(h.state.shownDoc, d1)), isTrue);
      expect(h.state.levels, {1});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      h.setDoc(d2);
      expect(await until(() => identical(h.state.shownDoc, d2)), isTrue);
      // Past the 33 ms throttle of the drag, so that the next change reaches the scheduling at
      // once.
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final before = Set<ui.Image>.identity()..addAll(h.state.tiles.values);
      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      // Drag back to d1, whose coarser tiles are all in the cache so that the batch has no
      // checkpoint, and release at the same moment.
      h.setDoc(d1);
      h.setDragging(false);
      await h.quiet(what: 'after release');
      expectNoCoarseAfterRelease(seen, before);
      expect(h.state.levels, {0});
      await h.expectShowsCurrent('after release');
    });

    test('released after the last checkpoint (tiles drawn but not handed over): neither shown nor reported as sharp; when the finer batch fails, the old tiles are evicted', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: 'zoom in');
      addTearDown(() {
        DocRenderExecutor.debugAfterLastTile = null;
        DocRenderExecutor.debugStepDelay = null;
      });

      final before = Set<ui.Image>.identity()..addAll(h.state.tiles.values);
      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      // Release when the coarser batch has drawn its last tile but not handed it over, then make
      // the finer batch fail.
      var armed = true, released = false;
      DocRenderExecutor.debugAfterLastTile = () async {
        if (!armed) return;
        armed = false;
        h.setDragging(false);
        released = true;
        DocRenderExecutor.debugStepDelay = () => throw StateError('test: injected failure');
      };
      h.setDragging(true);
      final d1 = exposed(doc, 0.3);
      h.setDoc(d1);
      expect(await until(() => released), isTrue, reason: 'the coarser batch reached its end');
      // The finer batch failed: outdated tiles must not stay on screen.
      expect(await until(() => h.state.tiles.isEmpty), isTrue, reason: 'tiles on screen: ${h.state.tiles.keys}, complete = ${h.state.complete}');
      expect(h.state.complete, isFalse);
      expectNoCoarseAfterRelease(seen, before);

      // Recovery: the next change is drawn as usual.
      DocRenderExecutor.debugStepDelay = null;
      h.setDoc(exposed(doc, 0.5));
      await h.quiet(what: 'recovered');
      expect(h.state.levels, {0});
      await h.expectShowsCurrent('recovered');
    });
  });

  group('preloading switches itself off by the time per tile', () {
    final probeDefault = ViewportRenderNotifier.ringProbeInterval;
    tearDown(() => ViewportRenderNotifier.ringProbeInterval = probeDefault);

    /// Record of one side: [rendered] tiles in [ms], the first one done at [firstMs] and the last
    /// finished one at [lastMs]. Without the latter it is the end, with no tile left half drawn.
    TileBatchStats stats({required int rendered, required int ms, int? firstMs, int? lastMs}) => TileBatchStats()
      ..rendered = rendered
      ..renderTime = Duration(milliseconds: ms)
      ..firstTileTime = firstMs == null ? null : Duration(milliseconds: firstMs)
      ..lastTileTime = firstMs == null ? null : Duration(milliseconds: lastMs ?? ms);

    test('estimate for an interrupted side: the preparation time is spread over the whole side and not charged to the first tile', () {
      // Interrupted during the preparation (coverage): the time used is spread over the whole side.
      expect(stats(rendered: 0, ms: 300).estimatedMsPerTile(6), closeTo(50, 0.01));
      // Only the first tile is done (270 of preparation + 60): preparation and tile cannot be told
      // apart, so the lower bound still applies.
      expect(stats(rendered: 1, ms: 330, firstMs: 330).estimatedMsPerTile(6), closeTo(55, 0.01));
      // Three are done: each later one takes 60, and the preparation of 240 is spread over 6 → 100.
      // Time used ÷ tiles done would give 140, above the limit of 120.
      expect(stats(rendered: 3, ms: 420, firstMs: 300).estimatedMsPerTile(6), closeTo(100, 0.01));
      // A really expensive document (700 of preparation, 70 per tile): two tiles are enough to
      // estimate more than the limit.
      expect(stats(rendered: 2, ms: 840, firstMs: 770).estimatedMsPerTile(6), greaterThan(120));
      // A finished side: both ways give the same.
      final done = stats(rendered: 6, ms: 600, firstMs: 300);
      expect(done.estimatedMsPerTile(6), closeTo(done.msPerTile!, 0.01));

      // The time does not fall on the end of a tile: 7 tiles, 230 of preparation, 70 each,
      // interrupted after 65 ms of the third. Those 65 ms are not part of the time per later tile.
      // The real mean is 102.9; counting them would give 158.6, above the limit of 120, and switch
      // the ring off.
      expect(stats(rendered: 2, ms: 435, firstMs: 300, lastMs: 370).estimatedMsPerTile(7), closeTo(720 / 7, 0.01));
      // The tile in progress is already much slower than the others: count the time it has used.
      expect(
        stats(rendered: 2, ms: 670, firstMs: 300, lastMs: 370).estimatedMsPerTile(7),
        closeTo((370 + 300 + 4 * 70) / 7, 0.01),
      );
      // A side that ends normally with only some tiles drawn (the others are cached) has no tile in
      // progress.
      expect(
        stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370).estimatedMsPerTile(7, interrupted: false),
        closeTo((370 + 5 * 70) / 7, 0.01),
      );
    });

    test('record of the ring: none of four situations switches off a cheap ring, and an expensive one is switched off', () {
      const limit = 120.0;
      ({double? value, bool counted}) after(double? old, TileBatchStats s, {required bool interrupted, int total = 7}) =>
          ViewportRenderNotifier.ringEstimateAfter(old, s, total, interrupted: interrupted, limit: limit);

      // A cheap document has 7 tiles per side, 230 ms of preparation and 70 ms per tile (mean
      // 102.9, below the limit of 120).
      //
      // Interrupted in the middle of a tile: the estimate is below the limit, so it does not count.
      final a = after(null, stats(rendered: 2, ms: 435, firstMs: 300, lastMs: 370), interrupted: true);
      expect(a, (value: null, counted: false));
      // Only one tile of this side is not cached: preparation + one tile = 300 ms must not be
      // charged to that tile alone.
      final b1 = stats(rendered: 1, ms: 300, firstMs: 300);
      expect(after(null, b1, interrupted: false), (value: null, counted: false));
      expect(after(60, b1, interrupted: false).value, 60, reason: 'the existing estimate stays');
      // Two are left: preparation and tile can be told apart, and the measurement is the mean of
      // the whole side.
      final b2 = after(null, stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370), interrupted: false);
      expect(b2.counted, isTrue);
      expect(b2.value, closeTo(720 / 7, 0.01));
      // The cache accepts nothing more, and it stops after two tiles: the same.
      expect(after(null, stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370), interrupted: false).value, lessThan(limit));
      // Interrupted during the preparation: a cheap one does not count.
      expect(after(null, stats(rendered: 0, ms: 200), interrupted: true), (value: null, counted: false));
      // A side entirely in the cache: nothing is measured, and neither the estimate nor "has been
      // measured" changes.
      expect(after(300, TileBatchStats(), interrupted: false), (value: 300.0, counted: false));
      expect(after(null, TileBatchStats(), interrupted: false), (value: null, counted: false));

      // An expensive document (300 ms of preparation, 125 ms per tile) is found to exceed the limit
      // when finished, when interrupted, and when the preparation alone takes long.
      final full = after(null, stats(rendered: 7, ms: 1175, firstMs: 425), interrupted: false);
      expect(full.counted, isTrue);
      expect(full.value, greaterThan(limit));
      final cut = after(null, stats(rendered: 2, ms: 600, firstMs: 425, lastMs: 550), interrupted: true);
      expect(cut.counted, isTrue);
      expect(cut.value, greaterThan(limit));
      final prep = after(null, stats(rendered: 0, ms: 2000), interrupted: true);
      expect(prep.counted, isTrue, reason: '2 s of preparation spread over 7 tiles already exceed the limit, so an interruption during the preparation is recorded too');
      expect(prep.value, closeTo(2000 / 7, 0.01));
      // An expensive side that was interrupted is not diluted by an earlier cheap estimate. A
      // reliable cheap side and the old value count half each.
      expect(after(60, stats(rendered: 2, ms: 600, firstMs: 425, lastMs: 550), interrupted: true).value, greaterThan(limit));
      expect(
        after(300, stats(rendered: 7, ms: 720, firstMs: 300), interrupted: false).value,
        closeTo((300 + 720 / 7) / 2, 0.01),
      );
    });

    test('the side to measure again is entirely in the cache: it does not count as measured, and the next side is used', () async {
      final limit = ViewportRenderNotifier.prefetchMaxTileMs;
      addTearDown(() => ViewportRenderNotifier.prefetchMaxTileMs = limit);
      final h = await harness();
      final n = h.notifier;
      int rings() => n.debugTileCosts.where((c) => c.from == 'ring').length;
      // With a limit of 0, the first side exceeds it and the others are not drawn.
      ViewportRenderNotifier.prefetchMaxTileMs = 0;
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.4, 0.5));
      await h.quiet(what: 'zoom in');
      expect(rings(), 1);
      expect(n.debugRingSkipped, isTrue);
      // It is time to measure again, with the viewport nearly unchanged: the first side is the one
      // just drawn, entirely in the cache. If it used up the attempt, nothing would be measured,
      // the time of the last measurement would not change, and the ring would stay off.
      ViewportRenderNotifier.ringProbeInterval = Duration.zero;
      h.view(z0, const Offset(0.4004, 0.5));
      await h.quiet(what: 'measure again');
      expect(rings(), 2, reason: 'nothing can be measured on a side that is entirely in the cache, so the next one is used');
      expect(n.debugRingSkipped, isTrue, reason: 'after one side is measured, still too expensive, the others are not drawn');
    });

    test('a batch canceled during its preparation (region of the canonical layer) still records the time used', () async {
      // The preparation of a batch covers the plan, the region of the canonical layer, retouch
      // patches and shared coverage. If a batch canceled in this part recorded nothing, preloading
      // could never learn how expensive a document is whose every side is interrupted there.
      final h = await harness();
      final d = sampleDocs(_w, _h)['retouch']!; // has some retouch strokes, so the preparation has checkpoints
      final cache = TileCache(availableMemory: () => null);
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(h.shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      var asked = 0;
      final stats = TileBatchStats();
      await expectLater(
        ex.prefetchTiles(
          DocRenderRequest(
            document: d,
            purpose: DocPurpose.viewport,
            source: CanonicalSource(h.image, d.source),
            outputLod: 0,
            prefetch: true,
            // Cancel at the second checkpoint, during the preparation.
            isCancelled: () => ++asked >= 2,
          ),
          layer.tiles,
          stats: stats,
        ),
        throwsA(isA<DocRenderCancelled>()),
      );
      expect(stats.rendered, 0, reason: 'not a single tile has been drawn');
      expect(stats.renderTime, greaterThan(Duration.zero), reason: 'the time used by the preparation must be recorded');
    });

    test('preloading measures the time per tile after each side; batches that add visible tiles are only recorded, and those that replace tiles or belong to a drag are not', () async {
      final h = await harness();
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.4, 0.5));
      await h.quiet(what: 'zoomed in, preloaded');
      final n = h.notifier;
      expect(n.prefetchTileMs, isNotNull);
      expect(n.prefetchTileMs, greaterThan(0));
      expect(n.debugTileCosts.map((c) => c.from).toSet(), {'fill', 'ring'});
      expect(n.debugRingSkipped, isFalse);
      expect(n.debugPrefetched, greaterThan(0));

      ViewportRenderNotifier.debugPrefetch = false;
      addTearDown(() => ViewportRenderNotifier.debugPrefetch = true);
      // Pan to an area that was not preloaded (a batch that adds tiles): recorded, but not part of
      // the estimate.
      final before = n.prefetchTileMs;
      var count = n.debugTileCosts.length;
      h.view(z0, const Offset(0.75, 0.75));
      await h.quiet(what: 'pan');
      expect(n.debugTileCosts.length, greaterThan(count));
      expect(n.debugTileCosts.last.from, 'fill');
      expect(n.prefetchTileMs, before, reason: 'batches that add tiles are not part of the preloading estimate');
      // A change of the exposure (replaces the tiles on screen) and batches of a drag are not
      // recorded.
      count = n.debugTileCosts.length;
      h.setDoc(exposed(doc, 0.3));
      await h.quiet(what: 'exposure changed');
      h.setDragging(true);
      h.setDoc(exposed(doc, 0.5));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      h.setDragging(false);
      await h.quiet(what: 'drag');
      expect(n.debugTileCosts.length, count, reason: 'batches that replace outdated tiles or belong to a drag do not draw an additional tile');
      expect(n.prefetchTileMs, before);
    });

    test('above the limit: stops after one side and draws no more; measures one side again after a while; draws the whole ring once the limit is lifted', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      final n = h.notifier;
      int rings() => n.debugTileCosts.where((c) => c.from == 'ring').length;
      // With a limit of 0, the first side exceeds it.
      ViewportRenderNotifier.prefetchMaxTileMs = 0;
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.4, 0.5));
      await h.quiet(what: 'zoom in');
      final lod = h.displayLod(doc, z0);
      expect(lod, 0);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
      final strips = prefetchStrips(layer, h.visible(doc, lod), Offset.zero);
      expect(strips.length, greaterThan(1));
      expect(n.prefetchTileMs, greaterThan(0));
      expect(rings(), 1, reason: 'only one side was drawn');
      expect(n.debugPrefetched, strips.first.length);
      expect(n.debugRingSkipped, isTrue, reason: 'too expensive: the other sides are not drawn');

      // Pan and wait until idle: known to be too expensive, so no side is drawn.
      h.view(z0, const Offset(0.6, 0.5));
      await h.quiet(what: 'pan');
      expect(rings(), 1);
      expect(n.debugPrefetched, 0);
      expect(n.debugRingSkipped, isTrue);

      // Time to measure again: draws one more side, which is still too expensive, and leaves out
      // the others.
      ViewportRenderNotifier.ringProbeInterval = Duration.zero;
      h.view(z0, const Offset(0.5, 0.6));
      await h.quiet(what: 'measure again');
      expect(rings(), 2);
      expect(n.debugRingSkipped, isTrue);
      ViewportRenderNotifier.ringProbeInterval = probeDefault;

      // Lift the limit and pan: draws the whole ring.
      ViewportRenderNotifier.prefetchMaxTileMs = double.infinity;
      h.view(z0, const Offset(0.4, 0.4));
      await h.quiet(what: 'limit lifted');
      expect(n.debugRingSkipped, isFalse);
      expect(rings(), greaterThan(3), reason: 'drew more than one side after two times with only one');
      expect(cache.prioritiesOf(CacheKind.finalTile), contains(CachePriority.prefetch));
      await h.expectShowsCurrent('panned');
    });
  });

  group('level too large for one texture', () {
    for (final wide in [false, true]) {
      test(wide ? 'wide-range photo' : 'normal photo', () async {
        // Source regions are aligned to 512: two cells fit in a texture, the whole level does not.
        const w = 1100, h = 160;
        TileLayer.debugTileEdge = 256;
        TileLayer.debugSingleTileMaxEdge = 512;
        final photo = await photoLikeSource(w, h);
        final shown = wide
            ? await wideShown(await loadShaderRegistry(), widened(await bytesOf(photo), w, h), w, h, level: 1)
            : photo;
        GpuLimits.debugMaxTextureSize = wide ? 2120 : 1060;
        addTearDown(() => GpuLimits.debugMaxTextureSize = null);
        final dpr = WidgetsBinding.instance.platformDispatcher.views.first.devicePixelRatio;
        final v = await ViewportHarness.create(
          image: shown,
          display: Size(1000 / dpr, 1000 / dpr * h / w),
          matchScreen: true,
        );
        addTearDown(() {
          v.dispose();
          SourcePixels.of(shown)?.release();
          shown.dispose();
          if (wide) photo.dispose();
        });
        final d = EditDocument(
          source: wide ? wideSourceOf(w, h) : sourceOf(w, h),
          geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 1)),
        );
        v.setDoc(d);
        await v.quiet(what: 'open');
        expect(v.state.tiles.length, greaterThan(1));
        await v.expectShowsCurrent('open');
        v.setDoc(exposed(d, 0.5));
        await v.quiet(what: 'exposure changed');
        await v.expectShowsCurrent('exposure changed');
      }, skip: !wide && kWideGain != null);
    }
  });
}
