// The picture while painting, through the scheduling of the preview area: liveArm / liveStart /
// liveUpdate / liveCommit / liveCancel of `ViewportRenderNotifier`. For the session itself (patches
// per frame, promotion) see render/v2/live_session_test.dart.
//
// - With tiles: the prepared session is used at the pointer down. While painting every frame (live
//   tiles over the existing ones) equals the cold render of the document with the prefix of the
//   stroke, and shownDoc is still the document before the stroke. After the release the picture
//   equals the cold render of the committed document, and not a single node runs: the promoted
//   images and their keys go to the screen, so the batch after the commit and the next session hit
//   the cache.
// - With only the base layer: the same. The live image replaces the base layer and stays after the
//   release until the base layer of the committed document arrives.
// - Pointer down without a prepared session: it opens then, with the same result.
// - Cancel (unconfirmed stroke given up, pointer canceled): the picture returns to before the
//   stroke, and nothing was added to the cache.
// - Undo after the commit, with the promotion still running or done: the picture is the document
//   before the stroke, without leftovers.
// - The document or the viewport changes while painting: the session goes on with the new document
//   or, once it settles, with the new targets.
// - A second stroke starts while the first is being promoted: its picture includes the first one.
// - Commit refused (document unchanged after liveCommit): after liveCancelCommitted the picture is
//   the original document.
// - Mask hint: the live one equals the cold render of the mask and stays after the release until
//   the overlay says that it was replaced.
// - Neutral effect: the effect session gives no image, the mask session does.
// - Disposal or a photo change while painting or during the promotion leaves no image handles,
//   unfinished renders or scheduler tasks behind.
// - Full-size pixels attached to the source while painting: the session opens again with pixels,
//   and every frame equals the cold render with pixels.
// - Between the release and the promoted images the picture keeps the last frame of the stroke,
//   both effect and mask hint. Neither the commit nor the next stroke, even one given up, takes it
//   away.
// - Released before the first frame (a quick tap): without a prepared session the trace is kept
//   instead of preparing during the promotion.
// - After an error in a frame the rest of the stroke falls back to the trace, and it renders as
//   usual after the release.
// - When the preparation ends without new points (pen held still), a frame is added with the real
//   result.
// - The base layer kept after the release does not cover the base layers of a slider drag. It is
//   dropped as soon as one with the stroke arrives.
// - A session that opens while painting: the update that switches to the real result shows no fewer
//   points than the last trace.
// - The mask hint updates every other frame. When a release leaves one update due, the hint kept
//   equals the cold render of the committed mask.
// - A stroke held still longer than `liveIdleYield` gives up the live level of the scheduler, so
//   that waiting renders can finish. A new point registers it again.
// - `debugLiveReady` means that a pointer down now shows the real result in the first frame. A
//   session opened again after its checkpoints were evicted does not count as ready.
//
// Also runs on devices, in the live group of the device suite.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart' show OrientGeometry;
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/input/stroke_input_sampler.dart';
import 'package:lightkiln/input/stroke_smoother.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/utils/monotonic.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/live_strokes.dart';
import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';

const int _w = 480, _h = 320;
const _display = Size(40, 80 / 3);
const _local = NodeId('l_brush'), _comp = NodeId('c_brush');

/// Kind of mask hint on screen, not counting the layer of a running stroke: `'none'`, `'whole'`
/// (whole image) or `'tiles'` (sharper mask tiles on top of the whole image).
String _maskKind(ViewportRenderState st) => st.maskTiles.isNotEmpty ? 'tiles' : (st.maskBase != null ? 'whole' : 'none');

Future<bool> _until(bool Function() ok, {int timeoutMs = 30000}) async {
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
  final idleYieldDefault = ViewportRenderNotifier.liveIdleYield;
  setUpAll(() async {
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    doc = sampleDocs(_w, _h)['locals']!;
    ViewportRenderNotifier.debugWarmup = false;
  });
  tearDownAll(() {
    ViewportRenderNotifier.debugWarmup = true;
    image.dispose();
  });
  setUp(() {
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
    // Preloading and coarser tiles while dragging do not matter here. Without them the count of
    // nodes run after the release is exact.
    ViewportRenderNotifier.debugPrefetch = false;
    ViewportRenderNotifier.dragCoarserTiles = false;
    // This checks the real result of every frame, so an unprepared session waits (the cases for the
    // trace turn this off).
    LiveSession.debugWaitForCoverage = true;
    // A stroke held still for long gives up the live level (the case for that turns it on). Here
    // every point is compared with a cold render, which sets the real time between points, and some
    // cases check that the level is held during the whole stroke.
    ViewportRenderNotifier.liveIdleYield = const Duration(hours: 1);
    addTearDown(() {
      ViewportRenderNotifier.liveIdleYield = idleYieldDefault;
      LiveSession.debugWaitForCoverage = false;
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      ViewportRenderNotifier.debugPrefetch = true;
      ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
    });
  });

  /// [doc]; with [gated] its brush components have a color gate (auto mask).
  EditDocument docWith({required bool gated}) => gated ? withAutoMask(doc) : doc;

  Future<ViewportHarness> harness({bool attach = true}) async {
    final h = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70, attach: attach);
    addTearDown(h.dispose);
    return h;
  }

  /// The zoom that shows level [lod] with the pixel ratio of this device.
  double zoomFor(ViewportHarness h, EditDocument d, int lod) {
    for (final z in const [1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0, 12.0, 16.0]) {
      if (h.displayLod(d, z) == lod) return z;
    }
    fail('no zoom shows LOD $lod');
  }

  /// The visible area at [zoom] with the picture centered (in C; the sample document has no
  /// geometry), widened on all sides so that strokes reach outside the viewport.
  ui.Rect around(double zoom, [Offset center = const Offset(0.5, 0.5)]) => ui.Rect.fromCenter(
    center: Offset(_w * center.dx, _h * center.dy),
    width: _w / zoom * 1.3,
    height: _h / zoom * 1.3,
  ).intersect(const ui.Rect.fromLTWH(12, 12, _w - 24, _h - 24));

  Stroke walk(int seed, double zoom, {Offset center = const Offset(0.5, 0.5), StrokeMode mode = StrokeMode.paint, String id = 's_live'}) {
    final r = around(zoom, center);
    return walkStroke(
      seed,
      Vec2(r.center.dx, r.center.dy),
      within: r,
      id: id,
      radius: (r.shortestSide / 9).clamp(3.0, 14.0),
      step: (r.shortestSide / 22).clamp(1.5, 6.0),
      mode: mode,
    );
  }

  /// Passes the first n points of [s] for each n in [frames], frame by frame. When [on] is not
  /// null, every frame is compared with the cold render of [on] with the prefix.
  Future<void> paint(
    ViewportHarness h,
    Stroke s,
    List<int> frames,
    BrushStrokePlacement p, {
    EditDocument? on,
    String where = '',
    bool trace = false,
  }) async {
    for (final n in frames) {
      final part = strokePrefix(s, n);
      if (trace) {
        // Passes display coordinates too, like the overlay does (no geometry in the sample
        // document: display = C × display width / output width).
        final k = _display.width / _w;
        h.notifier.liveUpdate(
          part,
          display: [for (var i = 0; i < part.points.length; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
          displayWidth: 2 * part.radius * k,
        );
      } else {
        h.notifier.liveUpdate(part);
      }
      await h.liveFrame();
      if (on != null) await h.expectLiveShows(p.apply(on, part), '$where, first $n points');
    }
  }

  const frames = [1, 2, 5, 12, 23, 37, 48, 60];

  for (final gated in [false, true]) {
    test('with tiles: prepared in advance; every frame equals the cold render; after the release it equals the committed document without running a node${gated ? ' (brush component with a color gate)' : ''}', () async {
      final doc = docWith(gated: gated);
      // Detach the base layer, since one covered by tiles is redrawn when idle. That is a render of
      // another level, and only those of the tiles are counted here.
      final h = await harness(attach: false);
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      expect(h.state.complete, isTrue);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveArmed, isTrue, reason: 'the session must be prepared when idle');
      final armed = h.notifier.debugLiveSession;

      // Pointer down with another placement of equal content, since the overlay creates a new one
      // every time: the prepared session and its placement are used.
      final p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      expect(identical(p, intent.placement), isTrue, reason: 'when the prepared session matches, returns the placement it was prepared with');
      expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: 'the pointer down must not open the session again');
      expect(h.scheduler.debugActiveTasks, greaterThan(0), reason: 'registered in the scheduler while painting');
      final s = walk(11, zoom);
      await paint(h, s, frames, p, on: doc, where: 'while painting');
      expect(h.state.liveTiles, isNotEmpty);
      expect(identical(h.state.shownDoc, doc), isTrue, reason: 'the picture while painting does not count as content of the document');
      expect(armed!.debugFullTargets, 0, reason: 'all targets have images, so nothing is redrawn as a whole');
      expect(armed.debugPatches, greaterThan(0));

      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.complete, isTrue);
      expect(identical(h.state.shownDoc, committed), isTrue);
      await h.expectLiveShows(committed, 'after the commit');
      expect(ex.debugNodeRuns, runs, reason: 'the committed tiles and the next session must hit the cache completely');
      expect(h.notifier.debugLiveArmed, isTrue, reason: 'prepared again for the new document after the commit');
      expect(identical(h.notifier.debugLiveSession, armed), isFalse);
    });
  }

  test('a stroke at 8:1: every frame equals the cold render; after the release it equals the committed document without running a node', () async {
    final h = await harness(attach: false);
    h.setDoc(doc);
    final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
    final zoom = 8 * _w / (_display.width * dpr);
    expect(h.displayLod(doc, zoom), 0);
    h.view(zoom);
    await h.quiet(what: 'open');
    expect(h.state.complete, isTrue);
    h.notifier.liveArm(LiveBrushIntent(placeInto(_local, _comp)));
    await h.quiet(what: 'prepare the session');
    expect(h.notifier.debugLiveArmed, isTrue);
    final p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
    final s = walk(83, zoom);
    await paint(h, s, frames, p, on: doc, where: '8:1');
    expect(h.state.liveTiles, isNotEmpty);

    final ex = h.notifier.debugExecutor!;
    final runs = Map.of(ex.debugNodeRuns);
    final fin = strokeCommitted(s);
    final committed = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: 'commit');
    expect(h.state.liveTiles, isEmpty);
    expect(identical(h.state.shownDoc, committed), isTrue);
    await h.expectLiveShows(committed, '8:1 after the commit');
    expect(ex.debugNodeRuns, runs, reason: 'everything must hit the cache after the promotion');
    // The stroke is visible in the picture, otherwise the comparisons above compare nothing.
    final seen = h.visible(doc, 0);
    final before = await h.coldTiles(doc, 0, seen), after = await h.coldTiles(committed, 0, seen);
    expect(seen.any((id) => !listEquals(before[id], after[id])), isTrue);
  });

  test('only the base layer: the live image replaces it; after the release no node runs, and the base layer of the committed document takes over', () async {
    final h = await harness();
    h.setDoc(doc);
    h.view(1);
    await h.quiet(what: 'open');
    expect(h.state.tiles, isEmpty);
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: 'prepare the session');
    expect(h.notifier.debugLiveArmed, isTrue);

    final p = h.notifier.liveStart(intent);
    final s = walk(12, 1.6);
    await paint(h, s, frames, p, on: doc, where: 'while painting');
    expect(h.state.liveBase, isNotNull);
    expect(h.state.liveTiles, isEmpty);
    expect(identical(h.state.baseDoc, doc), isTrue);

    final ex = h.notifier.debugExecutor!;
    final runs = Map.of(ex.debugNodeRuns);
    final fin = strokeCommitted(s);
    final committed = p.apply(doc, fin);
    // Detach the base layer so that the promoted image stays on screen and can be compared.
    // Otherwise the base layer hits the cache and replaces it within a frame or two.
    h.notifier.detachBase();
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    expect(await _until(() => h.notifier.debugLastPromotionMs != null), isTrue, reason: 'promoted');
    await pumpFrame();
    expect(identical(h.state.baseDoc, doc), isTrue, reason: 'the base layer is still the one before the stroke');
    expect(h.state.liveBase, isNotNull, reason: 'the promoted image stays on screen');
    expect(
      ViewportHarness.samePixels(
        await pixelsOf(h.state.liveBase!),
        await h.coldWhole(committed, h.notifier.baseLodFor(committed, dragging: false)),
      ),
      isTrue,
      reason: 'the image kept after the promotion differs from the cold render after the commit',
    );
    h.notifier.attachBase();
    await h.quiet(what: 'commit');
    expect(h.state.liveBase, isNull, reason: 'the kept image is released once the base layer shows the committed document');
    await h.expectShowsCurrent('after the commit, base layer only');
    expect(ex.debugNodeRuns, runs, reason: 'the committed base layer and the next session must hit the cache completely');
  });

  for (final fit in [false, true]) {
    test('a smoothed stroke (points from the sampler, ${fit ? 'fit' : '1:1'}): every frame equals the cold render; the points added at the release come right before the commit and are promoted as usual,'
        ' after which no node runs and the picture equals the committed document', () async {
      final h = await harness(attach: fit);
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveArmed, isTrue);

      // Path of the pointer: a random walk in display coordinates. The sample document has no
      // geometry, so C = display × output width / display width.
      final path = walk(74, fit ? 1.6 : zoom);
      const k = _w / 40;
      final sampler = StrokeInputSampler(
        toCanonical: (d) => Vec2(d.dx * k, d.dy * k),
        smoother: StrokeSmoother.of(0.5, zoom),
      );
      Stroke now(StrokePoints points) => path.copyWith(points: points);
      void hand() => h.notifier.liveUpdate(
        now(sampler.points),
        display: sampler.displayOffsets,
        displayWidth: 2 * path.radius / k,
      );
      final p = h.notifier.liveStart(intent);
      late Offset at;
      for (var i = 0; i < path.points.length; i++) {
        at = Offset(path.points[i].x / k, path.points[i].y / k);
        final t = Duration(milliseconds: 1000 + 8 * i);
        const pen = PointerDeviceKind.stylus;
        final pressure = path.points.pressure[i] / 255;
        sampler.add(
          i == 0
              ? PointerDownEvent(kind: pen, position: at, timeStamp: t, pressure: pressure, pressureMin: 0, pressureMax: 1)
              : PointerMoveEvent(kind: pen, position: at, timeStamp: t, pressure: pressure, pressureMin: 0, pressureMax: 1),
        );
        hand();
        if (!frames.contains(i + 1)) continue;
        await h.liveFrame();
        await h.expectLiveShows(p.apply(doc, now(sampler.points)), 'smoothed, first ${i + 1} points');
      }
      expect((sampler.displayOffsets.last - at).distance, greaterThan(1 / zoom));

      expect(sampler.finish(const Duration(milliseconds: 1500)), isTrue);
      expect(sampler.length, path.points.length + 1);
      hand();
      final fin = now(sampler.toStrokePoints());
      final committed = p.apply(doc, fin);
      final promoted = h.notifier.debugLastPromotionMs;
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      // The session draws the added points during the promotion, and later renders hit the cache
      // completely.
      expect(await _until(() => h.notifier.debugLastPromotionMs != promoted), isTrue, reason: 'promoted as usual');
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      await h.quiet(what: 'commit');
      expect(ex.debugNodeRuns, runs, reason: 'everything must hit the cache after the promotion');
      if (fit) {
        await h.expectShowsCurrent('smoothed, after the commit');
      } else {
        expect(identical(h.state.shownDoc, committed), isTrue);
        await h.expectLiveShows(committed, 'smoothed, after the commit');
      }
    });
  }

  test('pointer down without a prepared session (erase): it opens then, every frame equals the cold render, and after the release it equals the committed document', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: 'open');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    final p = h.notifier.liveStart(intent);
    expect(identical(p, intent.placement), isTrue);
    final s = walk(13, zoom, mode: StrokeMode.erase);
    await paint(h, s, frames, p, on: doc, where: 'while painting');
    final fin = strokeCommitted(s);
    final committed = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: 'commit');
    await h.expectShowsCurrent('without a prepared session, after the commit');
  });

  test('cancel: the picture returns to before the stroke, nothing was added to the cache, and painting works afterwards', () async {
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final cache = h.container.read(renderCacheProvider);
      final entries = cache.length;
      final p = h.notifier.liveStart(intent);
      final s = walk(14, fit ? 1.6 : zoom);
      await paint(h, s, const [1, 9, 30], p);
      expect(fit ? h.state.liveBase : h.state.liveTiles.isNotEmpty ? h.state.liveTiles : null, isNotNull);
      h.notifier.liveCancel();
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull);
      await h.quiet(what: 'cancel');
      expect(cache.length, entries, reason: 'a canceled stroke puts nothing in the cache (fit=$fit)');
      await h.expectShowsCurrent('after the cancel (fit=$fit)');
      // Paint another stroke as usual.
      expect(h.notifier.debugLiveArmed, isTrue, reason: 'prepared again after the cancel');
      final p2 = h.notifier.liveStart(intent);
      await paint(h, s, const [3, 20], p2, on: doc, where: 'painting after the cancel');
      h.notifier.liveCancel();
      await h.quiet(what: 'canceled again');
      await h.dispose();
    }
  });

  test('undo after the commit (the preview area sees both changes; promotion running or done): the picture is the document before the stroke', () async {
    addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
    for (final (fit, gated) in [(false, true), (false, false), (true, true), (true, false)]) {
      final where = 'fit=$fit, promotion ${gated ? 'still running' : 'as usual'}';
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      final p = h.notifier.liveStart(intent);
      final s = walk(15, fit ? 1.6 : zoom);
      await paint(h, s, const [1, 14, 40, 60], p);
      final fin = strokeCommitted(s);
      final gate = Completer<void>();
      if (gated) ViewportRenderNotifier.debugBeforePromote = () => gate.future;
      var changes = 0;
      final sub = h.container.listen(debouncedDocumentProvider, (_, _) => changes++);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(doc, fin));
      // Let the event loop run between the two setDoc calls. Riverpod would merge two in a row into
      // one with equal values, and the preview area would see no change.
      await pumpFrame();
      // Undo: back to the document before the stroke (the same object).
      h.setDoc(doc);
      await pumpFrame();
      sub.close();
      expect(changes, 2, reason: 'the preview area must see the committed document and then the undo ($where)');
      if (gated) {
        gate.complete();
        ViewportRenderNotifier.debugBeforePromote = null;
      }
      await h.quiet(what: 'undo');
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull, reason: 'the promoted image must not stay after the undo ($where)');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('after the undo ($where)');
      // Redo: hits what the promotion put in the cache.
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final redo = p.apply(doc, fin);
      h.setDoc(redo);
      await _until(() => fit ? identical(h.state.baseDoc, redo) : identical(h.state.shownDoc, redo));
      if (!fit) expect(ex.debugNodeRuns, runs, reason: 'the redo hits the tiles that the promotion put in the cache');
      await h.quiet(what: 'redo');
      await h.expectShowsCurrent('after the redo (fit=$fit)');
      await h.dispose();
    }
  });

  test('the document changes while painting: goes on with the new one, and after the release equals the committed document', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: 'open');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    final p = h.notifier.liveStart(intent);
    final s = walk(16, zoom);
    await paint(h, s, const [1, 10, 25], p, on: doc, where: 'before the document change');
    final first = h.notifier.debugLiveSession;
    final doc2 = doc.copyWith(develop: doc.develop.copyWith(exposure: doc.develop.exposure + 0.35));
    h.setDoc(doc2);
    // The new session catches up with the whole stroke so far, without another point.
    await h.liveFrame();
    expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: 'the document changed: another session is opened');
    await h.expectLiveShows(p.apply(doc2, strokePrefix(s, 25)), 'right after the document change');
    await paint(h, s, const [33, 47, 60], p, on: doc2, where: 'painting on after the document change');
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    h.setDoc(p.apply(doc2, fin));
    await h.quiet(what: 'commit');
    await h.expectShowsCurrent('document change, after the commit');
  });

  test('an earlier stroke of the same item is undone while painting: goes on, and after the release equals the committed document; when the item itself is undone, the picture after the release equals the document after the undo', () async {
    final h = await harness();
    final placed = placeInto(_local, _comp);
    final zoom = zoomFor(h, doc, 0);
    final older = placed.apply(doc, strokeCommitted(walk(17, zoom, id: 's_older')));
    h.setDoc(older);
    h.view(zoom);
    await h.quiet(what: 'open');
    final s = walk(18, zoom);
    var p = h.notifier.liveStart(LiveBrushIntent(placed));
    await paint(h, s, const [1, 10, 25], p, on: older, where: 'before the undo');
    h.setDoc(doc);
    await h.liveFrame();
    await paint(h, s, const [33, 60], p, on: doc, where: 'painting on after the undo');
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    final committed = p.apply(doc, fin);
    h.setDoc(committed);
    await h.quiet(what: 'commit');
    await h.expectShowsCurrent('undo while painting, after the commit');

    // The whole item is gone, so a commit changes nothing and the preview area is told that nothing
    // was committed.
    final gone = committed.copyWith(locals: [for (final l in committed.locals) if (l.id != _local) l]);
    p = h.notifier.liveStart(LiveBrushIntent(placed));
    await paint(h, s, const [1, 10], p, where: 'before the item is removed');
    h.setDoc(gone);
    for (final n in const [20, 40, 60]) {
      h.notifier.liveUpdate(strokePrefix(s, n));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    h.notifier.liveCommit(fin);
    h.notifier.liveCancelCommitted();
    await h.quiet(what: 'item removed');
    await h.expectShowsCurrent('after the item is removed');
  });

  test('the viewport changes while painting (panned, or zoomed out to only the base layer): goes on with the new targets once it settles', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: 'open');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    final p = h.notifier.liveStart(intent);
    // The stroke spans both viewports.
    const wide = ui.Rect.fromLTRB(_w * 0.3, _h * 0.3, _w * 0.8, _h * 0.7);
    final s = walkStroke(17, const Vec2(_w * 0.5, _h * 0.5), within: wide, radius: 7, step: 5, points: 70);
    await paint(h, s, const [1, 12, 30], p, on: doc, where: 'before the viewport change');
    final first = h.notifier.debugLiveSession;
    // Pan (mouse wheel while painting, window size changed, and so on).
    h.view(zoom, const Offset(0.62, 0.55));
    expect(await _until(() => !identical(h.notifier.debugLiveSession, first) && h.notifier.debugLiveSession != null), isTrue);
    await h.quiet(what: 'pan', stroking: true);
    await h.liveFrame();
    await h.expectLiveShows(p.apply(doc, strokePrefix(s, 30)), 'after the pan');
    await paint(h, s, const [41, 52], p, on: doc, where: 'after the pan');
    // Zoom out to only the base layer.
    h.view(1);
    final second = h.notifier.debugLiveSession;
    expect(await _until(() => !identical(h.notifier.debugLiveSession, second) && h.notifier.debugLiveSession != null), isTrue);
    await h.liveFrame();
    expect(await _until(() => h.state.liveBase != null), isTrue);
    await paint(h, s, const [61, 70], p);
    final part = p.apply(doc, strokePrefix(s, 70));
    final baseLod = h.notifier.baseLodFor(doc, dragging: false);
    expect(
      ViewportHarness.samePixels(await pixelsOf(h.state.liveBase!), await h.coldWhole(part, baseLod)),
      isTrue,
      reason: 'the live base layer differs from the cold render after zooming out',
    );
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    h.setDoc(p.apply(doc, fin));
    await h.quiet(what: 'commit');
    await h.expectShowsCurrent('viewport change, after the commit');
  });

  for (final gated in [false, true]) {
    test('two strokes in a row, the second while the first is being promoted: the picture of the second includes the first${gated ? ' (brush component with a color gate)' : ''}', () async {
      final doc = docWith(gated: gated);
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = LiveBrushIntent(placeInto(_local, _comp));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        final p1 = h.notifier.liveStart(intent);
        final s1 = walk(18, fit ? 1.6 : zoom, id: 's_one');
        await paint(h, s1, const [1, 20, 60], p1);
        final f1 = strokeCommitted(s1);
        final d1 = p1.apply(doc, f1);
        h.notifier.liveCommit(f1);
        h.setDoc(d1);
        // Start the second stroke at once, without waiting.
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s2 = walk(19, fit ? 1.6 : zoom, id: 's_two');
        await paint(h, s2, const [1, 8, 30, 60], p2, on: d1, where: 'second stroke (fit=$fit)');
        final f2 = strokeCommitted(s2);
        final d2 = p2.apply(d1, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        await h.quiet(what: 'commit');
        await h.expectShowsCurrent('after two strokes (fit=$fit)');
        await h.dispose();
      }
    });
  }

  // After the release and the promoted images, the coverage is still being stored
  // (`LivePromotion.coverageStored`). The live level is already free, and the session of the next
  // stroke does not wait for it.
  group('the coverage of the previous stroke is still being stored', () {
    late Completer<void> gate;
    setUp(() {
      gate = Completer<void>();
      LiveSession.debugBeforeStore = () => gate.future;
      ViewportRenderNotifier.debugRecordSelEvents = true;
      addTearDown(() {
        LiveSession.debugBeforeStore = null;
        ViewportRenderNotifier.debugRecordSelEvents = false;
        if (!gate.isCompleted) gate.complete();
      });
    });

    /// Paints a stroke, releases it and waits until the promoted images are on screen, with the
    /// storing held at [gate]. Returns the committed document.
    Future<(ViewportHarness, EditDocument, double)> afterFirst(bool fit) async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p1 = h.notifier.liveStart(intent);
      final s1 = walk(81, fit ? 1.6 : zoom, id: 's_store_1');
      await paint(h, s1, const [1, 20, 60], p1);
      final f1 = strokeCommitted(s1);
      final d1 = p1.apply(doc, f1);
      h.notifier.debugSelEvents.clear();
      h.notifier.liveCommit(f1);
      h.setDoc(d1);
      expect(
        await _until(() => h.notifier.debugSelEvents.any((e) => e.$1 == 'promoted')),
        isTrue,
        reason: 'the first stroke was not promoted (${h.notifier.debugBusy})',
      );
      expect(h.notifier.debugSelEvents.any((e) => e.$1 == 'liveEnd'), isFalse, reason: 'the storing must still be held');
      return (h, d1, fit ? 1.6 : zoom);
    }

    for (final fit in [false, true]) {
      test('the session of the next stroke opens and gets ready without waiting for it (fit=$fit)', () async {
        final (h, d1, _) = await afterFirst(fit);
        expect(
          await _until(() => h.notifier.debugLiveArmed, timeoutMs: 8000),
          isTrue,
          reason: 'while the coverage is being stored, the session of the next stroke must be open (${h.notifier.debugBusy})',
        );
        expect(
          await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000),
          isTrue,
          reason: 'while the coverage is being stored, the next stroke must be ready (${h.notifier.debugNotReadyWhy})',
        );
        expect(h.notifier.debugSelEvents.any((e) => e.$1 == 'liveEnd'), isFalse, reason: 'the storing must still be held');
        gate.complete();
        await h.quiet(what: 'stored');
        expect(h.notifier.debugLiveReady, isTrue, reason: 'the next stroke is ready after the storing');
        await h.expectShowsCurrent('after the storing (fit=$fit)');
        expect(identical(h.state.shownDoc ?? h.state.baseDoc, d1), isTrue);
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('a stroke now: does not wait for the storing, every frame equals the cold render, and after the release it equals the committed document (fit=$fit)', () async {
        // Frames that are not ready do not wait in the session, so one without the real result
        // would differ from the cold render.
        LiveSession.debugWaitForCoverage = false;
        final (h, d1, z) = await afterFirst(fit);
        expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: 'the next stroke is not ready');
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s2 = walk(82, z, id: 's_store_2');
        await paint(h, s2, const [1, 8, 30, 60], p2, on: d1, where: 'second stroke during the storing (fit=$fit)');
        expect(h.notifier.debugSelEvents.any((e) => e.$1 == 'liveEnd'), isFalse, reason: 'the storing must still be held');
        final f2 = strokeCommitted(s2);
        final d2 = p2.apply(d1, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        gate.complete();
        await h.quiet(what: 'commit during the storing');
        await h.expectShowsCurrent('after two strokes, stored (fit=$fit)');
        // With the stored coverage of both strokes, every frame of another stroke still equals the
        // cold render.
        expect(h.notifier.debugLiveReady, isTrue, reason: 'not ready after both strokes were stored');
        final p3 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s3 = walk(85, z, id: 's_store_2b');
        await paint(h, s3, const [1, 20, 60], p3, on: d2, where: 'third stroke (fit=$fit)');
        final f3 = strokeCommitted(s3);
        h.notifier.liveCommit(f3);
        h.setDoc(p3.apply(d2, f3));
        await h.quiet(what: 'commit of the third stroke');
        await h.expectShowsCurrent('after three strokes (fit=$fit)');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('undo and redo now: the picture equals the document of that step (fit=$fit)', () async {
        final (h, d1, _) = await afterFirst(fit);
        h.setDoc(doc);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        gate.complete();
        await h.quiet(what: 'undo during the storing');
        await h.expectShowsCurrent('after the undo during the storing (fit=$fit)');
        h.setDoc(d1);
        await h.quiet(what: 'redo during the storing');
        await h.expectShowsCurrent('after the redo during the storing (fit=$fit)');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('a stroke in another component now: every frame equals the cold render (fit=$fit)', () async {
        final (h, d1, z) = await afterFirst(fit);
        final other = LiveBrushIntent(placeNew(const NodeId('l_other'), const NodeId('c_other'), const {'exposure': 0.6}));
        h.notifier.liveArm(other);
        final p2 = h.notifier.liveStart(other);
        final s2 = walk(83, z, id: 's_store_other');
        await paint(h, s2, const [1, 12, 40], p2, on: d1, where: 'another component (fit=$fit)');
        gate.complete();
        final f2 = strokeCommitted(strokePrefix(s2, 40));
        final d2 = p2.apply(d1, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        await h.quiet(what: 'commit in another component');
        await h.expectShowsCurrent('after the stroke in another component (fit=$fit)');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('a third stroke is painted and released while neither of the first two is stored (no real result yet, so the trace stays): the picture then equals the document after three strokes (fit=$fit)', () async {
        LiveSession.debugWaitForCoverage = false;
        final (h, d1, z) = await afterFirst(fit);
        expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: 'the second stroke is not ready');
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s2 = walk(84, z, id: 's_store_3');
        await paint(h, s2, const [1, 15, 40], p2, on: d1, where: 'second stroke during the storing (fit=$fit)');
        final f2 = strokeCommitted(strokePrefix(s2, 40));
        final d2 = p2.apply(d1, f2);
        h.notifier.debugSelEvents.clear();
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        expect(
          await _until(() => h.notifier.debugSelEvents.any((e) => e.$1 == 'promoted')),
          isTrue,
          reason: 'the second stroke was not promoted (${h.notifier.debugBusy})',
        );
        expect(await _until(() => h.notifier.debugLiveArmed, timeoutMs: 8000), isTrue, reason: 'the session of the third stroke did not open');
        expect(h.notifier.debugLiveReady, isFalse, reason: 'the coverage at hand lacks two strokes, so the first frame of a stroke now cannot have the real result');
        final p3 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s3 = walk(86, z, id: 's_store_3b');
        await paint(h, s3, const [1, 15, 40], p3, trace: true);
        expect(h.state.liveTraces, isNotEmpty, reason: 'the coverage of the first two strokes is not stored, so this stroke must show the trace first');
        final f3 = strokeCommitted(strokePrefix(s3, 40));
        final d3 = p3.apply(d2, f3);
        h.notifier.liveCommit(f3);
        h.setDoc(d3);
        gate.complete();
        await h.quiet(what: 'commit of the third stroke');
        await h.expectShowsCurrent('after three strokes (fit=$fit)');
        expect(h.state.liveTraces, isEmpty, reason: 'the document on screen has the stroke, so the trace must be gone');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  });

  test('commit refused: after liveCancelCommitted the picture is the original document', () async {
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      final p = h.notifier.liveStart(intent);
      final s = walk(20, fit ? 1.6 : zoom);
      await paint(h, s, const [1, 30, 60], p);
      h.notifier.liveCommit(strokeCommitted(s));
      // The document is unchanged.
      h.notifier.liveCancelCommitted();
      await h.quiet(what: 'refused');
      expect(h.state.liveBase, isNull);
      expect(h.state.liveTiles, isEmpty);
      await h.expectShowsCurrent('after the refused commit (fit=$fit)');
      await h.dispose();
    }
  });

  for (final gated in [false, true]) {
    test('mask hint: the live images equal the cold render of the mask; after the release the promoted ones stay on screen${gated ? ' (brush component with a color gate)' : ''}', () async {
      final doc = docWith(gated: gated);
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.notifier.showMask(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p = h.notifier.liveStart(intent);
      final s = walk(21, zoom);
      // The mask hint updates every other frame. A skipped frame keeps the image of the previous
      // prefix, and the next one catches up with the latest points. `liveFrame` waits until nothing
      // is due (`debugLiveSettled`), so every image equals the current prefix.
      final skips0 = h.notifier.debugMaskSkips;
      for (final n in const [1, 15, 30, 44, 52, 60]) {
        final part = strokePrefix(s, n);
        h.notifier.liveUpdate(part);
        await h.liveFrame();
        await h.expectLiveShows(p.apply(doc, part), 'mask hint on, first $n points');
        await h.expectMaskShows(p.apply(doc, part), _local, 'live mask hint, first $n points');
      }
      expect(h.notifier.debugMaskSkips - skips0, greaterThan(0), reason: 'the mask hint must update every other frame');
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('mask hint on, after the commit');
      await h.expectMaskShows(committed, _local, 'mask hint after the commit (the promoted images stay)');
      // Paint a second stroke, with the kept image as its base.
      final p2 = h.notifier.liveStart(intent);
      final s2 = walk(22, zoom, id: 's_two');
      h.notifier.liveUpdate(strokePrefix(s2, 40));
      await h.liveFrame();
      await h.expectMaskShows(p2.apply(committed, strokePrefix(s2, 40)), _local, 'live mask hint of the second stroke');
      h.notifier.liveCancel();
      await h.expectMaskShows(committed, _local, 'second stroke canceled: back to the images after the first');
      h.notifier.showMask(null);
      expect(h.state.maskLocal, isNull, reason: 'mask hint off');
      await h.quiet(what: 'cleanup');
    });
  }

  test('local adjustment with a neutral effect: the effect session gives no image, the mask session does', () async {
    final neutral = doc.addLocal(localOf('l_n', [const BrushComponent(id: NodeId('c_n'), strokes: [])], const {}));
    const local = NodeId('l_n'), comp = NodeId('c_n');
    final h = await harness();
    h.setDoc(neutral);
    final zoom = zoomFor(h, neutral, 0);
    h.view(zoom);
    await h.quiet(what: 'open');
    final intent = LiveBrushIntent(placeInto(local, comp), mask: const LiveMaskTarget(local));
    final p = h.notifier.liveStart(intent);
    final s = walk(23, zoom);
    for (final n in const [1, 20, 60]) {
      final part = strokePrefix(s, n);
      h.notifier.liveUpdate(part);
      await h.liveFrame();
      expect(h.state.liveTiles, isEmpty, reason: 'neutral effect: the picture does not change');
      await h.expectMaskShows(p.apply(neutral, part), local, 'mask hint shown only while painting, first $n points');
    }
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    h.setDoc(p.apply(neutral, fin));
    await h.quiet(what: 'commit');
    await h.expectShowsCurrent('neutral effect, after the commit');
    expect(h.state.maskLocal, isNull, reason: 'hidden after the release according to the switch, since it was shown only for the stroke');
    h.notifier.liveArm(null);
    expect(h.state.maskLocal, isNull);
  });

  test('disposed while painting or during the promotion: no image handles leak and no render is unfinished', () async {
    // Run once first, so that what the process shares and never frees does not count as a leak.
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(doc);
    warm.view(2);
    await warm.quiet(what: 'warm-up');
    await warm.dispose();

    final live = LiveImages(traces: const bool.fromEnvironment('LEAK_TRACES'));
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns, sessions0 = DocRenderExecutor.debugLiveSessions;
    for (final ending in ['painting', 'promoting', 'prepared but not used', 'after commit']) {
      for (final fit in [false, true]) {
        final h = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        h.notifier.showMask(_local);
        final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        if (ending != 'prepared but not used') {
          final p = h.notifier.liveStart(intent);
          final s = walk(24, fit ? 1.6 : zoom);
          await paint(h, s, const [1, 22, 50], p);
          if (ending != 'painting') {
            final fin = strokeCommitted(s);
            h.notifier.liveCommit(fin);
            h.setDoc(p.apply(doc, fin));
            if (ending == 'after commit') await h.quiet(what: 'commit');
          }
        }
        final scheduler = h.scheduler;
        final cache = h.container.read(renderCacheProvider);
        await h.dispose();
        expect(await _until(() => DocRenderExecutor.debugLiveRuns == runs0), isTrue, reason: '$ending (fit=$fit): there are unfinished renders');
        // Renders still running at the disposal put their results in the cache as usual, since the
        // cache lives as long as the preview area in the app. Clear it once more here.
        cache.clear();
        expect(DocRenderExecutor.debugLiveSessions, sessions0, reason: '$ending (fit=$fit): there are unfinished sessions');
        expect(scheduler.debugActiveTasks, 0, reason: '$ending (fit=$fit): the scheduler still has tasks');
        for (var i = 0; i < 3; i++) {
          await pumpFrame();
        }
        for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await live.settle();
        expect(live.count, 0, reason: '$ending (fit=$fit): ${live.count} image handles were not released\n${live.describe()}');
      }
    }
  });

  test('a session is ready only with the committed coverage, prepared when idle; when the cache lacks it, blocks are prepared around the tip at the pointer down, and the result still equals the cold render', () async {
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      // The cache lacks the committed coverage, as with a full cache after many strokes on a phone.
      // The checkpoints of the targets are gone too: the session computes them after it opens,
      // while the coverage waits until this local adjustment is selected.
      final cache = h.container.read(renderCacheProvider);
      cache.clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveArmed, isTrue, reason: 'the session is prepared as usual (fit=$fit)');
      expect(h.notifier.debugLiveReady, isFalse, reason: 'the committed coverage is not in the cache, so it is not ready (fit=$fit)');
      // Select this local adjustment: the idle preparation draws the whole coverage, and only then
      // is the session ready.
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: 'idle preparation');
      expect(h.notifier.debugLiveReady, isTrue, reason: 'ready after the preparation (fit=$fit)');
      var p = h.notifier.liveStart(intent);
      final s1 = walk(31, fit ? 1.6 : zoom, id: 's_one');
      await paint(h, s1, const [1, 12, 30, 60], p, on: doc, where: 'painting when ready (fit=$fit)');
      expect(h.notifier.debugLiveSession!.debugTipBlocks, 0, reason: 'the whole coverage is at hand, so nothing is prepared around the tip');
      final f1 = strokeCommitted(s1);
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      h.setDoc(d1);
      await h.quiet(what: 'commit of the first stroke');
      await h.expectShowsCurrent('after the first stroke (fit=$fit)');

      // Deselect (no preparation), put the brush away (no prepared session) and clear the cache,
      // then start a stroke: the new session finds no committed coverage in the cache and prepares
      // blocks around the tip.
      h.container.read(selectedLocalIdProvider.notifier).set(null);
      h.notifier.liveArm(null);
      final d1b = d1.copyWith(develop: d1.develop.copyWith(exposure: 0.15));
      h.setDoc(d1b);
      await h.quiet(what: 'adjustments changed');
      cache.clear();
      final blocks = h.notifier.debugTipBlocks;
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s2 = walk(32, fit ? 1.6 : zoom, id: 's_two');
      await paint(h, s2, const [1, 8, 30, 60], p, on: d1b, where: 'not in the cache (fit=$fit)');
      final f2 = strokeCommitted(s2);
      final d2 = p.apply(d1b, f2);
      h.notifier.liveCommit(f2);
      h.setDoc(d2);
      await h.quiet(what: 'commit of the second stroke');
      expect(h.notifier.debugTipBlocks, greaterThan(blocks), reason: 'not in the cache: blocks must have been prepared around the tip (fit=$fit)');
      await h.expectShowsCurrent('after the second stroke (fit=$fit)');
      // Point the brush at it again and select it: the idle preparation draws the whole coverage
      // apart from the blocks stored by the promotion, and the session is ready again.
      h.notifier.liveArm(intent);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: 'prepared once more');
      expect(h.notifier.debugLiveReady, isTrue, reason: 'ready again after the preparation (fit=$fit)');
      await h.dispose();
    }
  });

  group('leaving the prepared block after real results were shown', () {
    // Gates that hold the next block of each session. [release] lets one block through and holds
    // the one after it.
    final gates = Map<LiveSession, Completer<void>>.identity();
    late EditDocument on;

    setUp(() {
      LiveSession.debugWaitForCoverage = false;
      LiveSession.debugTipMargin = 8;
      LiveSession.debugTipAlign = 32;
      LiveSession.debugBeforePrepareNext = (s) => gates[s]?.future ?? Future.value();
    });
    tearDown(() {
      gates.clear();
      LiveSession.debugTipMargin = null;
      LiveSession.debugTipAlign = null;
      LiveSession.debugBeforePrepareNext = null;
      LiveSession.debugBeforeStore = null;
    });

    /// A stroke across the picture that always moves forward and leaves the prepared block after a
    /// few steps.
    Stroke across(double zoom, {bool fit = false, StrokeMode mode = StrokeMode.paint, String id = 's_far', bool pen = false}) {
      final r = around(fit ? 1.3 : zoom).deflate(fit ? 24 : 12);
      const n = 60;
      final pts = [
        for (var i = 0; i < n; i++)
          Vec2(r.left + r.width * i / (n - 1), r.center.dy + r.height * 0.3 * math.sin(i / 9)),
      ];
      return Stroke(
        id: NodeId(id),
        points: StrokePoints.fromVecs(pts, pressure01: [for (var i = 0; i < n; i++) pen ? 0.2 + 0.6 * i / n : 1.0]),
        radius: fit ? 9 : 4,
        hardness: 0.7,
        flow: 1,
        opacity: 1,
        mode: mode,
        pressure: pen ? const PressureMapping(size: true, minSize: 0.3) : PressureMapping.none,
      );
    }

    void feedTo(ViewportHarness h, Stroke s, int n) {
      final part = strokePrefix(s, n);
      final k = _display.width / _w;
      h.notifier.liveUpdate(
        part,
        display: [for (var i = 0; i < n; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
        displayWidth: 2 * part.radius * k,
      );
    }

    Future<void> pumpUntil(bool Function() ok, String what) async {
      final sw = Stopwatch()..start();
      while (!ok()) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (sw.elapsedMilliseconds > 15000) fail('not reached: $what');
      }
    }

    int effectPoints(ViewportHarness h) => h.notifier.debugLiveShownPoints;
    int maskPoints(ViewportHarness h) => h.notifier.debugLiveMaskShownPoints;

    /// Starts a stroke, gets real results for the first 3 points and holds all later blocks.
    /// [mask]: with a mask hint session. [shown]: "Show mask" is on. When it is off, the hint is
    /// redrawn and puts the whole coverage back in the cache, so the cache is cleared once more and
    /// the pointer down opens another session.
    Future<({ViewportHarness h, BrushStrokePlacement p, double zoom})> open({
      bool fit = false,
      bool mask = false,
      bool? shown,
      EditDocument? document,
    }) async {
      final h = await harness();
      on = document ?? doc;
      await h.container.read(activeFilePathProvider.notifier).set('a.jpg');
      h.setDoc(on);
      final zoom = fit ? 1.0 : zoomFor(h, on, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      if (shown ?? mask) h.notifier.showMask(_local);
      final intent = LiveBrushIntent(
        placeInto(_local, _comp),
        mask: mask ? const LiveMaskTarget(_local) : null,
      );
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      // The whole committed coverage is neither at hand nor in the cache: open the session again.
      h.container.read(renderCacheProvider).clear();
      h.notifier.liveArm(null);
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare again');
      if (!mask || (shown ?? mask)) return (h: h, p: h.notifier.liveStart(intent), zoom: zoom);
      h.container.read(renderCacheProvider).clear();
      final p = intent.placement;
      final reopen = BrushStrokePlacement(local: p.local, apply: p.apply, labelKeys: p.labelKeys, key: 'reopen');
      return (h: h, p: h.notifier.liveStart(LiveBrushIntent(reopen, mask: intent.mask)), zoom: zoom);
    }

    Future<void> firstReal(ViewportHarness h, Stroke s, {bool neutral = false}) async {
      feedTo(h, s, 3);
      await h.liveFrame();
      // The block is not ready at the pointer down, so the trace comes first and then the real
      // result. The host prepares within a frame, a device needs several.
      final mask = h.notifier.debugLiveMaskSession;
      await pumpUntil(
        () => h.notifier.debugLiveSettled && (neutral || effectPoints(h) == 3) && (mask == null || maskPoints(h) == 3),
        'first real result',
      );
      expect(h.state.liveTraces, isEmpty);
      for (final x in [h.notifier.debugLiveSession, h.notifier.debugLiveMaskSession]) {
        if (x != null) gates[x] = Completer<void>();
      }
    }

    void release(LiveSession s) {
      final g = gates[s]!;
      gates[s] = Completer<void>();
      g.complete();
    }

    void openGates() {
      final all = [...gates.values];
      gates.clear();
      for (final g in all) {
        g.complete();
      }
    }

    /// Goes on until a session has to wait and returns the point reached. Every frame is checked.
    Future<int> walkOut(ViewportHarness h, Stroke s, bool Function() out, void Function(int n) each) async {
      for (var n = 4; n <= s.points.length; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        await pumpUntil(() => out() || h.notifier.debugLiveSettled, 'point $n');
        each(n);
        if (out()) return n;
      }
      fail('the whole stroke never left the prepared block');
    }

    /// On screen: the result of the session in charge ([real] points) and the trace together reach
    /// exactly point [n].
    void joined(ViewportHarness h, int real, int n, {required bool waits, String where = ''}) {
      if (!waits) {
        expect(h.state.liveTraces, isEmpty, reason: '$where, first $n points: nothing waits, so there is no trace');
        return;
      }
      final t = h.state.liveTraces.single;
      expect(t.points.length, n, reason: '$where: the trace goes up to the last point');
      expect(t.from, real - 1, reason: '$where: starts at the last point of the result');
    }

    for (final fit in [false, true]) {
      test('the trace continues the real part, which equals the cold render of that prefix, and goes away when the block arrives (fit=$fit)', () async {
        final o = await open(fit: fit);
        final h = o.h, s = across(o.zoom, fit: fit);
        await firstReal(h, s);
        bool out() => h.notifier.debugLiveWaiting.effect;
        final at = await walkOut(h, s, out, (n) => joined(h, effectPoints(h), n, waits: out()));
        final real = effectPoints(h);
        expect(real, inExclusiveRange(0, at));
        for (final n in [at + 1, at + 3]) {
          feedTo(h, s, n);
          await pumpFrame();
          joined(h, real, n, waits: true, where: 'waiting');
          expect(effectPoints(h), real);
          expect(h.notifier.debugFeedbackShownPoints, n);
          await h.expectLiveShows(o.p.apply(on, strokePrefix(s, real)), 'waiting (fit=$fit)');
        }
        expect(h.notifier.debugLiveSettled, isFalse);
        expect(h.notifier.debugTailFrames, greaterThan(0));
        openGates();
        await h.liveFrame();
        joined(h, effectPoints(h), at + 3, waits: false);
        expect(effectPoints(h), at + 3);
        await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at + 3)), 'the block arrived (fit=$fit)');
        await paint(h, s, const [50, 60], o.p, on: on, where: 'afterwards (fit=$fit)', trace: true);
        h.notifier.liveCancel();
        await h.quiet(what: 'discard');
      });
    }

    test('mask hint on and only the effect waits: no trace, and the hint updates every frame', () async {
      final o = await open(mask: true);
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final eff = h.notifier.debugLiveSession!;
      gates.remove(h.notifier.debugLiveMaskSession!)!.complete();
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
      for (final n in [at + 1, at + 2, at + 3]) {
        final skips = h.notifier.debugMaskSkips;
        feedTo(h, s, n);
        await pumpUntil(() => maskPoints(h) == n && !h.notifier.debugLiveWaiting.mask, 'the hint reaches point $n');
        expect(h.notifier.debugMaskSkips, skips, reason: 'no frame is skipped');
        expect(h.state.liveTraces, isEmpty);
        expect(effectPoints(h), lessThan(at));
        expect(h.notifier.debugFeedbackShownPoints, n);
        await h.expectMaskShows(o.p.apply(on, strokePrefix(s, n)), _local, 'hint, first $n points');
      }
      release(eff);
      openGates();
      await h.liveFrame();
      await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at + 3)), 'both arrived');
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });

    test('only the hint waits: the trace starts at the points of the hint, and the effect updates every frame', () async {
      final o = await open(mask: true);
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.remove(h.notifier.debugLiveSession!)!.complete();
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.mask, (_) {});
      final red = maskPoints(h);
      for (final n in [at + 1, at + 2]) {
        feedTo(h, s, n);
        await pumpUntil(() => effectPoints(h) == n && !h.notifier.debugLiveWaiting.effect, 'the effect reaches point $n');
        joined(h, red, n, waits: true);
        await h.expectLiveShows(o.p.apply(on, strokePrefix(s, n)), 'effect, first $n points');
        await h.expectMaskShows(o.p.apply(on, strokePrefix(s, red)), _local, 'the hint stands still');
      }
      openGates();
      await h.liveFrame();
      joined(h, maskPoints(h), at + 2, waits: false);
      expect(maskPoints(h), at + 2);
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });

    for (final effectFirst in [true, false]) {
      test('both sessions wait and the ${effectFirst ? 'effect' : 'hint'} arrives first: the trace follows only the hint', () async {
        final o = await open(mask: true);
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s);
        final eff = h.notifier.debugLiveSession!, mask = h.notifier.debugLiveMaskSession!;
        ({bool effect, bool mask}) w() => h.notifier.debugLiveWaiting;
        final at = await walkOut(h, s, () => w().effect && w().mask, (_) {});
        final red = maskPoints(h);
        joined(h, red, at, waits: true);
        release(effectFirst ? eff : mask);
        if (effectFirst) {
          await pumpUntil(() => effectPoints(h) == at, 'the effect arrives first');
          joined(h, red, at, waits: true, where: 'the effect is there, the hint is not');
        } else {
          await pumpUntil(() => maskPoints(h) == at, 'the hint arrives first');
          joined(h, at, at, waits: false, where: 'the hint is there, the effect is not');
          expect(effectPoints(h), lessThan(at));
        }
        openGates();
        await h.liveFrame();
        expect((effectPoints(h), maskPoints(h)), (at, at));
        expect(h.state.liveTraces, isEmpty);
        h.notifier.liveCancel();
        await h.quiet(what: 'discard');
      });
    }

    test('the pen is faster than the preparation: every prepared block moves the real result forward, and it catches up to the last point once the pen stops', () async {
      LiveSession.debugTipAlign = 8;
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final eff = h.notifier.debugLiveSession!;
      bool out() => h.notifier.debugLiveWaiting.effect;
      var n = await walkOut(h, s, out, (_) {});
      for (var block = 0; block < 3; block++) {
        expect(out(), isTrue, reason: 'still waiting before block $block');
        final real = effectPoints(h);
        n = math.min(n + 17, 60);
        feedTo(h, s, n);
        await pumpFrame();
        release(eff);
        await pumpUntil(() => effectPoints(h) > real, 'the real result moves forward after block $block');
        joined(h, effectPoints(h), n, waits: out(), where: 'block $block');
        // From this frame on the next block is prepared at the current tip, and later points leave
        // it again.
        await pumpFrame();
      }
      feedTo(h, s, 60);
      await pumpFrame();
      openGates();
      await pumpUntil(() => h.notifier.debugLiveSettled, 'the pen rests');
      expect(effectPoints(h), 60);
      expect(h.state.liveTraces, isEmpty);
      await h.expectLiveShows(o.p.apply(on, s), 'caught up to the last point');
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });

    for (final fit in [false, true]) {
      test('released while waiting: promoted as usual, no points disappear from the screen, and after the commit as many nodes run as for a stroke that never waited (fit=$fit)', () async {
        final ran = <Map<Object, int>>[];
        var at = 0;
        for (final waits in [true, false]) {
          final o = await open(fit: fit);
          final h = o.h, s = across(o.zoom, fit: fit);
          await firstReal(h, s);
          if (waits) {
            at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
          } else {
            openGates();
            feedTo(h, s, at);
            await h.liveFrame();
          }
          final real = effectPoints(h);
          final promote = Completer<void>();
          ViewportRenderNotifier.debugBeforePromote = () => promote.future;
          addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
          var before = Map.of(h.notifier.debugExecutor!.debugNodeRuns);
          final fin = strokeCommitted(strokePrefix(s, at));
          final committed = o.p.apply(on, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          for (var i = 0; i < 3; i++) {
            await pumpFrame();
            joined(h, real, at, waits: waits, where: 'released, not replaced yet');
            await h.expectLiveShows(o.p.apply(on, strokePrefix(s, real)), 'the result is kept');
          }
          // The session computes the rest during the promotion. Count from the update that shows
          // the promoted images and removes the trace.
          var adopted = !waits;
          final sub = h.container.listen(viewportRenderProvider, (_, st) {
            if (adopted || st.liveTraces.isNotEmpty) return;
            adopted = true;
            before = Map.of(h.notifier.debugExecutor!.debugNodeRuns);
          });
          addTearDown(sub.close);
          openGates();
          promote.complete();
          await h.quiet(what: 'commit');
          expect(adopted, isTrue);
          expect(h.state.liveTraces, isEmpty);
          await h.expectShowsCurrent('after the commit (fit=$fit, waits=$waits)');
          ran.add({for (final e in h.notifier.debugExecutor!.debugNodeRuns.entries) e.key: e.value - (before[e.key] ?? 0)});
          await h.dispose();
        }
        expect(ran.first, ran.last);
        // At 1:1 the base layer is not in the cache ([open] cleared it), so both runs draw it once.
        if (fit) expect(ran.first.values, everyElement(0));
      });
    }

    /// Changes to another photo. This harness keeps the source and the document, so it attaches the
    /// base layer again and changes the adjustments slightly. Afterwards the picture equals [now].
    Future<void> switchPhoto(ViewportHarness h, EditDocument now) async {
      await h.container.read(activeFilePathProvider.notifier).set('b.jpg');
      await pumpFrame();
      expect(h.state.liveTraces, isEmpty, reason: 'photo change: the trace of the previous photo goes away at once');
      expect(h.state.liveTiles, isEmpty, reason: 'photo change: the result of the previous photo goes away at once');
      h.notifier
        ..detachBase()
        ..attachBase();
      h.setDoc(now.copyWith(develop: now.develop.copyWith(exposure: now.develop.exposure + 0.05)));
    }

    for (final how in ['discard', 'undo', 'photo change', 'pan', 'smaller scale']) {
      test('$how while waiting: no trace is left, no images leak, and the picture equals the current document', () async {
        final o = await open();
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
        var base = on;
        final was = h.notifier.debugLiveSession;
        switch (how) {
          case 'discard':
            h.notifier.liveCancel();
            expect(h.state.liveTraces, isEmpty);
          case 'undo':
            // Undo the previous stroke in the same component.
            base = on.updateLocal(
              _local,
              (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).removeStroke(c.strokes.last.id)),
            );
            h.setDoc(base);
          case 'photo change':
            await switchPhoto(h, on);
          case 'pan':
            h.view(o.zoom, const Offset(0.62, 0.55));
          case _:
            h.view(1);
        }
        openGates();
        if (how != 'discard' && how != 'photo change') {
          await pumpUntil(
            () => !identical(h.notifier.debugLiveSession, was) && h.notifier.debugLiveSettled && h.state.liveTraces.isEmpty,
            how,
          );
          await h.expectLiveShows(o.p.apply(base, strokePrefix(s, at)), how);
          h.notifier.liveCancel();
        }
        await h.quiet(what: 'cleanup');
        await h.expectShowsCurrent(how);
      });
    }

    for (final shown in [false, true]) {
      test('released while the trace continues the hint (neutral effect, "Show mask" ${shown ? 'on: the trace stays until it is replaced' : 'off: hint and trace go away together'})', () async {
        final neutral = ParamsEffect(LocalParamValues(const {}));
        final o = await open(
          mask: true,
          shown: shown,
          document: doc.updateLocal(_local, (l) => l.copyWith(effect: neutral)),
        );
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s, neutral: true);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.mask, (_) {});
        final red = maskPoints(h);
        joined(h, red, at, waits: true);
        final after = <({List<LiveTrace> traces, NodeId? mask})>[];
        final sub = h.container.listen(
          viewportRenderProvider,
          (_, st) => after.add((traces: st.liveTraces, mask: st.maskLocal)),
        );
        addTearDown(sub.close);
        final fin = strokeCommitted(strokePrefix(s, at));
        h.notifier.liveCommit(fin);
        h.setDoc(o.p.apply(on, fin));
        await pumpFrame();
        expect(after, isNotEmpty);
        if (shown) {
          joined(h, red, at, waits: true, where: 'released, not replaced yet');
        } else {
          expect([for (final a in after) (a.traces.length, a.mask)], everyElement((0, null)));
        }
        openGates();
        await h.quiet(what: 'commit');
        if (!shown) expect([for (final a in after) (a.traces.length, a.mask)], everyElement((0, null)));
        expect(h.state.liveTraces, isEmpty);
        await h.expectShowsCurrent('after commit');
      });
    }

    test('released before the effect update returns: this frame no longer updates the hint session, and both are promoted as usual', () async {
      final o = await open(mask: true);
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.remove(h.notifier.debugLiveSession!)!.complete();
      final mask = h.notifier.debugLiveMaskSession!;
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.mask, (_) {});
      final hold = Completer<void>();
      var held = 0;
      LiveSession.debugBeforeRender = () {
        held++;
        return hold.future;
      };
      addTearDown(() => LiveSession.debugBeforeRender = null);
      final n = math.min(at + 2, 60);
      feedTo(h, s, n);
      await pumpUntil(() => held == 1, 'held in the update of the effect');
      release(mask);
      for (var i = 0; i < 5; i++) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final updates = h.notifier.debugLiveWork['mask']![0];
      final fin = strokeCommitted(strokePrefix(s, n));
      h.notifier.liveCommit(fin);
      final committed = o.p.apply(on, fin);
      h.setDoc(committed);
      LiveSession.debugBeforeRender = null;
      hold.complete();
      openGates();
      await h.quiet(what: 'commit');
      expect(h.notifier.debugLiveWork['mask']![0], updates);
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('after commit');
      await h.expectMaskShows(committed, _local, 'hint after the commit');
    });

    test('every state update: the trace starts at the last point of the result, and the points drawn never go back', () async {
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final eff = h.notifier.debugLiveSession!;
      var drawn = effectPoints(h), tails = 0, dropped = 0, had = false;
      final wrong = <String>[];
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final real = effectPoints(h), t = st.liveTraces.firstOrNull;
        if (t != null) {
          tails++;
          if (t.from != real - 1) wrong.add('starts at ${t.from} with the result at $real');
        } else if (had) {
          dropped++;
        }
        had = t != null;
        final to = t?.points.length ?? real;
        if (to < drawn) wrong.add('back from $drawn points to $to');
        drawn = to;
      });
      addTearDown(sub.close);
      for (var n = 4; n <= 60; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (n % 7 == 0) release(eff);
      }
      openGates();
      await pumpUntil(() => h.notifier.debugLiveSettled, 'stroke finished');
      expect(wrong, isEmpty);
      expect(drawn, 60);
      expect(h.state.liveTraces, isEmpty);
      expect(tails, greaterThan(5));
      expect(dropped, greaterThan(0));
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });

    test('one error while preparing the next block: the update prepares it itself, and the real result appears as usual', () async {
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.clear();
      var failures = 0;
      LiveSession.debugBeforePrepareNext = (_) async {
        if (failures++ == 0) throw StateError('test: preparing the next block fails');
      };
      for (var n = 4; n <= 60; n++) {
        feedTo(h, s, n);
        await pumpFrame();
      }
      await pumpUntil(() => h.notifier.debugLiveSettled, 'stroke finished');
      expect(failures, greaterThan(1), reason: 'still prepares after the error');
      expect((effectPoints(h), h.notifier.debugTraceFrames), (60, 1), reason: 'only the frame of the pointer down shows the whole stroke as a trace');
      await h.expectLiveShows(o.p.apply(on, s), 'stroke finished');
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });

    test('preparing the next block always fails: falls back to a trace of the whole stroke, the release commits as usual, and nothing leaks', () async {
      final warm = await open();
      warm.h.notifier.liveCancel();
      await warm.h.quiet(what: 'warm-up');
      await warm.h.dispose();
      final live = LiveImages();
      addTearDown(live.stop);
      final sessions0 = DocRenderExecutor.debugLiveSessions;
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.clear();
      LiveSession.debugBeforePrepareNext = (_) => throw StateError('test: preparing the next block fails');
      LiveSession.debugWhileDrawing = (_) => throw StateError('test: preparing on the spot fails too');
      addTearDown(() => LiveSession.debugWhileDrawing = null);
      for (var n = 4; n <= 40; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      final t = h.state.liveTraces.single;
      expect((t.from, t.points.length), (0, 40));
      expect(DocRenderExecutor.debugLiveSessions, sessions0, reason: 'the failed session was released');
      LiveSession.debugWhileDrawing = null;
      final fin = strokeCommitted(strokePrefix(s, 40));
      h.notifier.liveCommit(fin);
      h.setDoc(o.p.apply(on, fin));
      await h.quiet(what: 'commit');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('after commit');
      final cache = h.container.read(renderCacheProvider);
      await h.dispose();
      cache.clear();
      await live.settle();
      expect(live.count, 0, reason: live.describe());
    });

    for (final how in ['release', 'discard', 'photo change']) {
      test('$how after the block arrived and before the update returns: the picture equals the current document, and no block is still being drawn', () async {
        final o = await open();
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
        final hold = Completer<void>();
        var held = 0;
        LiveSession.debugBeforeRender = () {
          held++;
          return hold.future;
        };
        addTearDown(() => LiveSession.debugBeforeRender = null);
        openGates();
        await pumpUntil(() => held == 1, 'held in the update');
        switch (how) {
          case 'release':
            final fin = strokeCommitted(strokePrefix(s, at));
            h.notifier.liveCommit(fin);
            h.setDoc(o.p.apply(on, fin));
          case 'discard':
            h.notifier.liveCancel();
          case _:
            await switchPhoto(h, on);
        }
        LiveSession.debugBeforeRender = null;
        hold.complete();
        await h.quiet(what: how);
        expect(LiveSession.debugDrawingBlocks(h.notifier.debugExecutor!), 0);
        expect(h.state.liveTraces, isEmpty);
        expect(h.state.liveTiles, isEmpty);
        await h.expectShowsCurrent(how);
      });
    }

    test('a stroke with the whole coverage at hand shows no trace even when results come a few frames late', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: 'ready');
      expect(h.notifier.debugLiveReady, isTrue);
      final p = h.notifier.liveStart(intent);
      final s = across(zoom);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 3));
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      for (var n = 1; n <= 60; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        expect(h.state.liveTraces, isEmpty, reason: 'point $n');
      }
      await h.liveFrame();
      expect(h.notifier.debugLiveLateFrames, greaterThan(0), reason: 'only late results make this case meaningful');
      expect((h.notifier.debugTraceFrames, h.notifier.debugTailFrames), (0, 0));
      await h.expectLiveShows(p.apply(doc, s), 'stroke finished');
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });

    test('the viewport moves a little while waiting and the session stays: the trace still only continues the result instead of showing the whole stroke', () async {
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final session = h.notifier.debugLiveSession;
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
      final real = effectPoints(h);
      h.view(o.zoom * 1.0005);
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < 600) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        joined(h, real, at, waits: true, where: 'viewport moved a little');
      }
      expect(identical(h.notifier.debugLiveSession, session), isTrue);
      openGates();
      await h.liveFrame();
      expect(h.state.liveTraces, isEmpty);
      await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at)), 'the block arrived');
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });

    test('erasing and a stroke whose size follows the pressure: the trace starts at the right point, with the erase mode and the width of each point', () async {
      for (final erase in [true, false]) {
        final o = await open();
        final h = o.h, s = across(o.zoom, mode: erase ? StrokeMode.erase : StrokeMode.paint, pen: !erase);
        await firstReal(h, s);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
        joined(h, effectPoints(h), at, waits: true);
        final t = h.state.liveTraces.single;
        expect(t.erase, erase);
        expect(t.scale?.length, erase ? null : at);
        openGates();
        await h.liveFrame();
        await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at)), 'the block arrived (erase=$erase)');
        h.notifier.liveCancel();
        await h.quiet(what: 'discard');
        await h.dispose();
      }
    });
  });

  test('a pointer down does not cancel the idle preparation: it pauses at a checkpoint and goes on after the release; the prepared coverage is kept while the brush points at it', () async {
    addTearDown(() => DocRenderExecutor.debugStepDelay = null);
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final cache = h.container.read(renderCacheProvider);
      cache.clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      // Slow down rendering, so that the preparation is still running at the pointer down.
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      final cancels = h.notifier.debugSelCancels;
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      expect(await _until(() => h.notifier.debugSelBusy > 0), isTrue);
      final p = h.notifier.liveStart(intent);
      final s1 = walk(41, fit ? 1.6 : zoom, id: 's_hold');
      await paint(h, s1, const [1, 12, 30, 60], p, on: doc, where: 'preparation paused (fit=$fit)');
      expect(h.notifier.debugSelBusy, greaterThan(0), reason: 'the preparation is paused while painting, not finished (fit=$fit)');
      expect(h.notifier.debugSelCancels, cancels, reason: 'the pointer down does not cancel the preparation (fit=$fit)');
      DocRenderExecutor.debugStepDelay = null;
      final f1 = strokeCommitted(s1);
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      h.setDoc(d1);
      await h.quiet(what: 'commit');
      expect(h.notifier.debugSelCancels, cancels, reason: 'the commit changes only the document: the preparation finishes and catches up with the new one, without being discarded (fit=$fit)');
      expect(h.notifier.debugSelBusy, 0);
      expect(h.notifier.debugLiveReady, isTrue, reason: 'the preparation is done and the session is ready again (fit=$fit)');
      expect(cache.debugHeldCoverage, isNotEmpty, reason: 'the brush points at it, so the prepared coverage is kept (fit=$fit)');
      await h.expectShowsCurrent('preparation paused, after the commit (fit=$fit)');
      // The brush is put away: nothing is kept any more.
      h.notifier.liveArm(null);
      await h.quiet(what: 'brush put away');
      expect(cache.debugHeldCoverage, isEmpty, reason: 'fit=$fit');
      // The brush points at it, then it is deselected (another tool): dropped too.
      h.notifier.liveArm(intent);
      await h.quiet(what: 'pointing again');
      expect(cache.debugHeldCoverage, isNotEmpty, reason: 'fit=$fit');
      h.container.read(selectedLocalIdProvider.notifier).set(null);
      await h.quiet(what: 'deselected');
      expect(cache.debugHeldCoverage, isEmpty, reason: 'not kept after deselecting (fit=$fit)');
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final fit in [false, true]) {
    test('a stroke released before it was ready: the coverage for the next one is prepared at once, without waiting for the committed picture (fit=$fit)', () async {
      final gate = Completer<void>();
      addTearDown(() {
        LiveSession.debugBeforePrepare = null;
        DocRenderExecutor.debugStepDelay = null;
      });
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveReady, isFalse);
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(43, fit ? 1.6 : zoom, id: 's_quick');
      await paint(h, s, const [1, 12, 30], p, trace: true);
      // A request while painting does not start, and nothing else would ask again.
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      expect(h.notifier.debugSelBusy, 0);
      // Slow down rendering, so that the picture is still the one before the stroke when the
      // preparation starts.
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      final f = strokeCommitted(strokePrefix(s, 30));
      final d1 = p.apply(doc, f);
      h.notifier.liveCommit(f);
      h.setDoc(d1);
      expect(await _until(() => h.notifier.debugSelBusy > 0), isTrue);
      expect(identical(h.state.shownDoc, d1), isFalse, reason: 'the preparation waited for the committed picture');
      gate.complete();
      DocRenderExecutor.debugStepDelay = null;
      await h.quiet(what: 'commit');
      expect(h.notifier.debugLiveReady, isTrue);
      await h.expectShowsCurrent('released before it was ready, after the commit (fit=$fit)');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('the brush points at the item while the selected coverage is being prepared (only keeping it and the mask layer differ): the preparation is not discarded and no stroke is drawn twice; a change of the selected item still discards it', () async {
    ViewportRenderNotifier.debugRecordSelEvents = true;
    addTearDown(() {
      ViewportRenderNotifier.debugRecordSelEvents = false;
      debugPassTrace = null;
    });
    int count(List<String> events, String what) => events.where((e) => e == what).length;
    for (final fit in [false, true]) {
      // Selects, then calls [then]: with [atRaster] right after the first rasterization of strokes
      // following the selection, before its result is in the cache, otherwise immediately. Returns
      // "strokes width×height" of every rasterization since the selection, sorted, and the events
      // of the preparation.
      Future<({ViewportHarness h, List<String> rasters, List<String> events})> run(
        bool atRaster,
        void Function(ViewportHarness h) then, {
        bool maskShown = true,
      }) async {
        final h = await harness();
        h.setDoc(doc);
        h.view(fit ? 1.0 : zoomFor(h, doc, 0));
        // With the mask hint at fit, the coverage of the mask layer has to be prepared too.
        if (fit && maskShown) h.notifier.showMask(_local);
        await h.quiet(what: 'open');
        h.container.read(renderCacheProvider).clear();
        final rasters = <String>[];
        var called = false;
        debugPassTrace = (what, t0, t1, width, height) {
          if (!what.startsWith('strokes=')) return;
          rasters.add('${what.split(' ').first} $width×$height');
          if (atRaster && !called) {
            called = true;
            then(h);
          }
        };
        h.container.read(selectedLocalIdProvider.notifier).set(_local);
        if (!atRaster) then(h);
        await h.quiet(what: 'preparation');
        debugPassTrace = null;
        expect(called, atRaster, reason: 'nothing was rasterized after the selection (fit=$fit)');
        return (h: h, rasters: rasters..sort(), events: [for (final e in h.notifier.debugSelEvents) e.$1]);
      }

      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: fit ? const LiveMaskTarget(_local) : null);
      // Control: the brush points at it right after the selection, before the preparation starts.
      final ref = await run(false, (h) => h.notifier.liveArm(intent));
      await ref.h.dispose();
      final got = await run(true, (h) => h.notifier.liveArm(intent));
      final h = got.h;
      expect(count(got.events, 'cancel'), 0, reason: 'the running preparation was discarded (fit=$fit): ${got.events}');
      expect(
        count(got.events, 'done'),
        count(got.events, 'start'),
        reason: 'the running preparation was dropped before it finished (fit=$fit): ${got.events}',
      );
      expect(got.rasters, ref.rasters, reason: 'coverage was drawn more than needed (fit=$fit)');
      expect(
        h.container.read(renderCacheProvider).debugHeldCoverage,
        isNotEmpty,
        reason: 'the brush points at it, so the prepared coverage is kept (fit=$fit)',
      );
      expect(h.notifier.debugLiveReady, isTrue, reason: 'the preparation is done and the session is ready (fit=$fit)');
      // What was prepared is correct: paint a stroke with it.
      final p = h.notifier.liveStart(intent);
      final s = walk(57, fit ? 1.6 : zoomFor(h, doc, 0), id: 's_after');
      await paint(h, s, const [1, 12, 30, 60], p, on: doc, where: 'painting with the prepared coverage (fit=$fit)');
      final f = strokeCommitted(s);
      final d1 = p.apply(doc, f);
      h.notifier.liveCommit(f);
      h.setDoc(d1);
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('prepared coverage, after the commit (fit=$fit)');
      if (fit) await h.expectMaskShows(d1, _local, 'prepared coverage, mask hint after the commit (fit=$fit)');
      await h.dispose();

      // The mask hint and the brush arrive together. The whole mask hint and the added preparation
      // read the same coverage, which must not be drawn twice.
      if (fit) {
        final both = await run(true, maskShown: false, (h) {
          h.notifier.showMask(_local);
          h.notifier.liveArm(intent);
        });
        final drawn = [for (final r in both.rasters) if (!r.startsWith('strokes=0 ')) r];
        expect(drawn.toSet().length, drawn.length, reason: 'the same coverage was drawn twice: ${both.rasters}');
        expect(count(both.events, 'done'), count(both.events, 'start'), reason: '${both.events}');
        // The added preparation looks at the mask layer only after the whole mask hint is drawn.
        expect(
          both.events.indexOf('mb1'),
          inInclusiveRange(0, both.events.lastIndexOf('done') - 1),
          reason: '${both.events}',
        );
        expect(both.h.notifier.debugLiveReady, isTrue);
        await both.h.expectMaskShows(doc, _local, 'mask hint and brush at the same time');
        await both.h.dispose();
      }

      // Another difference (deselected): discarded as usual, and nothing is kept.
      final gone = await run(true, (h) => h.container.read(selectedLocalIdProvider.notifier).set(null));
      expect(
        count(gone.events, 'done'),
        lessThan(count(gone.events, 'start')),
        reason: 'the preparation still counts as finished after deselecting (fit=$fit): ${gone.events}',
      );
      expect(gone.h.container.read(renderCacheProvider).debugHeldCoverage, isEmpty, reason: 'fit=$fit');
      await gone.h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('trace as fallback: shown until ready and removed in the update that shows the real result; every later frame equals the cold render, and after the release it equals the committed document', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    var gate = Completer<void>();
    for (final fit in [false, true]) {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final cache = h.container.read(renderCacheProvider);
      cache.clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveReady, isFalse, reason: 'the committed coverage is not in the cache (fit=$fit)');
      // Slow down rendering, so that the preparation takes longer than the first few frames.
      gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(51, fit ? 1.6 : zoom, id: 's_trace');
      // Every state update has either a trace or a real result; after the first feedback there is
      // always one of them. Once the real result is shown, the trace of the whole stroke does not
      // come back: when both are there the trace only continues the result, and the real result is
      // not taken away.
      var sawTrace = false, sawReal = false, bothAfterReal = 0, traceAfterReal = 0, neither = 0;
      var stroking = true;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final real = (st.liveTiles.isNotEmpty || st.liveBase != null) && h.notifier.debugLiveShownPoints > 0;
        final trace = st.liveTraces.isNotEmpty;
        if (stroking && (sawTrace || sawReal) && !trace && !real) neither++;
        if (sawReal && trace && !real) traceAfterReal++;
        if (real && trace && st.liveTraces.single.from != h.notifier.debugLiveShownPoints - 1) bothAfterReal++;
        if (trace) sawTrace = true;
        if (real) sawReal = true;
      });
      addTearDown(sub.close);
      await paint(h, s, const [1, 4, 8], p, trace: true);
      expect(h.state.liveTraces, hasLength(1), reason: 'not ready: the trace is on screen (fit=$fit)');
      expect(h.notifier.debugLiveShownPoints, 0, reason: 'no real result yet (fit=$fit)');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s, 8).points.length);
      gate.complete();
      await h.notifier.debugLiveSession!.debugPrepared;
      // Once ready, the whole stroke so far is a real result and the trace is gone. Every later
      // frame equals the cold render.
      await paint(h, s, const [12, 30, 60], p, on: doc, where: 'trace as fallback, once ready (fit=$fit)', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'fit=$fit');
      expect(sawTrace && sawReal, isTrue);
      expect(bothAfterReal, 0, reason: 'the trace does not start at the last point of the real result (fit=$fit)');
      expect(traceAfterReal, 0, reason: 'the real result was taken away after it was shown, leaving only the trace (fit=$fit)');
      expect(neither, 0, reason: '$neither state updates while painting had neither trace nor real result (fit=$fit)');
      stroking = false;
      final f = strokeCommitted(s);
      final d1 = p.apply(doc, f);
      h.notifier.liveCommit(f);
      h.setDoc(d1);
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('trace as fallback, after the commit (fit=$fit)');
      expect(h.state.liveTraces, isEmpty);
      sub.close();
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('released before any real result: committed as usual, and the trace stays until the document on screen has the stroke; it goes away at once when given up or undone', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    var gate = Completer<void>();
    for (final fit in [false, true]) {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final cache = h.container.read(renderCacheProvider);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      Future<void> unready() async {
        cache.clear();
        h.notifier.liveArm(null);
        await h.quiet(what: 'put away');
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      }

      // Not ready at the release: the trace stays until the document on screen has the stroke,
      // which then equals the cold render of the committed document.
      await unready();
      var p = h.notifier.liveStart(intent);
      final s1 = walk(52, fit ? 1.6 : zoom, id: 's_kept');
      await paint(h, s1, const [1, 6, 14], p, trace: true);
      expect(h.state.liveTraces, hasLength(1));
      final f1 = strokeCommitted(strokePrefix(s1, 14));
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      expect(h.state.liveTraces, hasLength(1), reason: 'no real result at the release, so the trace stays (fit=$fit)');
      h.setDoc(d1);
      gate.complete();
      await h.quiet(what: 'commit');
      expect(h.state.liveTraces, isEmpty, reason: 'the document on screen has the stroke, so the trace is gone (fit=$fit)');
      await h.expectShowsCurrent('released without a real result, after the commit (fit=$fit)');

      // Given up: the trace goes away at once.
      await unready();
      p = h.notifier.liveStart(intent);
      await paint(h, walk(53, fit ? 1.6 : zoom, id: 's_gone'), const [1, 6], p, trace: true);
      expect(h.state.liveTraces, hasLength(1));
      h.notifier.liveCancel();
      expect(h.state.liveTraces, isEmpty, reason: 'given up: the trace goes away at once (fit=$fit)');
      gate.complete();
      await h.quiet(what: 'discard');

      // Not ready at the release and undone at once: the trace does not stay.
      await unready();
      p = h.notifier.liveStart(intent);
      final s3 = walk(54, fit ? 1.6 : zoom, id: 's_undo');
      await paint(h, s3, const [1, 6], p, trace: true);
      final f3 = strokeCommitted(strokePrefix(s3, 6));
      h.notifier.liveCommit(f3);
      h.setDoc(p.apply(d1, f3));
      await h.liveFrame();
      h.setDoc(d1);
      gate.complete();
      await h.quiet(what: 'undo');
      expect(h.state.liveTraces, isEmpty, reason: 'nothing is left after the undo (fit=$fit)');
      await h.expectShowsCurrent('released without a real result, after the undo (fit=$fit)');
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('when pressure controls the size, the trace has a width per point (from the mapping of the stroke and the pressure of its points); other strokes have the same width everywhere', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    LiveSession.debugWaitForCoverage = false;
    final h = await harness();
    h.setDoc(doc);
    h.view(1.0);
    await h.quiet(what: 'open');
    final cache = h.container.read(renderCacheProvider);
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    var gate = Completer<void>();
    Future<void> unready() async {
      cache.clear();
      h.notifier.liveArm(null);
      await h.quiet(what: 'put away');
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
    }

    const map = PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.2, minFlow: 0.1);
    final base = walk(53, 1.6, id: 's_pen');
    final n = base.points.length;
    final pressed = base.copyWith(
      pressure: map,
      points: StrokePoints.fromVecs([...base.points.points], pressure01: [for (var i = 0; i < n; i++) i / (n - 1)]),
    );
    for (final s in [pressed, pressed.copyWith(pressure: const PressureMapping(flow: true, minFlow: 0.1)), base]) {
      await unready();
      final p = h.notifier.liveStart(intent);
      await paint(h, s, const [1, 6, 14], p, trace: true);
      final t = h.state.liveTraces.single;
      expect(t.points.length, 14);
      if (s.pressure.size) {
        expect(t.scale, isNotNull, reason: 'pressure controls the size');
        expect(t.scale!.length, 14);
        for (var i = 0; i < 14; i++) {
          expect(t.scale![i], map.sizeScale(s.points.pressureAt(i)), reason: 'width factor of point $i');
        }
        expect(t.scale!.first, 0.2);
        expect(t.scale![13], greaterThan(t.scale![1]));
      } else {
        expect(t.scale, isNull, reason: 'a stroke without size control has the same width everywhere');
      }
      h.notifier.liveCancel();
      gate.complete();
      await h.quiet(what: 'discard');
      expect(h.state.liveTraces, isEmpty);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('pointer down while the previous stroke is being promoted, without a session yet: every frame shows the trace, and after the promotion it becomes the real result; released before there is a session, the trace stays until the document has the stroke', () async {
    addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
    // liveFrame would wait for the promotion that is held here, so only pass the points and run one
    // frame.
    Future<void> traceOnly(ViewportHarness h, Stroke s, List<int> frames) async {
      final k = _display.width / _w;
      for (final n in frames) {
        final part = strokePrefix(s, n);
        h.notifier.liveUpdate(
          part,
          display: [for (var i = 0; i < part.points.length; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
          displayWidth: 2 * part.radius * k,
        );
        await pumpFrame();
      }
    }

    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');

      // First stroke: real results, with every frame checked as usual. Its promotion is held.
      var gate = Completer<void>();
      ViewportRenderNotifier.debugBeforePromote = () => gate.future;
      var p = h.notifier.liveStart(intent);
      final s1 = walk(61, fit ? 1.6 : zoom, id: 's_p1');
      await paint(h, s1, const [4, 12], p);
      final f1 = strokeCommitted(strokePrefix(s1, 12));
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      h.setDoc(d1);

      // The second stroke starts during the promotion: no session, but the trace follows the points
      // in every frame.
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s2 = walk(62, fit ? 1.6 : zoom, center: const Offset(0.4, 0.6), id: 's_p2');
      final t0 = h.notifier.debugTraceFrames;
      await traceOnly(h, s2, const [1, 5, 9]);
      expect(h.state.liveTraces, hasLength(1), reason: 'a stroke without a session has a trace too (fit=$fit)');
      expect(h.notifier.debugTraceFrames - t0, 3, reason: 'the trace is updated in every frame (fit=$fit)');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s2, 9).points.length);
      gate.complete();
      // Nothing settles while painting, since the live level is held, so liveFrame waits for the
      // promotion and for the session to compute the points passed. Then this stroke has a session,
      // its whole length so far becomes the real result, and the trace is gone.
      await paint(h, s2, const [20, 40], p, on: d1, where: 'after the promotion (fit=$fit)', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'fit=$fit');
      final f2 = strokeCommitted(s2);
      final d2 = p.apply(d1, f2);
      h.notifier.liveCommit(f2);
      h.setDoc(d2);
      await h.quiet(what: 'commit of the second stroke');
      await h.expectShowsCurrent('after the commit of the second stroke (fit=$fit)');

      // Fourth stroke: starts and is released during the promotion of the third, which is held. It
      // has no session, so the trace stays until the document has the stroke.
      gate = Completer<void>();
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s3 = walk(63, fit ? 1.6 : zoom, id: 's_p3');
      await paint(h, s3, const [6], p);
      final f3 = strokeCommitted(strokePrefix(s3, 6));
      final d3 = p.apply(d2, f3);
      h.notifier.liveCommit(f3);
      h.setDoc(d3);
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s4 = walk(64, fit ? 1.6 : zoom, center: const Offset(0.6, 0.4), id: 's_p4');
      await traceOnly(h, s4, const [1, 8]);
      final f4 = strokeCommitted(strokePrefix(s4, 8));
      final d4 = p.apply(d3, f4);
      h.notifier.liveCommit(f4);
      expect(h.state.liveTraces, hasLength(1), reason: 'no session at the release, so the trace stays (fit=$fit)');
      h.setDoc(d4);
      gate.complete();
      await h.quiet(what: 'commit of the fourth stroke');
      expect(h.state.liveTraces, isEmpty, reason: 'the document on screen has the stroke, so the trace is gone (fit=$fit)');
      await h.expectShowsCurrent('after the commit of the fourth stroke (fit=$fit)');
      ViewportRenderNotifier.debugBeforePromote = null;
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('full-size pixels attached while painting: the session opens again with pixels, every later frame equals the cold render, and it is promoted as usual', () async {
    // Like a RAW: the UI holds level 1 of the pyramid, and the full-size pixels are attached later
    // (an image taken from the decode cache). The document needs resampling: its base layer reads a
    // canonical layer finer than that image, so its content depends on whether there are pixels.
    final px = SourcePixels.copyOf(await pixelsOf(image), _w, _h);
    final level = await pyramidLevelFromPixels(await loadShaderRegistry(), px, 1);
    SourcePixels.attach(level, null);
    final h = await ViewportHarness.create(
      image: level,
      display: _display,
      idleEdge: 260,
      draggingEdge: 70,
      fullSource: false,
    );
    addTearDown(() async {
      await h.dispose();
      SourcePixels.attach(level, null);
      level.dispose();
      px.release();
    });
    final d0 = sampleDocs(_w, _h)['crop']!.copyWith(develop: doc.develop, locals: doc.locals);
    h.setDoc(d0);
    h.view(1);
    await h.quiet(what: 'open');
    expect(h.state.tiles, isEmpty);
    final baseLod = h.notifier.baseLodFor(d0, dragging: false);
    final without = await h.coldWhole(d0, baseLod);
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: 'prepare the session');
    final p = h.notifier.liveStart(intent);
    final s = walk(71, 1.6);
    await paint(h, s, const [3, 12, 25], p, on: d0, where: 'before the pixels arrive');
    final first = h.notifier.debugLiveSession;
    expect(first, isNotNull);

    // The pixels arrive and are attached to the same image, so the identity of the source and its
    // handle stay the same.
    SourcePixels.attach(level, px);
    h.setFullSource(true);
    expect(ViewportHarness.samePixels(without, await h.coldWhole(d0, baseLod)), isFalse, reason: 'the base layer pixels of this document differ with and without the full-size pixels');
    final unpromoted = LiveSession.debugUnpromoted;
    await paint(h, s, const [40, 60], p, on: d0, where: 'after the pixels arrive');
    expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: 'the pixels arrived: the old session was opened without them, so another one is opened');
    final fin = strokeCommitted(s);
    final committed = p.apply(d0, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: 'commit');
    expect(LiveSession.debugUnpromoted, unpromoted, reason: 'the new session was opened with pixels, so it is promoted as usual');
    await h.expectShowsCurrent('pixels attached, after the commit');
  });

  for (final fit in [true, false]) {
    test('between the release and the promoted images the picture keeps the last frame of the stroke, and so does the mask hint (fit=$fit)', () async {
      addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.notifier.showMask(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p1 = h.notifier.liveStart(intent);
      final s1 = walk(18, fit ? 1.6 : zoom, id: 's_one');
      await paint(h, s1, const [1, 20, 60], p1);
      final f1 = strokeCommitted(s1);
      final d1 = p1.apply(doc, f1);

      Future<void> showsStroke(String where) async {
        await h.expectLiveShows(d1, '$where (fit=$fit)');
        await h.expectMaskShows(d1, _local, '$where (fit=$fit): mask hint');
      }

      await showsStroke('before the release');
      // Hold the promotion at its start, to look at the time between the release and the promoted
      // images. In reality this lasts as long as the waits inside the promotion, which on Skia are
      // the readbacks for the copies.
      final gate = Completer<void>();
      ViewportRenderNotifier.debugBeforePromote = () => gate.future;
      h.notifier.liveCommit(f1);
      // Commit to the document, which triggers its listener.
      h.setDoc(d1);
      await pumpFrame();
      await showsStroke('committed to the document, still promoting');
      // The next stroke starts, without points yet.
      h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)));
      await pumpFrame();
      await showsStroke('the next stroke started, the previous one is still being promoted');
      // The next stroke is given up (second finger).
      h.notifier.liveCancel();
      await pumpFrame();
      await showsStroke('the next stroke was given up, the previous one is still being promoted');
      gate.complete();
      ViewportRenderNotifier.debugBeforePromote = null;
      await h.quiet(what: 'promoted');
      await h.expectShowsCurrent('promoted (fit=$fit)');
      await showsStroke('promoted');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  /// Passes the points once with display coordinates, like the overlay, without running a frame.
  void feed(ViewportHarness h, Stroke part) {
    final k = _display.width / _w;
    h.notifier.liveUpdate(
      part,
      display: [for (var i = 0; i < part.points.length; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
      displayWidth: 2 * part.radius * k,
    );
  }

  for (final fit in [false, true]) {
    test('released before the first frame with a session that is not ready: the trace stays and the stroke is committed as usual, without preparing during the promotion (fit=$fit)', () async {
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveArmed, isTrue);
      expect(h.notifier.debugLiveReady, isFalse, reason: 'neither the checkpoints nor the committed coverage are in the cache, so it is not ready');
      // Slow down the preparation, which takes hundreds of milliseconds on a phone with many
      // strokes. During a promotion the screen would show nothing in that time.
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 20));
      final promoted = h.notifier.debugLastPromotionMs;
      final p = h.notifier.liveStart(intent);
      final part = strokePrefix(walk(72, fit ? 1.6 : zoom, id: 's_tap'), 2);
      feed(h, part);
      // Released before a single frame has run.
      final fin = strokeCommitted(part);
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, hasLength(1), reason: 'the trace of the stroke is on screen from the release on');
      h.setDoc(d1);
      // Every frame has feedback until the document on screen has the stroke.
      final sw = Stopwatch()..start();
      var without = 0;
      while (!identical(h.state.shownDoc, d1) && sw.elapsedMilliseconds < 30000) {
        if (h.state.liveTraces.isEmpty && h.state.liveTiles.isEmpty && h.state.liveBase == null) without++;
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
      DocRenderExecutor.debugStepDelay = null;
      expect(without, 0, reason: '$without frames after the release had neither trace nor real result');
      await h.quiet(what: 'commit');
      expect(h.notifier.debugLastPromotionMs, promoted, reason: 'a stroke that was not ready is not promoted');
      expect(h.state.liveTraces, isEmpty, reason: 'the document on screen has the stroke, so the trace is gone');
      await h.expectShowsCurrent('released before the first frame, after the commit (fit=$fit)');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final traceOnly in [false, true]) {
    test('the last points passed before the release have not been in a frame: the trace that stays includes them (${traceOnly ? 'trace-only stroke' : 'session not ready'})', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp), traceOnly: traceOnly);
      if (!traceOnly) h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(73, zoom, id: 's_tail');
      feed(h, strokePrefix(s, 6));
      await h.liveFrame();
      expect(h.state.liveTraces.single.points, hasLength(6));
      feed(h, strokePrefix(s, 14));
      final fin = strokeCommitted(strokePrefix(s, 14));
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces.single.points, hasLength(14));
      h.setDoc(committed);
      gate.complete();
      await h.quiet(what: 'commit');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('last points before the release, after the commit');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('released before the first frame with a ready session: promoted as usual without a trace, and no node runs after the commit', () async {
    LiveSession.debugWaitForCoverage = false;
    final h = await harness(attach: false);
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    // Select this local adjustment, so that its committed coverage is prepared when idle.
    h.container.read(selectedLocalIdProvider.notifier).set(_local);
    await h.quiet(what: 'open');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: 'prepare the session');
    expect(h.notifier.debugLiveReady, isTrue);
    final p = h.notifier.liveStart(intent);
    final part = strokePrefix(walk(73, zoom, id: 's_tap2'), 2);
    feed(h, part);
    final fin = strokeCommitted(part);
    final d1 = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    expect(h.state.liveTraces, isEmpty, reason: 'a ready stroke keeps no trace, since the real result comes within a frame or two');
    final ex = h.notifier.debugExecutor!;
    h.setDoc(d1);
    await _until(() => h.notifier.debugLastPromotionMs != null);
    final runs = Map.of(ex.debugNodeRuns);
    await h.quiet(what: 'commit');
    expect(h.notifier.debugLastPromotionMs, isNotNull, reason: 'a ready stroke is promoted as usual');
    expect(ex.debugNodeRuns, runs, reason: 'after the promotion the committed document hits the cache completely');
    await h.expectLiveShows(d1, 'ready and released before the first frame, after the commit');
  }, timeout: const Timeout(Duration(minutes: 3)));

  group('a stroke that is ready at the pointer down gets its first result without waiting for a frame', () {
    Future<(ViewportHarness, LiveBrushIntent, Stroke)> ready(bool fit) async {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: 'ready');
      expect(h.notifier.debugLiveReady, isTrue);
      return (h, intent, walk(61, fit ? 1.6 : zoom, id: 's_now'));
    }

    for (final fit in [false, true]) {
      test('there without a frame, equal to the cold render; the next frame does not compute the same points again (fit=$fit)', () async {
        final (h, intent, s) = await ready(fit);
        final frames0 = h.notifier.debugLiveFrames, late0 = h.notifier.debugLiveLateFrames;
        final p = h.notifier.liveStart(intent);
        final part = strokePrefix(s, 2);
        h.notifier.liveUpdate(part);
        expect(await _until(() => h.notifier.debugLiveShownPoints == 2, timeoutMs: 8000), isTrue);
        await h.expectLiveShows(p.apply(doc, part), 'no frame yet (fit=$fit)');
        for (var i = 0; i < 3; i++) {
          await pumpFrame();
        }
        expect(h.notifier.debugLiveFrames - frames0, 1);
        expect(h.notifier.debugLiveLateFrames, late0);
        expect(h.notifier.debugTraceFrames, 0);
        await paint(h, s, const [9, 30], p, on: doc, where: 'afterwards (fit=$fit)');
        h.notifier.liveCancel();
        await h.quiet(what: 'discard');
      });

      test('more points arrive before the first result was drawn: the next frame draws that result without computing everything again, and the one after it catches up (fit=$fit)', () async {
        final (h, intent, s) = await ready(fit);
        final frames0 = h.notifier.debugLiveFrames;
        final updates = h.notifier.debugLiveWork['effect']!;
        final p = h.notifier.liveStart(intent);
        final first = strokePrefix(s, 2);
        h.notifier.liveUpdate(first);
        expect(await _until(() => h.notifier.debugLiveShownPoints == 2, timeoutMs: 8000), isTrue);
        final updates0 = updates[0];
        for (final n in const [4, 7]) {
          h.notifier.liveUpdate(strokePrefix(s, n));
        }
        await pumpFrame();
        expect(updates[0], updates0, reason: 'this frame does not update the session');
        expect(h.notifier.debugLiveFrames - frames0, 1);
        expect(h.notifier.debugLiveShownPoints, 2);
        await h.expectLiveShows(p.apply(doc, first), 'first result (fit=$fit)');
        expect(h.notifier.debugLiveFrames - frames0, 1);
        await pumpFrame();
        expect(await _until(() => h.notifier.debugLiveShownPoints == 7, timeoutMs: 8000), isTrue);
        await h.expectLiveShows(p.apply(doc, strokePrefix(s, 7)), 'later points (fit=$fit)');
        expect(h.notifier.debugLiveFrames - frames0, 2);
        expect(h.notifier.debugTraceFrames, 0);
        h.notifier.liveCancel();
        await h.quiet(what: 'discard');
      });

      test('points that arrive after the first result was drawn: the next frame has them (fit=$fit)', () async {
        final (h, intent, s) = await ready(fit);
        final frames0 = h.notifier.debugLiveFrames;
        final updates = h.notifier.debugLiveWork['effect']!;
        final p = h.notifier.liveStart(intent);
        h.notifier.liveUpdate(strokePrefix(s, 2));
        expect(await _until(() => h.notifier.debugLiveShownPoints == 2, timeoutMs: 8000), isTrue);
        await pumpFrame();
        final updates0 = updates[0];
        h.notifier.liveUpdate(strokePrefix(s, 7));
        await pumpFrame();
        expect(updates[0], updates0 + 1, reason: 'no extra frame of delay');
        expect(await _until(() => h.notifier.debugLiveShownPoints == 7, timeoutMs: 8000), isTrue);
        await h.expectLiveShows(p.apply(doc, strokePrefix(s, 7)), 'later points (fit=$fit)');
        expect(h.notifier.debugLiveFrames - frames0, 2);
        h.notifier.liveCancel();
        await h.quiet(what: 'discard');
      });

      test('given up before a frame has run: the picture is the one before the stroke, and nothing was added to the cache (fit=$fit)', () async {
        final (h, intent, s) = await ready(fit);
        final cache = h.container.read(renderCacheProvider);
        final had = cache.length;
        h.notifier.liveStart(intent);
        h.notifier.liveUpdate(strokePrefix(s, 1));
        h.notifier.liveCancel();
        await h.quiet(what: 'discard');
        expect(cache.length, had);
        await h.expectShowsCurrent('given up (fit=$fit)');
      });
    }

    test('not ready: nothing appears without a frame, and the first frame shows the trace', () async {
      final h = await harness();
      LiveSession.debugWaitForCoverage = false;
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.container.read(renderCacheProvider).clear();
      h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final part = strokePrefix(walk(62, zoom), 2);
      h.notifier.liveUpdate(part, display: [for (final v in part.points.points) Offset(v.x, v.y)], displayWidth: 4);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(h.state.liveTraces, isEmpty);
      expect(h.notifier.debugLiveShownPoints, 0);
      await pumpFrame();
      expect(h.state.liveTraces, hasLength(1));
      h.notifier.liveCancel();
      await h.quiet(what: 'discard');
    });
  });

  for (final fit in [false, true]) {
    test('after an error in a frame the rest of the stroke falls back to the trace, and it renders as usual after the release (fit=$fit)', () async {
      addTearDown(() => LiveSession.debugBeforeRender = null);
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p = h.notifier.liveStart(intent);
      final s = walk(81, fit ? 1.6 : zoom, id: 's_err');
      await paint(h, s, const [2, 8], p, on: doc, where: 'before the error (fit=$fit)', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'ready session: real result');
      // From here on, every state update shows the stroke as a real result or as a trace.
      var without = 0;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        if (st.liveTraces.isEmpty && st.liveTiles.isEmpty && st.liveBase == null) without++;
      });
      addTearDown(sub.close);
      // The next frame fails inside the session.
      LiveSession.debugBeforeRender = () => throw StateError('test: this frame fails');
      await paint(h, s, const [16], p, trace: true);
      expect(h.state.liveTraces, hasLength(1), reason: 'falls back to the trace after the error (fit=$fit)');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s, 16).points.length);
      LiveSession.debugBeforeRender = null;
      // Later points: the trace follows them.
      final t0 = h.notifier.debugTraceFrames;
      // There is no session, so only pass the points and run one frame. `liveFrame` would wait for
      // the session to compute it.
      for (final n in const [30, 44]) {
        feed(h, strokePrefix(s, n));
        await pumpFrame();
      }
      expect(h.notifier.debugTraceFrames - t0, 2, reason: 'the trace is updated in every frame after the error (fit=$fit)');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s, 44).points.length);
      final fin = strokeCommitted(strokePrefix(s, 44));
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, hasLength(1), reason: 'no real result at the release, so the trace stays');
      h.setDoc(d1);
      sub.close();
      await h.quiet(what: 'commit');
      expect(without, 0, reason: '$without state updates had neither a real result nor a trace of the stroke (fit=$fit)');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('error in a frame, after the commit (fit=$fit)');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('no new points after the preparation: switches to the real result on its own (fit=$fit)', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveReady, isFalse);
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(82, fit ? 1.6 : zoom, id: 's_still');
      await paint(h, s, const [1, 4, 8], p, trace: true);
      expect(h.state.liveTraces, hasLength(1), reason: 'not ready: trace');
      // The pen is held still: no new points come after the preparation.
      gate.complete();
      bool real() => h.state.liveTraces.isEmpty && (h.state.liveTiles.isNotEmpty || h.state.liveBase != null);
      final sw = Stopwatch()..start();
      while (!real() && sw.elapsedMilliseconds < 10000) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(real(), isTrue, reason: 'the preparation is done and the pen did not move, but the screen still shows the trace (fit=$fit)');
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 8)), 'pen held still, once ready (fit=$fit)');
      h.notifier.liveCancel();
      await h.quiet(what: 'wind up');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final fit in [false, true]) {
    test('clone painted onto brush strokes with a color gate: every frame before that equals the cold render, then it falls back to the trace, and after the release it equals the committed document (fit=$fit)', () async {
      final doc = docWith(gated: true);
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom, const Offset(0.9, 0.5));
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeClone(const Vec2(0, 40)));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveArmed, isTrue);
      final p = h.notifier.liveStart(intent);
      // Goes left from an empty area into the gated strokes.
      final s = strokeOf('s_live', [for (var i = 0; i < 40; i++) Vec2(466 - 4.0 * i, 150)], radius: 8);
      await paint(h, s, const [2, 4], p, on: doc, where: 'before touching them', trace: true);
      await paint(h, s, const [20], p, trace: true);
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveTraces, hasLength(1));
      // There is no session, so only pass the points and run one frame.
      feed(h, s);
      await pumpFrame();
      expect(h.state.liveTraces.single.points.length, 40);
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      final committed = p.apply(doc, fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('after the commit');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('a slider is dragged right after a stroke, before the base layer is replaced: the first base layer of the drag removes the image that was kept, and the picture follows the slider', () async {
    addTearDown(() {
      ViewportRenderNotifier.debugBeforePromote = null;
      DocRenderExecutor.debugStepDelay = null;
    });
    final h = await harness();
    h.setDoc(doc);
    h.view(1);
    await h.quiet(what: 'open');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: 'prepare the session');
    final p = h.notifier.liveStart(intent);
    final s = walk(91, 1.6, id: 's_then_drag');
    await paint(h, s, const [1, 20, 60], p);
    final fin = strokeCommitted(s);
    final d1 = p.apply(doc, fin);
    // Start dragging before the promotion is done. When the promoted images go to the screen, the
    // base layer already has to draw a document of the drag, which is a real render instead of a
    // cache hit.
    final gate = Completer<void>();
    ViewportRenderNotifier.debugBeforePromote = () => gate.future;
    h.notifier.liveCommit(fin);
    h.setDoc(d1);
    await pumpFrame();
    h.setDragging(true);
    EditDocument dragged(int i) => d1.copyWith(develop: d1.develop.copyWith(exposure: d1.develop.exposure + 0.02 * i));
    h.setDoc(dragged(1));
    // Every render of the base layer takes longer than the time between two slider changes, so the
    // document has always changed again when it arrives.
    DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 15));
    gate.complete();
    ViewportRenderNotifier.debugBeforePromote = null;
    var landed = 0, covered = 0;
    EditDocument? lastBase;
    for (var i = 2; i < 60; i++) {
      h.setDoc(dragged(i));
      await pumpFrame();
      await Future<void>.delayed(const Duration(milliseconds: 8));
      final st = h.state;
      // A base layer of the drag has arrived, with the stroke in its document.
      if (!identical(st.baseDoc, lastBase) && !identical(st.baseDoc, doc) && st.baseDoc != null) {
        lastBase = st.baseDoc;
        landed++;
      }
      if (landed > 0 && st.liveBase != null) covered++;
    }
    DocRenderExecutor.debugStepDelay = null;
    expect(landed, greaterThan(1), reason: 'some base layers must arrive during the drag, otherwise this case tests nothing');
    expect(covered, 0, reason: 'after a base layer of the drag arrived, $covered frames still showed the image kept at the release (no feedback from the slider)');
    h.setDragging(false);
    await h.quiet(what: 'drag ended');
    expect(h.state.liveBase, isNull);
    await h.expectShowsCurrent('slider drag after a stroke, at the end');
  }, timeout: const Timeout(Duration(minutes: 3)));
  for (final fit in [false, true]) {
    test('a session opens while painting and gives the real result at once: the picture has no fewer points of the stroke than the last frame (fit=$fit)', () async {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      // Select this local adjustment, so that the idle preparation draws the committed coverage
      // (the checkpoints are in the cache too). The brush is not announced, so there is no prepared
      // session and it opens at the pointer down. This happens right after choosing the tool,
      // changing the document or promoting the previous stroke.
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: 'idle preparation');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      // For every state update, how many of the first points of the stroke the feedback on screen
      // has (trace or real result).
      final seen = <String>[];
      final points = <int>[];
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final real = st.liveTiles.isNotEmpty || st.liveBase != null;
        if (!real && st.liveTraces.isEmpty) return;
        final n = h.notifier.debugFeedbackShownPoints;
        points.add(n);
        seen.add('${st.liveTraces.isNotEmpty ? 'trace' : ''}${real ? 'real' : ''}$n');
      });
      addTearDown(sub.close);
      h.notifier.liveStart(intent);
      expect(h.notifier.debugLiveSession, isNull, reason: 'the session is not open yet at the pointer down');
      final s = walk(71, fit ? 1.6 : zoom, id: 's_open');
      // A few more points per frame, without waiting for the session to compute it, since real
      // frames do not wait either.
      for (var n = 2; n <= 60; n += 2) {
        feed(h, strokePrefix(s, n));
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
      await h.liveFrame();
      expect(seen.any((e) => e.startsWith('trace')), isTrue, reason: 'there must be a trace before the session opens');
      expect(seen.last.startsWith('real'), isTrue, reason: 'the last one must be a real result');
      var worst = 0;
      for (var i = 1; i < points.length; i++) {
        if (points[i - 1] - points[i] > worst) worst = points[i - 1] - points[i];
      }
      h.notifier.liveCancel();
      await h.quiet(what: 'wind up');
      expect(worst, 0, reason: 'a state update took $worst points of the stroke off the screen: ${seen.join(' → ')}');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('released while an update of the mask hint is due: the mask kept after the release equals the cold render of the committed document', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: 'open');
    h.notifier.showMask(_local);
    final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
    h.notifier.liveArm(intent);
    await h.quiet(what: 'prepare the session');
    final p = h.notifier.liveStart(intent);
    final s = walk(73, zoom, id: 's_owed');
    var owed = false;
    var n = 0;
    // Run frame by frame until one skips the mask hint and leaves the latest points due.
    for (n = 4; n <= 56 && !owed; n += 4) {
      final before = h.notifier.debugMaskSkips;
      h.notifier.liveUpdate(strokePrefix(s, n));
      await pumpFrame();
      for (var i = 0; i < 200 && h.notifier.debugBusy.contains('live session frame'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      owed = h.notifier.debugMaskSkips > before && !h.notifier.debugLiveSettled;
    }
    expect(owed, isTrue, reason: 'never reached the state in which an update of the mask hint is due');
    final fin = strokeCommitted(strokePrefix(s, n - 4));
    final committed = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: 'commit');
    await h.expectShowsCurrent('mask hint due, after the commit');
    await h.expectMaskShows(committed, _local, 'mask hint after a release with an update due');
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final fit in [false, true]) {
    test('a stroke held still longer than liveIdleYield gives up the live level and the waiting preparation finishes; a new point registers it again, and it is promoted as usual (fit=$fit)', () async {
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      // Monotonic clock = real clock + skew. Only a jump of skew counts as "that much time has
      // passed", while the grace period of the scheduler follows the real time.
      final clock = Stopwatch()..start();
      var skew = const Duration(hours: 1);
      debugMonotonicNow = () => clock.elapsed + skew;
      addTearDown(() => debugMonotonicNow = null);
      final t = ViewportRenderNotifier.liveIdleYield = idleYieldDefault;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      // Slow down the preparation of the selected coverage (at the preview level), so that it is
      // still running at the pointer down and pauses at a checkpoint while painting.
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      expect(await _until(() => h.notifier.debugSelBusy > 0), isTrue);
      final p = h.notifier.liveStart(intent);
      expect(h.notifier.debugHoldsLiveLane, isTrue);
      expect(h.notifier.debugLiveIdleArmed, isTrue, reason: 'while the level is held, the timer that checks for the limit is running');
      // From here on the preparation waits for the live level and needs no slowing down. Do not
      // compare with cold renders until it is given up: the real time between two points must be
      // far below liveIdleYield, whose timer is real. The picture is checked afterwards.
      DocRenderExecutor.debugStepDelay = null;
      final s = walk(81, fit ? 1.6 : zoom, id: 's_idle');
      await paint(h, s, const [1, 12, 31], p);

      // Before the limit: check once. The level is still held (the timer waits for the rest) and
      // the preparation still paused.
      skew += t - const Duration(seconds: 2);
      h.notifier.debugLiveIdleFire();
      expect(h.notifier.debugHoldsLiveLane, isTrue, reason: 'not given up less than ${t.inSeconds} s after the last point');
      expect(h.notifier.debugLiveIdleArmed, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(h.notifier.debugSelBusy, greaterThan(0), reason: 'the preparation is paused while painting (fit=$fit)');

      // At the limit the level is given up. The waiting preparation finishes and the scheduler has
      // no tasks, while the session and the stroke on screen stay.
      skew += const Duration(seconds: 3);
      h.notifier.debugLiveIdleFire();
      expect(await _until(() => h.notifier.debugSelBusy == 0, timeoutMs: 10000), isTrue, reason: 'the preparation did not finish after the level was given up (fit=$fit)');
      expect(h.notifier.debugHoldsLiveLane, isFalse);
      expect(h.notifier.debugLiveIdleArmed, isFalse, reason: 'no timer after the level was given up');
      await h.quiet(what: 'level given up');
      expect(h.scheduler.debugActiveTasks, 0);
      expect(h.notifier.debugLiveSession, isNotNull, reason: 'the session stays');
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 31)), 'after the level was given up (fit=$fit)');

      // New points arrive: registered again, with real results as usual.
      h.notifier.liveUpdate(strokePrefix(s, 45));
      expect(h.notifier.debugHoldsLiveLane, isTrue, reason: 'new points must register it again');
      expect(h.notifier.debugLiveIdleArmed, isTrue);
      expect(h.scheduler.debugActiveTasks, 1);
      await h.liveFrame();
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 45)), 'registered again (fit=$fit)');

      // Given up once more and then released: promoted as usual, holding the level during the
      // promotion, and the picture equals the committed document.
      skew += t + const Duration(seconds: 1);
      h.notifier.debugLiveIdleFire();
      expect(h.notifier.debugHoldsLiveLane, isFalse);
      final fin = strokeCommitted(strokePrefix(s, 45));
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.scheduler.debugActiveTasks, greaterThan(0), reason: 'registered in the scheduler during the promotion');
      expect(h.notifier.debugLiveIdleArmed, isFalse);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      expect(h.notifier.debugLastPromotionMs, isNotNull, reason: 'promoted as usual');
      expect(h.scheduler.debugActiveTasks, 0);
      await h.expectShowsCurrent('held still, after the commit (fit=$fit)');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final why in ['request properties differ', 'promotion fails']) {
    for (final fit in [true, false]) {
      test('the promotion gives nothing ($why): the last frame of the stroke stays on screen until a normal render replaces it, and so does the mask hint (fit=$fit)', () async {
        addTearDown(() {
          debugDitherLastPass = false;
          LiveSession.debugBeforeRender = null;
        });
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        h.notifier.showMask(_local);
        final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        final before = Map.of(h.state.tiles);
        final beforeMask = Map.of(h.state.maskTiles);
        final beforeMaskBase = h.state.maskBase;
        final p = h.notifier.liveStart(intent);
        final s = walk(91, fit ? 1.6 : zoom, id: 's_unpromoted');
        await paint(h, s, const [1, 20, 40], p, on: doc, where: 'before the release ($why, fit=$fit)');
        // The tiles that the stroke changed, each with the image of its last frame.
        final touched = h.state.liveTiles.keys.toList();
        expect(fit ? h.state.liveBase != null : touched.isNotEmpty, isTrue);
        final touchedMask = h.state.liveMaskTiles.keys.toList();
        expect(fit ? h.state.liveMask != null : touchedMask.isNotEmpty, isTrue);

        // Every state update from the release on shows the stroke. For the base layer this is the
        // live or kept image, or a base layer whose document has it. For tiles, none of those it
        // changed shows the image from before the stroke. The mask hint likewise.
        var without = 0, withoutMask = 0, updates = 0;
        bool has(EditDocument? d) =>
            d != null && d.locals.any((l) => l.components.any((c) => c is BrushComponent && c.strokes.any((x) => x.id == s.id)));
        final sub = h.container.listen(viewportRenderProvider, (_, st) {
          updates++;
          if (fit) {
            if (st.liveBase == null && !has(st.baseDoc)) without++;
          } else if (touched.any((id) => st.liveTiles[id] == null && (st.tiles[id] == null || identical(st.tiles[id], before[id])))) {
            without++;
          }
          if (fit
              ? st.liveMask == null && (st.maskBase == null || identical(st.maskBase, beforeMaskBase))
              : touchedMask.any(
                  (id) => st.liveMaskTiles[id] == null && (st.maskTiles[id] == null || identical(st.maskTiles[id], beforeMask[id])),
                )) {
            withoutMask++;
          }
        });
        addTearDown(sub.close);

        final unpromoted = LiveSession.debugUnpromoted;
        final fin = strokeCommitted(s);
        if (why == 'promotion fails') {
          // There are points left at the release, so the session adds a frame during the promotion.
          // Make it fail.
          var thrown = false;
          LiveSession.debugBeforeRender = () {
            if (thrown) return Future.value();
            thrown = true;
            throw StateError('test: the promotion fails');
          };
        } else {
          // A debug switch that affects pixels changes while painting. The session computed its
          // pixels with the old value, so they must not go under the current keys. In reality this
          // happens when a release comes after the full-size pixels are attached and before the
          // session opens again.
          debugDitherLastPass = true;
        }
        final committed = p.apply(doc, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: 'commit');
        LiveSession.debugBeforeRender = null;
        if (why == 'request properties differ') {
          expect(LiveSession.debugUnpromoted, greaterThan(unpromoted), reason: 'this case must reach "not promoted"');
        }
        expect(updates, greaterThan(0));
        expect(without, 0, reason: '$without state updates after the release did not show the stroke ($why, fit=$fit)');
        expect(withoutMask, 0, reason: '$withoutMask state updates after the release had no mask hint ($why, fit=$fit)');
        sub.close();
        expect(h.state.liveTiles, isEmpty);
        if (fit) expect(h.state.liveBase, isNull, reason: 'the kept image is released once the base layer shows the committed document');
        await h.expectShowsCurrent('promotion gave nothing, after the commit ($why, fit=$fit)');
        // The images that were kept have no content key, so the next stroke does not use them as
        // its base, and every frame equals the cold render.
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)));
        final s2 = walk(92, fit ? 1.6 : zoom, id: 's_next');
        await paint(h, s2, const [8, 30], p2, on: committed, where: 'next stroke ($why, fit=$fit)');
        h.notifier.liveCancel();
        await h.quiet(what: 'wind up');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }

  for (final fit in [true, false]) {
    test('an image kept at the release fails to rasterize (a real failure): not promoted, the frame that may have failed is replaced by the trace, and the picture then equals the cold render (fit=$fit)', () async {
      addTearDown(() {
        LiveSession.checkKeptOnImpeller = false;
        debugUseSyncRaster = null;
        debugFailDeferredPass = null;
      });
      // Take the path where the copy is returned as it is, which phones always use and which is
      // forced on the host and on Windows: the images kept are then the results of passes nobody
      // waited for. The check is off by default on that path; turn it on to see what the preview
      // area does after a failure.
      LiveSession.checkKeptOnImpeller = true;
      debugUseSyncRaster = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.notifier.showMask(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p = h.notifier.liveStart(intent);
      final s = walk(93, fit ? 1.6 : zoom, id: 's_rasterfail');
      await paint(h, s, const [1, 20, 40], p, on: doc, where: 'before the failure (fit=$fit)', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'real result on screen before the release');
      // There are points left at the release, so the session adds a frame during the promotion.
      // From the release to the end of the promotion, every combined image (a pass as large as the
      // target) really fails. Both sessions are promoted together, and a whole-layer target is
      // assembled once more at the release, so the later image is the one kept.
      final sizes = {
        for (final img in [...h.state.liveTiles.values, ?h.state.liveBase]) (img.width, img.height),
      };
      expect(sizes, isNotEmpty);
      var failed = 0, armed = true;
      debugFailDeferredPass = (w, hh) {
        if (!armed || !sizes.contains((w, hh))) return false;
        failed++;
        return true;
      };
      bool has(EditDocument? d) =>
          d != null && d.locals.any((l) => l.components.any((c) => c is BrushComponent && c.strokes.any((x) => x.id == s.id)));
      // Every state update from the release on shows the live picture of the stroke (before the
      // failure is found), its trace, or a document that has it.
      var noFeedback = 0, traceOnly = 0, updates = 0;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        updates++;
        final live = st.liveBase != null || st.liveTiles.isNotEmpty;
        // The live picture is gone, so the promotion has ended and later renders work as usual.
        if (!live) armed = false;
        if (!live && st.liveTraces.isEmpty && !has(st.shownDoc)) noFeedback++;
        if (!live && st.liveTraces.isNotEmpty) traceOnly++;
      });
      addTearDown(sub.close);
      h.notifier.debugLastPromotionMs = null;
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      debugFailDeferredPass = null;
      sub.close();
      expect(failed, greaterThan(0), reason: 'no pass was made to fail (none matched the sizes $sizes)');
      expect(h.notifier.debugLastPromotionMs, isNull, reason: 'promoted although the image kept has failed');
      expect(updates, greaterThan(0));
      expect(noFeedback, 0, reason: '$noFeedback state updates after the release showed nothing of the stroke (fit=$fit)');
      expect(traceOnly, greaterThan(0), reason: 'must switch to the trace after the failed promotion (fit=$fit)');
      expect(h.state.liveTraces, isEmpty, reason: 'the trace goes away once the document on screen has the stroke');
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull);
      // The failed image is neither in the cache nor on screen: the picture equals the cold render
      // of the committed document.
      await h.expectShowsCurrent('failed image, after the commit (fit=$fit)');
      // The next stroke works as usual.
      final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)));
      final s2 = walk(94, fit ? 1.6 : zoom, id: 's_next');
      await paint(h, s2, const [8, 30], p2, on: committed, where: 'next stroke after the failure (fit=$fit)');
      h.notifier.liveCancel();
      await h.quiet(what: 'wind up');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final fit in [false, true]) {
    test('"ready" means that the first frame of a stroke is the real result: a session without the checkpoints of its targets does not count as ready (fit=$fit)', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final cache = h.container.read(renderCacheProvider);
      // Select this local adjustment with the brush pointing at it, so that its committed coverage
      // is prepared when idle.
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      h.notifier.liveArm(LiveBrushIntent(placeInto(_local, _comp)));
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveReady, isTrue, reason: 'checkpoints and committed coverage are there, so it is ready (fit=$fit)');
      // With a crowded cache, the checkpoints of the targets (images after `warp`) are evicted, and
      // the session opens again (here the brush is put away and taken up). Hold the preparation of
      // the checkpoints at its start, to look at the time when they are not at hand.
      h.notifier.liveArm(null);
      await h.quiet(what: 'brush put away');
      cache.clearKind(CacheKind.warped);
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      expect(await _until(() => h.notifier.debugLiveArmed && h.notifier.debugSelBusy == 0), isTrue);
      await pumpFrame();
      final ready = h.notifier.debugLiveReady;
      final p = h.notifier.liveStart(intent);
      final s = walk(95, fit ? 1.6 : zoom, id: 's_ck');
      await paint(h, s, const [1], p, trace: true);
      final real = h.state.liveTraces.isEmpty && h.notifier.debugLiveShownPoints > 0;
      expect(!ready || real, isTrue, reason: '"ready" holds, but the first frame of the stroke is not the real result (fit=$fit)');
      expect(ready, isFalse, reason: 'the checkpoints of the targets are not at hand, so it is not ready (fit=$fit)');
      expect(h.state.liveTraces, hasLength(1), reason: 'not ready: the first frame is a trace (fit=$fit)');
      // After the preparation everything is as usual: the real result equals the cold render, and
      // after the release it equals the committed document.
      gate.complete();
      LiveSession.debugBeforePrepare = null;
      await h.notifier.debugLiveSession!.debugPrepared;
      await paint(h, s, const [8, 30, 60], p, on: doc, where: 'checkpoints prepared (fit=$fit)', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'fit=$fit');
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('checkpoints prepared, after the commit (fit=$fit)');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final fit in [false, true]) {
    test('after the checkpoints of the targets were evicted, they are prepared again when idle and kept in the cache, and it is ready again; a stroke then has not a single frame of trace (fit=$fit)', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final cache = h.container.read(renderCacheProvider);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveReady, isTrue, reason: 'fit=$fit');
      final ex = h.notifier.debugExecutor!;
      int runs() => ex.debugNodeRuns.values.fold(0, (a, b) => a + b);
      // The brush points at it: the checkpoints of the targets are kept in the cache, at the level
      // evicted last.
      bool allPinned() =>
          cache.debugHeldEntries.isNotEmpty &&
          cache.debugHeldEntries.every((k) => cache.priorityOf(k.$1, k.$2) == CachePriority.pinned);
      expect(allPinned(), isTrue, reason: 'the checkpoints must be kept while the brush points at it (fit=$fit)');
      expect(h.notifier.debugCheckpointJobs, 0, reason: 'all checkpoints are in the cache, so nothing is prepared (fit=$fit)');

      // The checkpoints are evicted (removed directly here) and the session opens again: not ready
      // at first, prepared when idle, then ready. Two rounds.
      for (final round in [1, 2]) {
        h.notifier.liveArm(null);
        await h.quiet(what: 'brush put away');
        expect(cache.debugHeldEntries, isEmpty, reason: 'the brush is put away, so nothing is kept (fit=$fit)');
        cache.clearKind(CacheKind.warped);
        final jobs = h.notifier.debugCheckpointJobs, before = runs();
        // Hold the preparation at its start, to look at the state before it finishes.
        final gate = Completer<void>();
        LiveSession.debugBeforePrepare = () => gate.future;
        h.notifier.liveArm(intent);
        expect(
          await _until(() => h.notifier.debugCheckpointJobs == jobs + 1),
          isTrue,
          reason: 'round $round: must be prepared again when idle (fit=$fit)',
        );
        expect(h.notifier.debugLiveReady, isFalse, reason: 'round $round: the checkpoints are not at hand, so the new session is not ready (fit=$fit)');
        gate.complete();
        LiveSession.debugBeforePrepare = null;
        await h.quiet(what: 'prepare checkpoints');
        expect(h.notifier.debugCheckpointJobs, jobs + 1, reason: 'round $round: prepared only once (fit=$fit)');
        expect(runs(), greaterThan(before), reason: 'round $round: the checkpoints are computed on the spot (fit=$fit)');
        expect(h.notifier.debugLiveSession!.debugUnpinnedTargets, 0, reason: 'fit=$fit');
        expect(h.notifier.debugLiveReady, isTrue, reason: 'round $round: ready again after the preparation (fit=$fit)');
        expect(allPinned(), isTrue, reason: 'round $round: checkpoints computed on the spot are kept too (fit=$fit)');
      }

      // Ready means that the first frame of a stroke is the real result: this stroke has no frame
      // of trace, and every frame equals the cold render.
      final traces = h.notifier.debugTraceFrames;
      final armed = h.notifier.debugLiveSession!;
      final p = h.notifier.liveStart(intent);
      final s = walk(96, fit ? 1.6 : zoom, id: 's_ahead');
      await paint(h, s, const [1, 8, 30, 60], p, on: doc, where: 'checkpoints prepared again (fit=$fit)', trace: true);
      expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: 'fit=$fit');
      expect(h.notifier.debugTraceFrames, traces, reason: 'ready, so there must be no trace (fit=$fit)');
      expect(armed.debugPendingFrames, 0, reason: 'fit=$fit');
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      final after = runs();
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      // The base layer renders as usual. At fit it is the target and hits the promoted image; when
      // zoomed in, tiles cover it and it is drawn when idle. Count only the preparations of
      // checkpoints.
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('checkpoints prepared again, after the commit (fit=$fit)');
      // After the commit the session opens again with the new document. The checkpoints were kept
      // in the cache, so nothing is prepared and it is ready at once.
      expect(h.notifier.debugCheckpointJobs, 2, reason: 'no checkpoints must be prepared after the commit (fit=$fit)');
      expect(h.notifier.debugLiveReady, isTrue, reason: 'after the commit (fit=$fit)');
      expect(allPinned(), isTrue, reason: 'fit=$fit');
      if (fit) expect(runs(), after, reason: 'the committed base layer and the next session must hit the cache (fit=$fit)');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('pointer down while the checkpoints are still being prepared: the trace comes first, the preparation is not repeated and switches to the real result when it is done, which equals the cold render', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    for (final fit in [false, true]) {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final cache = h.container.read(renderCacheProvider);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      h.notifier.liveArm(null);
      await h.quiet(what: 'brush put away');
      cache.clearKind(CacheKind.warped);
      // Hold the preparation at its start, so that it is still running at the pointer down.
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      h.notifier.liveArm(intent);
      expect(await _until(() => h.notifier.debugCheckpointJobs == 1), isTrue, reason: 'fit=$fit');
      final session = h.notifier.debugLiveSession!;
      expect(session.preparing, isTrue, reason: 'fit=$fit');
      final p = h.notifier.liveStart(intent);
      final s = walk(97, fit ? 1.6 : zoom, id: 's_during');
      await paint(h, s, const [1, 4, 8], p, trace: true);
      expect(identical(h.notifier.debugLiveSession, session), isTrue, reason: 'the pointer down does not open the session again (fit=$fit)');
      expect(h.state.liveTraces, hasLength(1), reason: 'the preparation is still running: trace (fit=$fit)');
      expect(h.notifier.debugLiveShownPoints, 0, reason: 'fit=$fit');
      // The preparation is done: without new points it switches to the real result on its own.
      gate.complete();
      LiveSession.debugBeforePrepare = null;
      bool real() => h.state.liveTraces.isEmpty && (h.state.liveTiles.isNotEmpty || h.state.liveBase != null);
      final sw = Stopwatch()..start();
      while (!real() && sw.elapsedMilliseconds < 10000) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(real(), isTrue, reason: 'the preparation is done and the pen did not move, but the screen still shows the trace (fit=$fit)');
      expect(h.notifier.debugCheckpointJobs, 1, reason: 'prepared only once (fit=$fit)');
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 8)), 'prepared during the stroke (fit=$fit)');
      await paint(h, s, const [30, 60], p, on: doc, where: 'painting on after the preparation (fit=$fit)', trace: true);
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('prepared during the stroke, after the commit (fit=$fit)');
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  // ---- Retouch strokes: clone and the history brush use the same path as the local brush, with `local` of the placement null ----
  group('retouch strokes', () {
    late EditDocument docR;
    setUpAll(() {
      final all = sampleDocs(_w, _h);
      // Local adjustments plus existing retouch layers (one stroke each of clone, heal, spot heal
      // and history brush) and snapshots.
      docR = all['locals']!.copyWith(retouch: all['retouch']!.retouch, snapshots: all['retouch']!.snapshots);
    });

    test('clone with tiles: prepared in advance, checkpoints in canonical space included; every frame equals the cold render; after the release no node runs, and the next stroke is ready at once', () async {
      final h = await harness(attach: false);
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeClone(const Vec2(40, -25)));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveArmed, isTrue);
      expect(h.notifier.debugLiveReady, isTrue, reason: 'the checkpoints in canonical space are prepared when idle too, so the first frame of a stroke is the real result');
      final armed = h.notifier.debugLiveSession!;
      expect(armed.debugCanonPinned, isTrue);

      final p = h.notifier.liveStart(LiveBrushIntent(placeClone(const Vec2(40, -25))));
      expect(identical(p, intent.placement), isTrue, reason: 'when the prepared session matches, returns the placement it was prepared with');
      expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: 'the pointer down must not open the session again');
      final s = walk(61, zoom);
      await paint(h, s, frames, p, on: docR, where: 'while painting');
      expect(h.state.liveTiles, isNotEmpty);
      expect(identical(h.state.shownDoc, docR), isTrue);
      expect(armed.debugFullTargets, 0);
      expect(armed.debugPendingFrames, 0, reason: 'a ready session has no frame of trace');

      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final fin = strokeCommitted(s);
      final committed = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      expect(h.state.liveTiles, isEmpty);
      expect(identical(h.state.shownDoc, committed), isTrue);
      await h.expectLiveShows(committed, 'clone, after the commit');
      expect(ex.debugNodeRuns, runs, reason: 'the committed tiles and the next session must hit the cache completely');
      expect(h.notifier.debugLiveReady, isTrue, reason: 'ready again for the new document after the commit (the canonical side was stored at the release)');
    });

    for (final fit in [false, true]) {
      test('size or hardness changed after the preparation: the session stays open and ready, and the first frame is the real result (fit=$fit)', () async {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        for (final (name, place) in <(String, BrushStrokePlacement Function())>[
          ('local brush', () => placeInto(_local, _comp)),
          ('clone', () => placeClone(const Vec2(40, -25))),
          ('history brush', () => placeHistory(const NodeId('h_before'))),
        ]) {
          for (final (k, scale) in [0.4, 1.0, 3.0].indexed) {
            final where = '$name, size ×$scale, fit=$fit';
            h.notifier.liveArm(LiveBrushIntent(place()));
            await h.quiet(what: 'prepare the session');
            expect(h.notifier.debugLiveReady, isTrue, reason: where);
            final armed = h.notifier.debugLiveSession;
            final traces = h.notifier.debugTraceFrames;
            final p = h.notifier.liveStart(LiveBrushIntent(place()));
            final s0 = walk(200 + k, fit ? 1.6 : zoom, id: 's_size$k');
            final s = Stroke(id: s0.id, radius: s0.radius * scale, hardness: 0.3 * k, points: s0.points);
            await paint(h, s, const [1, 6], p, on: docR, where: where, trace: true);
            expect(h.notifier.debugTraceFrames, traces, reason: where);
            expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: where);
            h.notifier.liveCancel();
            await h.quiet(what: 'discard');
          }
          h.notifier.liveArm(null);
          await h.quiet(what: 'brush put away');
        }
      });
    }

    test('history brush with only the base layer: every frame equals the cold render; after the release no node runs (the whole-layer retouch result is promoted too)', () async {
      final h = await harness();
      h.setDoc(docR);
      h.view(1);
      await h.quiet(what: 'open');
      expect(h.state.tiles, isEmpty);
      final intent = LiveBrushIntent(placeHistory(const NodeId('h_before')));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveReady, isTrue);
      final p = h.notifier.liveStart(intent);
      // Paint over the existing clone stroke, so that the history brush restores it to the look of
      // the snapshot.
      final s = walkStroke(62, const Vec2(_w / 2 - 110, _h / 2 + 15), within: const ui.Rect.fromLTWH(60, 120, 200, 120), radius: 12, step: 5);
      await paint(h, s, frames, p, on: docR, where: 'while painting');
      expect(h.state.liveBase, isNotNull);
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final fin = strokeCommitted(s);
      final committed = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      expect(h.state.liveBase, isNull);
      await h.expectShowsCurrent('history brush, after the commit');
      expect(ex.debugNodeRuns, runs, reason: 'the committed base layer and the next session must hit the cache completely');
      expect(h.notifier.debugLiveReady, isTrue);
    });

    test('pointer down without a prepared session (clone with a distant source; history brush with a snapshot used for the first time): it opens then, every frame equals the cold render, and after the release it equals the committed document', () async {
      final snap = HistorySnapshot(label: 'earlier', at: DateTime.utc(2026, 12, 1), fromRevision: 3);
      for (final placement in [placeClone(const Vec2(-170, 90)), placeHistory(const NodeId('h_new'), snapshot: snap)]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final p = h.notifier.liveStart(LiveBrushIntent(placement));
        final s = walk(63, zoom);
        await paint(h, s, frames, p, on: docR, where: 'while painting');
        final fin = strokeCommitted(s);
        h.notifier.liveCommit(fin);
        h.setDoc(p.apply(docR, fin));
        await h.quiet(what: 'commit');
        await h.expectShowsCurrent('retouch without a prepared session, after the commit (${placement.key})');
        await h.dispose();
      }
    });

    test('cancel: the picture returns to before the stroke, nothing was added to the cache, and painting works afterwards', () async {
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = LiveBrushIntent(placeClone(const Vec2(30, 40)));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        final cache = h.container.read(renderCacheProvider);
        final entries = cache.length;
        final p = h.notifier.liveStart(intent);
        final s = walk(64, fit ? 1.6 : zoom);
        await paint(h, s, const [1, 9, 30], p);
        expect(fit ? h.state.liveBase : h.state.liveTiles.isNotEmpty ? h.state.liveTiles : null, isNotNull);
        h.notifier.liveCancel();
        expect(h.state.liveTiles, isEmpty);
        expect(h.state.liveBase, isNull);
        await h.quiet(what: 'cancel');
        expect(cache.length, entries, reason: 'a canceled stroke puts nothing in the cache (fit=$fit)');
        await h.expectShowsCurrent('retouch, after the cancel (fit=$fit)');
        expect(h.notifier.debugLiveReady, isTrue, reason: 'still ready after the cancel');
        final p2 = h.notifier.liveStart(intent);
        await paint(h, s, const [3, 20], p2, on: docR, where: 'retouch, painting after the cancel');
        h.notifier.liveCancel();
        await h.quiet(what: 'canceled again');
        await h.dispose();
      }
    });

    test('undo after the commit: the picture is the document before the stroke, without leftovers; a redo equals the committed document', () async {
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = LiveBrushIntent(placeClone(const Vec2(-35, 20)));
        final p = h.notifier.liveStart(intent);
        final s = walk(65, fit ? 1.6 : zoom);
        await paint(h, s, const [1, 14, 40, 60], p);
        final fin = strokeCommitted(s);
        final committed = p.apply(docR, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.liveFrame();
        h.setDoc(docR);
        await h.quiet(what: 'undo');
        expect(h.state.liveTiles, isEmpty);
        expect(h.state.liveBase, isNull);
        expect(h.state.liveTraces, isEmpty);
        await h.expectShowsCurrent('retouch, after the undo (fit=$fit)');
        h.setDoc(committed);
        await h.quiet(what: 'redo');
        await h.expectShowsCurrent('retouch, after the redo (fit=$fit)');
        await h.dispose();
      }
    });

    test('the viewport changes while painting (panned, or zoomed out to only the base layer): goes on with the new targets once it settles', () async {
      final h = await harness();
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final p = h.notifier.liveStart(LiveBrushIntent(placeClone(const Vec2(45, 30))));
      const wide = ui.Rect.fromLTRB(_w * 0.3, _h * 0.3, _w * 0.8, _h * 0.7);
      final s = walkStroke(67, const Vec2(_w * 0.5, _h * 0.5), within: wide, radius: 7, step: 5, points: 70);
      await paint(h, s, const [1, 12, 30], p, on: docR, where: 'retouch, before the viewport change');
      final first = h.notifier.debugLiveSession;
      h.view(zoom, const Offset(0.62, 0.55));
      expect(await _until(() => !identical(h.notifier.debugLiveSession, first) && h.notifier.debugLiveSession != null), isTrue);
      await h.quiet(what: 'pan', stroking: true);
      await h.liveFrame();
      await h.expectLiveShows(p.apply(docR, strokePrefix(s, 30)), 'retouch, after the pan');
      await paint(h, s, const [41, 52], p, on: docR, where: 'retouch, after the pan');
      h.view(1);
      final second = h.notifier.debugLiveSession;
      expect(await _until(() => !identical(h.notifier.debugLiveSession, second) && h.notifier.debugLiveSession != null), isTrue);
      await h.liveFrame();
      expect(await _until(() => h.state.liveBase != null), isTrue);
      await paint(h, s, const [61, 70], p);
      final part = p.apply(docR, strokePrefix(s, 70));
      final baseLod = h.notifier.baseLodFor(docR, dragging: false);
      expect(
        ViewportHarness.samePixels(await pixelsOf(h.state.liveBase!), await h.coldWhole(part, baseLod)),
        isTrue,
        reason: 'the live base layer differs from the cold render after zooming out (retouch)',
      );
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(docR, fin));
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('retouch, viewport change, after the commit');
    });

    test('a stroke that involves a component with edge-aware refinement opens no session: the trace is shown while painting and until the document on screen has the stroke, and the picture equals the cold render', () async {
      DocGraphBuilder.debugEdgeRefine = true;
      addTearDown(() => DocGraphBuilder.debugEdgeRefine = false);
      const tint = ui.Color(0x402196F3);
      // The brush component of the local adjustment has edge-aware refinement. Neither a stroke
      // painted into it nor a retouch stroke in a document that has it can open a session.
      final docE = docR.updateLocal(
        _local,
        (l) => l.updateComponent(
          _comp,
          (c) => (c as BrushComponent).withRefine(const EdgeRefine(tolerance: 0.15, edgeStrength: 0.8)),
        ),
      );
      for (final fit in [false, true]) {
        for (final retouch in [false, true]) {
          final where = 'fit=$fit, retouch=$retouch';
          final h = await harness();
          h.setDoc(docE);
          final zoom = fit ? 1.0 : zoomFor(h, docE, 0);
          h.view(zoom);
          await h.quiet(what: 'open');
          await h.expectShowsCurrent('opened ($where)');
          final intent = retouch
              ? LiveBrushIntent(placeClone(const Vec2(40, -30)), traceColor: tint)
              : LiveBrushIntent(placeInto(_local, _comp));
          h.notifier.liveArm(intent);
          await h.quiet(what: 'selected');
          expect(h.notifier.debugLiveSession, isNull, reason: 'no session is prepared before the stroke ($where)');
          final sessions = DocRenderExecutor.debugLiveSessions;
          final p = h.notifier.liveStart(intent);
          final s = walk(retouch ? 72 : 71, fit ? 1.6 : zoom, id: 's_edge');
          await paint(h, s, const [1, 6, 14], p, trace: true);
          expect(h.notifier.debugLiveSession, isNull, reason: 'no live session is opened ($where)');
          expect(DocRenderExecutor.debugLiveSessions, sessions, reason: where);
          expect(h.state.liveTraces, hasLength(1), reason: 'the trace of the stroke is on screen while painting ($where)');
          final fin = strokeCommitted(strokePrefix(s, 14));
          final committed = p.apply(docE, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: 'commit');
          expect(identical(h.state.shownDoc, committed), isTrue);
          expect(h.state.liveTraces, isEmpty, reason: 'the document on screen has the stroke, so the trace is gone ($where)');
          await h.expectShowsCurrent('after the release ($where)');
          h.notifier.liveArm(null);
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// [docR] plus a local adjustment with a history restore that uses [snapshot]. The document has
    /// only `h_live`.
    EditDocument withRestore(String snapshot) => docR.copyWith(
      locals: [
        ...docR.locals,
        LocalAdjustment(
          id: const NodeId('l_live_h'),
          components: [
            BrushComponent(
              id: const NodeId('c_live_h'),
              strokes: [strokeOf('s_live_h', [const Vec2(200, 160), const Vec2(420, 300)], radius: 60)],
            ),
          ],
          effect: HistoryRestoreEffect(NodeId(snapshot)),
        ),
      ],
      snapshots: {
        ...docR.snapshots,
        const NodeId('h_live'): HistorySnapshot(
          label: 'live',
          at: DateTime.utc(2020, 1, 1),
          fromRevision: 0,
          develop: const DevelopParams(exposure: 1.2, saturation: -30),
        ),
      },
    );

    test('a history restore is active in the document: sessions open as usual for the parameter brush, for painting into its mask, for the mask hint and for retouch strokes, and are prepared before the stroke;'
        ' every frame equals the cold render, and after the release it equals the committed document', () async {
      const tint = ui.Color(0x402196F3);
      const own = NodeId('l_live_h'), ownComp = NodeId('c_live_h');
      final docH = withRestore('h_live');
      expect(DocGraphBuilder.build(docH).nodes.whereType<HistoryApplyNode>(), hasLength(1));
      for (final (fit, kind) in [
        (false, 'brush'),
        (true, 'brush'),
        (false, 'own'),
        (true, 'own'),
        (true, 'mask'),
        (false, 'retouch'),
      ]) {
        final where = 'fit=$fit, $kind';
        final h = await harness();
        h.setDoc(docH);
        final zoom = fit ? 1.0 : zoomFor(h, docH, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        await h.expectShowsCurrent('history restore, opened ($where)');
        final intent = switch (kind) {
          'retouch' => LiveBrushIntent(placeClone(const Vec2(40, -30)), traceColor: tint),
          'mask' => LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)),
          'own' => LiveBrushIntent(placeInto(own, ownComp)),
          _ => LiveBrushIntent(placeInto(_local, _comp)),
        };
        h.notifier.liveArm(intent);
        await h.quiet(what: 'selected');
        expect(h.notifier.debugLiveArmed, isTrue, reason: 'a session is prepared before the stroke as usual ($where)');
        // The canonical checkpoints of a retouch stroke and the committed coverage of a brush are
        // prepared separately. Check only that it is ready in the end.
        expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: 'not ready ($where)');
        final p = h.notifier.liveStart(intent);
        final s = walk(kind == 'retouch' ? 76 : 75, fit ? 1.6 : zoom, id: 's_hr');
        await paint(h, s, const [1, 6, 14], p, on: docH, where: 'history restore in the document ($where)', trace: true);
        expect(h.notifier.debugLiveSession, isNotNull, reason: 'a live session is open ($where)');
        expect(h.state.liveTraces, isEmpty, reason: 'the real result is shown while painting, not a trace ($where)');
        expect(h.notifier.debugTraceFrames, 0, reason: 'a ready stroke has no frame of trace ($where)');
        final fin = strokeCommitted(strokePrefix(s, 14));
        final committed = p.apply(docH, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: 'commit');
        expect(identical(h.state.shownDoc, committed), isTrue);
        await h.expectLiveShows(committed, 'history restore, after the release ($where)');
        h.notifier.liveArm(null);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('a stroke that creates a local adjustment with a history restore and writes its snapshot: prepared before the stroke, every frame equals the cold render, and after the release it equals the committed document;'
        ' the next stroke goes into the same local adjustment', () async {
      const id = NodeId('l_new_h'), comp = NodeId('c_new_h'), snapId = NodeId('h_new');
      final snap = HistorySnapshot(
        label: 'new',
        at: DateTime.utc(2020, 1, 1),
        fromRevision: 0,
        develop: const DevelopParams(exposure: 1.2, saturation: -30),
      );
      final place = BrushStrokePlacement(
        local: id,
        labelKeys: const ['historyBrushTitle'],
        key: ('restore', snapId),
        apply: (d, s) {
          final next = d.snapshots.containsKey(snapId) ? d : d.withSnapshot(snapId, snap);
          if (next.localById(id) != null) {
            return next.updateLocal(
              id,
              (l) => l.updateComponent(comp, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
            );
          }
          return next.addLocal(
            LocalAdjustment(
              id: id,
              components: [BrushComponent(id: comp, strokes: [s])],
              effect: const HistoryRestoreEffect(snapId),
            ),
          );
        },
      );
      for (final fit in [false, true]) {
        final h = await harness();
        var doc = docR;
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = LiveBrushIntent(place);
        for (final (n, seed) in [(1, 78), (2, 79)]) {
          final where = 'fit=$fit, stroke $n';
          h.notifier.liveArm(intent);
          await h.quiet(what: 'selected');
          expect(h.notifier.debugLiveArmed, isTrue, reason: 'a session is prepared before the stroke as usual ($where)');
          expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: 'not ready ($where)');
          final traces = h.notifier.debugTraceFrames;
          final p = h.notifier.liveStart(intent);
          final s = walk(seed, fit ? 1.6 : zoom, id: 's_new$n');
          await paint(h, s, const [1, 6, 14], p, on: doc, where: 'creates a history restore ($where)', trace: true);
          expect(h.notifier.debugLiveSession, isNotNull, reason: 'a live session is open ($where)');
          expect(h.state.liveTraces, isEmpty, reason: 'the real result is shown while painting, not a trace ($where)');
          expect(h.notifier.debugTraceFrames, traces, reason: 'a ready stroke has no frame of trace ($where)');
          final fin = strokeCommitted(strokePrefix(s, 14));
          final committed = p.apply(doc, fin);
          expect(DocGraphBuilder.build(committed).nodes.whereType<HistoryApplyNode>(), hasLength(1));
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: 'commit');
          expect(identical(h.state.shownDoc, committed), isTrue);
          await h.expectLiveShows(committed, 'creates a history restore, after the release ($where)');
          doc = committed;
        }
        h.notifier.liveArm(null);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('a history restore without effect (its snapshot is not in the document): sessions open as usual, every frame equals the cold render, and after the release it equals the committed document', () async {
      final docH = withRestore('h_missing');
      expect(DocGraphBuilder.build(docH).nodes.whereType<HistoryApplyNode>(), isEmpty);
      for (final fit in [false, true]) {
        final where = 'fit=$fit';
        final h = await harness();
        h.setDoc(docH);
        final zoom = fit ? 1.0 : zoomFor(h, docH, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = LiveBrushIntent(placeInto(_local, _comp));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'selected');
        expect(h.notifier.debugLiveArmed, isTrue, reason: 'a session is prepared before the stroke as usual ($where)');
        final p = h.notifier.liveStart(intent);
        final s = walk(77, fit ? 1.6 : zoom, id: 's_hr');
        await paint(h, s, const [1, 6, 14], p, on: docH, where: 'history restore without effect ($where)', trace: true);
        expect(h.notifier.debugLiveSession, isNotNull, reason: 'a live session is open ($where)');
        expect(h.state.liveTraces, isEmpty, reason: 'the real result is shown while painting, not a trace ($where)');
        final fin = strokeCommitted(strokePrefix(s, 14));
        final committed = p.apply(docH, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: 'commit');
        expect(identical(h.state.shownDoc, committed), isTrue);
        await h.expectLiveShows(committed, 'history restore without effect, after the release ($where)');
        h.notifier.liveArm(null);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('spot heal shows only a trace, which stays from the pointer down until the picture with the source is on screen; when nothing is found (the stroke leaves the document), or after an undo or giving up, it goes away at once', () async {
      const tint = ui.Color(0x402196F3);
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = LiveBrushIntent(placeSpot(), traceColor: tint, traceOnly: true);
        EditDocument withOffset(EditDocument d, NodeId id) => d.replaceRetouchStroke(
          id,
          RetouchStroke(
            stroke: d.retouchStrokes.firstWhere((s) => s.id == id).stroke,
            toolId: 'spotHeal',
            toolVersion: 1,
            data: const SpotHealData(offset: Vec2(46, -31)),
          ),
        );

        // First stroke: a trace while painting and no session. After the release and the commit,
        // still without a source, the trace stays.
        var p = h.notifier.liveStart(intent);
        expect(h.notifier.debugLiveSession, isNull, reason: 'spot heal opens no live session (fit=$fit)');
        final s1 = walk(61, fit ? 1.6 : zoom, id: 's_spot1');
        await paint(h, s1, const [1, 6, 14], p, trace: true);
        expect(h.state.liveTraces, hasLength(1), reason: 'the trace of the stroke is on screen while painting (fit=$fit)');
        expect(h.state.liveTraces.single.color, tint);
        expect(h.notifier.debugLiveSession, isNull);
        final f1 = strokeCommitted(strokePrefix(s1, 14));
        final pending = p.apply(docR, f1);
        h.notifier.liveCommit(f1);
        h.setDoc(pending);
        await h.quiet(what: 'commit without a source');
        // The document has the stroke from the release on, and it is already the document on
        // screen. Rendering skips the stroke though, so the trace must stay.
        expect(identical(h.state.shownDoc, pending), isTrue);
        expect(h.state.liveTraces, hasLength(1), reason: 'the source is not found yet, so the trace stays (fit=$fit)');
        await h.expectShowsCurrent('a stroke without a source counts as absent (fit=$fit)');
        // Other edits during the search show up as usual, and the trace is still there.
        final graded = pending.copyWith(develop: pending.develop.copyWith(exposure: pending.develop.exposure + 0.3));
        h.setDoc(graded);
        await h.quiet(what: 'exposure changed during the search');
        expect(identical(h.state.shownDoc, graded), isTrue);
        expect(h.state.liveTraces, hasLength(1), reason: 'exposure changed, the trace is still there (fit=$fit)');
        await h.expectShowsCurrent('spot heal, exposure changed during the search (fit=$fit)');
        // The source is written back: the trace goes away in the state update that shows the
        // resolved result.
        final resolved = withOffset(graded, f1.id);
        h.setDoc(resolved);
        final sw = Stopwatch()..start();
        while (!identical(h.state.shownDoc, resolved) && sw.elapsedMilliseconds < 30000) {
          expect(h.state.liveTraces, hasLength(1), reason: 'the resolved result is not on screen yet, so the trace is still there (fit=$fit)');
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
        expect(h.state.liveTraces, isEmpty, reason: 'the resolved result is on screen, and the trace goes away in the same update (fit=$fit)');
        await h.quiet(what: 'source written back');
        await h.expectShowsCurrent('after the source is written back (fit=$fit)');

        // Second and third stroke in a row, each with its own trace. Nothing is found for the
        // second (removed from the document): its trace goes away at once, that of the third stays.
        p = h.notifier.liveStart(intent);
        final s2 = walk(62, fit ? 1.6 : zoom, id: 's_spot2');
        await paint(h, s2, const [1, 5, 11], p, trace: true);
        final f2 = strokeCommitted(strokePrefix(s2, 11));
        final d2 = p.apply(resolved, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        p = h.notifier.liveStart(intent);
        final s3 = walk(63, fit ? 1.6 : zoom, center: const Offset(0.4, 0.6), id: 's_spot3');
        await paint(h, s3, const [1, 5, 11], p, trace: true);
        final f3 = strokeCommitted(strokePrefix(s3, 11));
        final d3 = p.apply(d2, f3);
        h.notifier.liveCommit(f3);
        h.setDoc(d3);
        await h.quiet(what: 'both strokes committed');
        expect(h.state.liveTraces, hasLength(2), reason: 'each of the two strokes keeps its own trace (fit=$fit)');
        final d3b = d3.removeRetouchStrokesWhere((s) => s.id == f2.id);
        h.setDoc(d3b);
        await pumpFrame();
        expect(h.state.liveTraces, hasLength(1), reason: 'the stroke without a source left the document, so its trace goes away at once (fit=$fit)');
        // The third stroke is undone: its trace goes away at once.
        h.setDoc(resolved);
        await pumpFrame();
        expect(h.state.liveTraces, isEmpty, reason: 'undone: the trace goes away at once (fit=$fit)');
        await h.quiet(what: 'undo');
        await h.expectShowsCurrent('spot heal, after the undo (fit=$fit)');

        // Given up (unconfirmed stroke, pointer canceled).
        p = h.notifier.liveStart(intent);
        await paint(h, walk(64, fit ? 1.6 : zoom, id: 's_spot4'), const [1, 6], p, trace: true);
        expect(h.state.liveTraces, hasLength(1));
        h.notifier.liveCancel();
        expect(h.state.liveTraces, isEmpty, reason: 'given up: the trace goes away at once (fit=$fit)');
        // A stroke dropped because its search failed: the resolver asks to remove its trace.
        p = h.notifier.liveStart(intent);
        final s5 = walk(65, fit ? 1.6 : zoom, id: 's_spot5');
        await paint(h, s5, const [1, 6], p, trace: true);
        final f5 = strokeCommitted(strokePrefix(s5, 6));
        h.notifier.liveCommit(f5);
        h.setDoc(p.apply(resolved, f5));
        await h.quiet(what: 'commit of the fifth stroke');
        expect(h.state.liveTraces, hasLength(1));
        h.notifier.dropKeptTrace(f5.id);
        expect(h.state.liveTraces, isEmpty);
        await h.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('released before any real result: committed as usual, and the trace stays until the document on screen has the retouch stroke; it goes away at once when given up', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      for (final fit in [false, true]) {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        // Hold the preparation: the session is open and the canonical checkpoints are not in the
        // cache, which was cleared.
        var gate = Completer<void>();
        LiveSession.debugBeforePrepare = () => gate.future;
        h.container.read(renderCacheProvider).clear();
        // The trace of a retouch tool has its own color, given by the overlay (theme color at 25%),
        // both while painting and after the release.
        const tint = ui.Color(0x402196F3);
        final intent = LiveBrushIntent(placeClone(const Vec2(38, -22)), traceColor: tint);
        var p = h.notifier.liveStart(intent);
        final s1 = walk(52, fit ? 1.6 : zoom, id: 's_kept');
        await paint(h, s1, const [1, 6, 14], p, trace: true);
        expect(h.state.liveTraces, hasLength(1), reason: 'not ready: the trace of the stroke is on screen (fit=$fit)');
        expect(h.state.liveTraces.single.color, tint, reason: 'the color of the trace comes from the side of the placement (fit=$fit)');
        final f1 = strokeCommitted(strokePrefix(s1, 14));
        final d1 = p.apply(docR, f1);
        h.notifier.liveCommit(f1);
        expect(h.state.liveTraces, hasLength(1), reason: 'no real result at the release, so the trace stays (fit=$fit)');
        expect(h.state.liveTraces.single.color, tint);
        h.setDoc(d1);
        gate.complete();
        // Strokes are recognized by id, those in retouch layers included: the trace stays while the
        // document on screen lacks the stroke, and goes away in the state update that has it.
        final sw = Stopwatch()..start();
        while (!identical(h.state.shownDoc, d1) && sw.elapsedMilliseconds < 30000) {
          expect(h.state.liveTraces, hasLength(1), reason: 'the document on screen lacks the stroke, so the trace is still there (fit=$fit)');
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
        expect(h.state.liveTraces, isEmpty, reason: 'the document on screen has the stroke, and the trace goes away in the same update (fit=$fit)');
        await h.quiet(what: 'commit');
        await h.expectShowsCurrent('retouch released without a real result, after the commit (fit=$fit)');

        gate = Completer<void>();
        h.container.read(renderCacheProvider).clear();
        p = h.notifier.liveStart(intent);
        await paint(h, walk(53, fit ? 1.6 : zoom, id: 's_gone'), const [1, 6], p, trace: true);
        expect(h.state.liveTraces, hasLength(1));
        h.notifier.liveCancel();
        expect(h.state.liveTraces, isEmpty, reason: 'given up: the trace goes away at once (fit=$fit)');
        gate.complete();
        await h.quiet(what: 'discard');
        await h.expectShowsCurrent('retouch, after giving up (fit=$fit)');
        await h.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('full-size pixels attached while painting: the session opens again with pixels, every later frame equals the cold render, and it is promoted as usual', () async {
      final px = SourcePixels.copyOf(await pixelsOf(image), _w, _h);
      final level = await pyramidLevelFromPixels(await loadShaderRegistry(), px, 1);
      SourcePixels.attach(level, null);
      final h = await ViewportHarness.create(
        image: level,
        display: _display,
        idleEdge: 260,
        draggingEdge: 70,
        fullSource: false,
      );
      addTearDown(() async {
        await h.dispose();
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final d0 = sampleDocs(_w, _h)['crop']!.copyWith(develop: docR.develop, locals: docR.locals, retouch: docR.retouch, snapshots: docR.snapshots);
      h.setDoc(d0);
      h.view(1);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeClone(const Vec2(50, 35)));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p = h.notifier.liveStart(intent);
      final s = walk(71, 1.6);
      await paint(h, s, const [3, 12, 25], p, on: d0, where: 'retouch, before the pixels arrive');
      final first = h.notifier.debugLiveSession;
      expect(first, isNotNull);
      SourcePixels.attach(level, px);
      h.setFullSource(true);
      final unpromoted = LiveSession.debugUnpromoted;
      await paint(h, s, const [40, 60], p, on: d0, where: 'retouch, after the pixels arrive');
      expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: 'the pixels arrived: the old session was opened without them, so another one is opened');
      final fin = strokeCommitted(s);
      final committed = p.apply(d0, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      expect(LiveSession.debugUnpromoted, unpromoted, reason: 'the new session was opened with pixels, so it is promoted as usual');
      await h.expectShowsCurrent('retouch, pixels attached, after the commit');
    });

    test('released before the first frame (one click): when ready it is promoted as usual and no node runs; when not, the trace stays and it is committed as usual', () async {
      LiveSession.debugWaitForCoverage = false;
      // Ready.
      var h = await harness(attach: false);
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeClone(const Vec2(33, 27)));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      expect(h.notifier.debugLiveReady, isTrue);
      var p = h.notifier.liveStart(intent);
      var part = strokePrefix(walk(73, zoom, id: 's_tap2'), 2);
      feed(h, part);
      var fin = strokeCommitted(part);
      var d1 = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, isEmpty, reason: 'a ready stroke keeps no trace');
      final ex = h.notifier.debugExecutor!;
      h.setDoc(d1);
      await _until(() => h.notifier.debugLastPromotionMs != null);
      final runs = Map.of(ex.debugNodeRuns);
      await h.quiet(what: 'commit');
      expect(h.notifier.debugLastPromotionMs, isNotNull, reason: 'a ready stroke is promoted as usual');
      expect(ex.debugNodeRuns, runs, reason: 'after the promotion the committed document hits the cache completely');
      await h.expectLiveShows(d1, 'click when ready, after the commit');
      await h.dispose();

      // Not ready (the canonical checkpoints are not in the cache).
      h = await harness();
      h.setDoc(docR);
      h.view(zoom);
      await h.quiet(what: 'open');
      h.container.read(renderCacheProvider).clear();
      h.notifier.liveArm(null);
      await h.quiet(what: 'put away');
      final promoted = h.notifier.debugLastPromotionMs;
      p = h.notifier.liveStart(intent);
      part = strokePrefix(walk(74, zoom, id: 's_tap3'), 2);
      feed(h, part);
      fin = strokeCommitted(part);
      d1 = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, hasLength(1), reason: 'the trace of the stroke is on screen from the release on');
      h.setDoc(d1);
      await h.quiet(what: 'commit');
      expect(h.notifier.debugLastPromotionMs, promoted, reason: 'a stroke that was not ready is not promoted');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('click when not ready, after the commit');
    }, timeout: const Timeout(Duration(minutes: 3)));

    // ---- Heal: the result does not update every frame. The trace comes first at the pointer down. Each time the session has computed the whole stroke so far, the picture changes to that result (equal to the cold render of that prefix) and the trace shows only what was added since. At the release the session computes a last time and is promoted; meanwhile the picture shows the last result plus the trace of its end. ----
    const tint = ui.Color(0x402196F3);
    LiveBrushIntent healIntent(Vec2 offset) =>
        LiveBrushIntent(placeHeal(offset), lags: true, retouchReach: 24, traceColor: tint);

    /// Holds every update after its patches are computed and before it gives images
    /// ([LiveSession.debugBeforeRender]). Returns the gate of each update.
    List<Completer<void>> gateUpdates() {
      final gates = <Completer<void>>[];
      LiveSession.debugBeforeRender = () {
        final c = Completer<void>();
        gates.add(c);
        return c.future;
      };
      addTearDown(() {
        LiveSession.debugBeforeRender = null;
        for (final c in gates) {
          if (!c.isCompleted) c.complete();
        }
      });
      return gates;
    }

    Future<void> pumpUntil(bool Function() ok, String what) async {
      final sw = Stopwatch()..start();
      while (!ok()) {
        if (sw.elapsedMilliseconds > 30000) fail('not reached within 30 s: $what');
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    }

    for (final fit in [false, true]) {
      test('heal: prepared in advance; the trace comes first, each finished result replaces the picture (equal to the cold render of that prefix), and the trace shows only what was added since;'
          ' released once it caught up, no node runs and the next stroke is ready at once (fit=$fit)', () async {
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = healIntent(const Vec2(40, -25));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        expect(h.notifier.debugLiveReady, isTrue, reason: 'the canonical checkpoints, the ring of the membrane included, are prepared when idle');
        final armed = h.notifier.debugLiveSession!;
        expect(armed.lags, isTrue);
        expect(armed.debugCanonPinned, isTrue);
        final p = h.notifier.liveStart(intent);
        expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: 'the pointer down must not open the session again');
        final s = walk(81, fit ? 1.6 : zoom);
        bool real() => fit ? h.state.liveBase != null : h.state.liveTiles.isNotEmpty;

        final gates = gateUpdates();
        // Before the first result the whole stroke is a trace, also with a ready session, since the
        // first result takes tens of milliseconds or more.
        feed(h, strokePrefix(s, 3));
        await pumpUntil(() => gates.length == 1, 'first update starts');
        expect(h.state.liveTraces, hasLength(1));
        expect(h.state.liveTraces.single.from, 0);
        expect(h.state.liveTraces.single.color, tint);
        expect(real(), isFalse);
        // New points arrive while it computes: the trace grows without waiting for it.
        feed(h, strokePrefix(s, 9));
        await pumpFrame();
        expect(h.state.liveTraces.single.points, hasLength(9));
        expect(h.state.liveTraces.single.from, 0);
        // The first one is done: its result (3 points) is on screen, and in the same state update
        // only the trace after it remains, starting at the last point of the result.
        gates[0].complete();
        await pumpUntil(() => gates.length == 2, 'second update starts');
        expect(real(), isTrue);
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 3)), 'heal, first result (fit=$fit)');
        expect(h.state.liveTraces.single.from, 2);
        expect(h.state.liveTraces.single.points, hasLength(9));
        // The second one computes the latest points (9) instead of one after another.
        feed(h, strokePrefix(s, 14));
        await pumpFrame();
        expect(h.state.liveTraces.single.from, 2);
        expect(h.state.liveTraces.single.points, hasLength(14));
        gates[1].complete();
        await pumpUntil(() => gates.length == 3, 'third update starts');
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 9)), 'heal, second result (fit=$fit)');
        expect(h.state.liveTraces.single.from, 8);
        LiveSession.debugBeforeRender = null;
        gates[2].complete();
        await h.liveFrame();
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 14)), 'heal, third result (fit=$fit)');
        expect(h.state.liveTraces, isEmpty, reason: 'the result has caught up to the last point, so there is no trace');
        expect(armed.debugHealUpdates, 3, reason: 'three updates, each computing the whole stroke again');

        // Every later update equals the cold render of that prefix.
        await paint(h, s, const [23, 37, 60], p, on: docR, where: 'heal (fit=$fit)', trace: true);
        expect(h.state.liveTraces, isEmpty);
        expect(armed.debugFullTargets, 0);

        final ex = h.notifier.debugExecutor!;
        final runs = Map.of(ex.debugNodeRuns);
        final patches = ex.debugPatchesComputed, membranes = ex.debugMembranesComputed, live = ex.debugLiveMembranes;
        final fin = strokeCommitted(s);
        final committed = p.apply(docR, fin);
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, isEmpty, reason: 'the result has caught up at the release, so the real result is on screen');
        h.setDoc(committed);
        await h.quiet(what: 'commit');
        expect(real(), isFalse);
        fit ? await h.expectShowsCurrent('heal, after the commit (fit)') : await h.expectLiveShows(committed, 'heal, after the commit');
        expect(ex.debugNodeRuns, runs, reason: 'the committed picture and the next session must hit the cache completely (fit=$fit)');
        expect(ex.debugPatchesComputed, patches, reason: 'the patch was stored at the release under the key of the committed document');
        expect(ex.debugMembranesComputed, membranes, reason: 'so was the membrane');
        expect(ex.debugLiveMembranes, live, reason: 'the result has caught up at the release, so it is not computed again');
        expect(h.notifier.debugLiveReady, isTrue, reason: 'prepared again for the new document after the commit');
        // Adjustments change afterwards: patch and membrane of the stroke are in the cache and are
        // not computed again.
        h.setDoc(committed.copyWith(develop: committed.develop.copyWith(exposure: committed.develop.exposure + 0.2)));
        await h.quiet(what: 'adjustments changed');
        expect(ex.debugPatchesComputed, patches, reason: 'a change of the adjustments must not compute the heal patch again (fit=$fit)');
        expect(ex.debugMembranesComputed, membranes);
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('heal, released before the result has caught up: the picture keeps the last result plus the trace of its end, the session computes a last time and is promoted,'
          ' and the trace goes away in the update that shows the promoted images; neither the commit nor the next stroke removes it earlier (fit=$fit)', () async {
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = healIntent(const Vec2(-30, 35));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        final p = h.notifier.liveStart(intent);
        final s = walk(82, fit ? 1.6 : zoom, id: 's_behind');
        await paint(h, s, const [6], p, on: docR, where: 'heal, result behind (fit=$fit)', trace: true);
        final gates = gateUpdates();
        feed(h, strokePrefix(s, 30));
        await pumpUntil(() => gates.length == 1, 'second update starts');
        feed(h, strokePrefix(s, 60));
        await pumpFrame();
        expect(h.state.liveTraces.single.from, 5);
        // Release while the second update is still computing.
        final promoted = h.notifier.debugLastPromotionMs;
        final fin = strokeCommitted(s);
        final committed = p.apply(docR, fin);
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, hasLength(1), reason: 'the trace of the end stays');
        expect(h.state.liveTraces.single.from, 5);
        expect(h.state.liveTraces.single.points, hasLength(60));
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 6)), 'heal, at the moment of the release (fit=$fit)');
        h.setDoc(committed);
        await pumpFrame();
        expect(h.state.liveTraces, hasLength(1), reason: 'the commit to the document does not remove it');
        // The next stroke starts while the previous one is being promoted: the trace of the
        // previous one is still there, next to its own.
        final p2 = h.notifier.liveStart(intent);
        final s2 = walk(83, fit ? 1.6 : zoom, id: 's_next');
        feed(h, strokePrefix(s2, 4));
        await pumpFrame();
        expect(h.state.liveTraces, hasLength(2));
        // Let everything through: the running update, the last one added at the release, and those
        // of the next stroke.
        LiveSession.debugBeforeRender = null;
        var without = 0;
        final sw = Stopwatch()..start();
        bool has(EditDocument? d) => d != null && d.retouchStrokes.any((r) => r.id == fin.id);
        while (h.notifier.debugLastPromotionMs == promoted && sw.elapsedMilliseconds < 30000) {
          for (final c in gates) {
            if (!c.isCompleted) c.complete();
          }
          // Until the promoted images appear, something of the previous stroke is always on screen
          // (result plus trace of its end).
          if (!h.state.liveTraces.any((t) => t.points.length == 60) && !has(h.state.shownDoc)) without++;
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        expect(h.notifier.debugLastPromotionMs, isNot(promoted), reason: 'a stroke whose result does not update every frame is promoted as usual at the release (fit=$fit)');
        expect(without, 0, reason: 'the trace of the previous stroke must not go away before the promoted images appear (fit=$fit)');
        expect(h.state.liveTraces.where((t) => t.points.length == 60), isEmpty, reason: 'removed in the update that shows the promoted images');
        // Finish the next stroke.
        await paint(h, s2, const [20, 60], p2, on: committed, where: 'heal, next stroke (fit=$fit)', trace: true);
        final fin2 = strokeCommitted(s2);
        final d2 = p2.apply(committed, fin2);
        h.notifier.liveCommit(fin2);
        h.setDoc(d2);
        await h.quiet(what: 'commit of the second heal stroke');
        expect(h.state.liveTraces, isEmpty);
        fit ? await h.expectShowsCurrent('heal, after two strokes (fit)') : await h.expectLiveShows(d2, 'heal, after two strokes');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('heal, several moments of the release: before the first frame (session ready: promoted, and the trace stays until the promoted images appear), during the preparation'
          ' (the trace stays, and it is committed as usual without a promotion), and a single click (fit=$fit)', () async {
        LiveSession.debugWaitForCoverage = false;
        addTearDown(() => LiveSession.debugBeforePrepare = null);
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = healIntent(const Vec2(36, 22));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        expect(h.notifier.debugLiveReady, isTrue);
        // Released before the first frame with a ready session: it is promoted, and the trace of
        // the whole stroke is on screen meanwhile.
        var p = h.notifier.liveStart(intent);
        var part = strokePrefix(walk(84, fit ? 1.6 : zoom, id: 's_h_tap'), 1);
        feed(h, part);
        var fin = strokeCommitted(part);
        var d1 = p.apply(docR, fin);
        var promoted = h.notifier.debugLastPromotionMs;
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, hasLength(1), reason: 'the trace of the stroke is on screen from the release on (fit=$fit)');
        h.setDoc(d1);
        await h.quiet(what: 'one click');
        expect(h.notifier.debugLastPromotionMs, isNot(promoted), reason: 'ready session: promoted as usual (fit=$fit)');
        expect(h.state.liveTraces, isEmpty);
        fit ? await h.expectShowsCurrent('heal, one click (fit)') : await h.expectLiveShows(d1, 'heal, one click');

        // Released during the preparation: the trace stays and it is committed as usual, without
        // preparing during the promotion. The prepared session is dropped and the cache cleared
        // first, so that this stroke opens one at the pointer down, without canonical checkpoints
        // in the cache and with the preparation held.
        h.notifier.liveArm(null);
        await h.quiet(what: 'put away');
        var gate = Completer<void>();
        LiveSession.debugBeforePrepare = () => gate.future;
        h.container.read(renderCacheProvider).clear();
        p = h.notifier.liveStart(intent);
        final s = walk(85, fit ? 1.6 : zoom, id: 's_h_prep');
        await paint(h, s, const [1, 8, 20], p, trace: true);
        expect(h.state.liveTraces, hasLength(1), reason: 'not ready: trace of the whole stroke (fit=$fit)');
        expect(h.state.liveTraces.single.from, 0);
        fin = strokeCommitted(strokePrefix(s, 20));
        final d2 = p.apply(d1, fin);
        promoted = h.notifier.debugLastPromotionMs;
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, hasLength(1));
        h.setDoc(d2);
        gate.complete();
        final sw = Stopwatch()..start();
        while (!identical(h.state.shownDoc, d2) && sw.elapsedMilliseconds < 30000) {
          expect(h.state.liveTraces, hasLength(1), reason: 'the document on screen lacks the stroke, so the trace is still there (fit=$fit)');
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
        expect(h.state.liveTraces, isEmpty);
        await h.quiet(what: 'released during the preparation');
        expect(h.notifier.debugLastPromotionMs, promoted, reason: 'a stroke that was not ready is not promoted (fit=$fit)');
        fit ? await h.expectShowsCurrent('heal, released during the preparation (fit)') : await h.expectLiveShows(d2, 'heal, released during the preparation');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('heal, given up or pointer canceled during a computation: the picture returns to before the stroke, and nothing was added to the cache; undone right after the commit: nothing is left'
          ' (fit=$fit)', () async {
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = healIntent(const Vec2(28, -40));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        final cache = h.container.read(renderCacheProvider);
        final entries = cache.length;
        final gates = gateUpdates();
        h.notifier.liveStart(intent);
        final s = walk(86, fit ? 1.6 : zoom, id: 's_h_gone');
        feed(h, strokePrefix(s, 12));
        await pumpUntil(() => gates.length == 1, 'first update starts');
        expect(h.state.liveTraces, hasLength(1));
        // Given up when membrane and patch are computed and the images come next.
        h.notifier.liveCancel();
        expect(h.state.liveTraces, isEmpty, reason: 'given up: the trace goes away at once (heal, fit=$fit)');
        gates[0].complete();
        LiveSession.debugBeforeRender = null;
        await h.quiet(what: 'discard');
        expect(h.state.liveTiles, isEmpty);
        expect(h.state.liveBase, isNull);
        expect(cache.length, entries, reason: 'a stroke that was given up puts nothing in the cache (fit=$fit)');
        fit ? await h.expectShowsCurrent('heal, after giving up (fit)') : await h.expectLiveShows(docR, 'heal, after giving up');

        // Undone right after the commit, with both document changes seen by the preview area.
        final p = h.notifier.liveStart(intent);
        final s2 = walk(87, fit ? 1.6 : zoom, id: 's_h_undo');
        await paint(h, s2, const [5, 30], p, on: docR, where: 'heal, undone after the commit (fit=$fit)', trace: true);
        final fin = strokeCommitted(strokePrefix(s2, 30));
        h.notifier.liveCommit(fin);
        h.setDoc(p.apply(docR, fin));
        await pumpFrame();
        h.setDoc(docR);
        await h.quiet(what: 'undo');
        expect(h.state.liveTraces, isEmpty);
        expect(h.state.liveTiles, isEmpty);
        fit ? await h.expectShowsCurrent('heal, after the undo (fit)') : await h.expectLiveShows(docR, 'heal, after the undo');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    for (final fails in [false, true]) {
      test('heal, a smoothed stroke (points from the sampler): released after a first result, the added points come right before the commit, and the trace that stays reaches the pointer'
          '${fails ? '; so does the trace of the whole stroke shown when the promotion fails' : ''}', () async {
        final h = await harness();
        h.setDoc(docR);
        final zoom = zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = healIntent(const Vec2(-30, 35));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        final p = h.notifier.liveStart(intent);
        final path = walk(88, zoom, id: 's_h_smooth');
        final k = _w / _display.width;
        final sampler = StrokeInputSampler(
          toCanonical: (d) => Vec2(d.dx * k, d.dy * k),
          smoother: StrokeSmoother.of(0.5, zoom),
        );
        void hand() => h.notifier.liveUpdate(
          path.copyWith(points: sampler.points),
          display: sampler.displayOffsets,
          displayWidth: 2 * path.radius / k,
        );
        late Offset at;
        void move(int i) {
          at = Offset(path.points[i].x / k, path.points[i].y / k);
          final t = Duration(milliseconds: 1000 + 8 * i);
          const pen = PointerDeviceKind.stylus;
          sampler.add(
            i == 0
                ? PointerDownEvent(kind: pen, position: at, timeStamp: t, pressure: 0.5, pressureMin: 0, pressureMax: 1)
                : PointerMoveEvent(kind: pen, position: at, timeStamp: t, pressure: 0.5, pressureMin: 0, pressureMax: 1),
          );
          hand();
        }

        for (var i = 0; i < 6; i++) {
          move(i);
        }
        await h.liveFrame();
        await h.expectLiveShows(p.apply(docR, path.copyWith(points: sampler.points)), 'heal, smoothed, first 6 points');
        final gates = gateUpdates();
        for (var i = 6; i < 30; i++) {
          move(i);
        }
        await pumpUntil(() => gates.isNotEmpty, 'second update starts');
        expect((h.state.liveTraces.single.points.last - at).distance, greaterThan(1 / zoom), reason: 'reaches the tip while painting');

        // Release: add a point, pass it on and commit, without a frame in between.
        expect(sampler.finish(const Duration(milliseconds: 1500)), isTrue);
        hand();
        final fin = path.copyWith(points: sampler.toStrokePoints());
        final committed = p.apply(docR, fin);
        final promoted = h.notifier.debugLastPromotionMs;
        h.notifier.liveCommit(fin);
        final kept = h.state.liveTraces.single;
        expect(kept.from, 5);
        expect(kept.points, hasLength(31));
        expect(kept.points.last, offsetMoreOrLessEquals(at, epsilon: 1e-4));
        if (fails) {
          LiveSession.debugBeforeRender = () async => throw StateError('test: the promotion fails');
          for (final c in gates) {
            if (!c.isCompleted) c.complete();
          }
          await pumpUntil(() => h.state.liveTraces.any((t) => t.from == 0), 'replaced by the trace of the whole stroke');
          expect(h.state.liveTraces.single.points, hasLength(31));
          expect(h.state.liveTraces.single.points.last, offsetMoreOrLessEquals(at, epsilon: 1e-4));
          expect(h.notifier.debugLastPromotionMs, promoted);
          LiveSession.debugBeforeRender = null;
          h.setDoc(committed);
        } else {
          h.setDoc(committed);
          LiveSession.debugBeforeRender = null;
          for (final c in gates) {
            if (!c.isCompleted) c.complete();
          }
          await pumpUntil(() => h.notifier.debugLastPromotionMs != promoted, 'promoted as usual');
        }
        await h.quiet(what: 'commit');
        expect(h.state.liveTraces, isEmpty);
        await h.expectLiveShows(committed, 'heal, smoothed, after the commit');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('heal, the viewport changes while painting (panned, or zoomed out to only the base layer): goes on with the new targets once it settles, starting with a trace of the whole stroke', () async {
      final h = await harness();
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final p = h.notifier.liveStart(healIntent(const Vec2(45, 30)));
      const wide = ui.Rect.fromLTRB(_w * 0.3, _h * 0.3, _w * 0.8, _h * 0.7);
      final s = walkStroke(88, const Vec2(_w * 0.5, _h * 0.5), within: wide, radius: 7, step: 5, points: 70);
      await paint(h, s, const [1, 12, 30], p, on: docR, where: 'heal, before the viewport change', trace: true);
      final first = h.notifier.debugLiveSession;
      h.view(zoom, const Offset(0.62, 0.55));
      expect(await _until(() => !identical(h.notifier.debugLiveSession, first) && h.notifier.debugLiveSession != null), isTrue);
      await h.quiet(what: 'pan', stroking: true);
      await h.liveFrame();
      await h.expectLiveShows(p.apply(docR, strokePrefix(s, 30)), 'heal, after the pan');
      expect(h.state.liveTraces, isEmpty, reason: 'the result of the new session has caught up, so there is no trace');
      await paint(h, s, const [41, 52], p, on: docR, where: 'heal, after the pan', trace: true);
      h.view(1);
      final second = h.notifier.debugLiveSession;
      expect(await _until(() => !identical(h.notifier.debugLiveSession, second) && h.notifier.debugLiveSession != null), isTrue);
      await h.liveFrame();
      expect(await _until(() => h.state.liveBase != null), isTrue);
      await paint(h, s, const [61, 70], p, trace: true);
      final part = p.apply(docR, strokePrefix(s, 70));
      final baseLod = h.notifier.baseLodFor(docR, dragging: false);
      expect(
        ViewportHarness.samePixels(await pixelsOf(h.state.liveBase!), await h.coldWhole(part, baseLod)),
        isTrue,
        reason: 'heal: the live base layer differs from the cold render after zooming out',
      );
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(docR, fin));
      await h.quiet(what: 'commit');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('heal, viewport change, after the commit');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('heal, full-size pixels attached while painting: the session opens again with pixels, every later update equals the cold render, and it is promoted as usual', () async {
      final px = SourcePixels.copyOf(await pixelsOf(image), _w, _h);
      final level = await pyramidLevelFromPixels(await loadShaderRegistry(), px, 1);
      SourcePixels.attach(level, null);
      final h = await ViewportHarness.create(
        image: level,
        display: _display,
        idleEdge: 260,
        draggingEdge: 70,
        fullSource: false,
      );
      addTearDown(() async {
        await h.dispose();
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final d0 = sampleDocs(_w, _h)['crop']!.copyWith(develop: docR.develop, locals: docR.locals, retouch: docR.retouch, snapshots: docR.snapshots);
      h.setDoc(d0);
      h.view(1);
      await h.quiet(what: 'open');
      final intent = healIntent(const Vec2(50, 35));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p = h.notifier.liveStart(intent);
      final s = walk(89, 1.6);
      await paint(h, s, const [3, 12, 25], p, on: d0, where: 'heal, before the pixels arrive', trace: true);
      final first = h.notifier.debugLiveSession;
      expect(first, isNotNull);
      SourcePixels.attach(level, px);
      h.setFullSource(true);
      final unpromoted = LiveSession.debugUnpromoted;
      await paint(h, s, const [40, 60], p, on: d0, where: 'heal, after the pixels arrive', trace: true);
      expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: 'the pixels arrived: the old session was opened without them, so another one is opened');
      final fin = strokeCommitted(s);
      final committed = p.apply(d0, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      expect(LiveSession.debugUnpromoted, unpromoted, reason: 'the new session was opened with pixels, so it is promoted as usual');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('heal, pixels attached, after the commit');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('retouch layer switched off: the stroke does not affect the picture, there is no live image, and the picture is unchanged after the commit', () async {
      final hidden = docR.copyWith(
        retouch: RetouchStack(layers: [for (final l in docR.retouch.layers) l.copyWith(enabled: false)]),
      );
      final h = await harness();
      h.setDoc(hidden);
      final zoom = zoomFor(h, hidden, 0);
      h.view(zoom);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeClone(const Vec2(40, 10)));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p = h.notifier.liveStart(intent);
      final s = walk(75, zoom);
      await paint(h, s, const [1, 20, 60], p);
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull);
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(hidden, fin));
      await h.quiet(what: 'commit');
      await h.expectShowsCurrent('retouch layer off, after the commit');
    });
  });

  test('photo change while painting or during the promotion: the live picture goes away, the scheduler has no tasks, painting works afterwards, and nothing leaks', () async {
    addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
    // Run once first, so that what the process shares and never frees does not count as a leak.
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(doc);
    warm.view(2);
    await warm.quiet(what: 'warm-up');
    await warm.dispose();

    final live = LiveImages();
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns, sessions0 = DocRenderExecutor.debugLiveSessions;
    for (final ending in ['painting', 'promoting']) {
      for (final fit in [false, true]) {
        final where = '$ending (fit=$fit)';
        final h = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
        await h.container.read(activeFilePathProvider.notifier).set('a.jpg');
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        final intent = LiveBrushIntent(placeInto(_local, _comp));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        final p = h.notifier.liveStart(intent);
        final s = walk(76, fit ? 1.6 : zoom, id: 's_switch');
        await paint(h, s, const [1, 20, 50], p);
        expect(fit ? h.state.liveBase != null : h.state.liveTiles.isNotEmpty, isTrue, reason: where);
        var now = doc;
        final gate = Completer<void>();
        if (ending == 'promoting') {
          ViewportRenderNotifier.debugBeforePromote = () => gate.future;
          final fin = strokeCommitted(strokePrefix(s, 50));
          now = p.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(now);
          await pumpFrame();
          expect(
            fit ? h.state.liveBase != null : h.state.liveTiles.isNotEmpty,
            isTrue,
            reason: '$where: the stroke is still on screen during the promotion',
          );
        }
        // Change the photo. The source and the document of this harness stay the same, so this
        // checks only that `_liveReset` cleans up.
        await h.container.read(activeFilePathProvider.notifier).set('b.jpg');
        await pumpFrame();
        expect(h.state.liveTiles, isEmpty, reason: '$where: live tiles of the previous photo remain after the photo change');
        expect(h.state.liveBase, isNull, reason: '$where: the live base layer of the previous photo remains after the photo change');
        if (ending == 'promoting') {
          gate.complete();
          ViewportRenderNotifier.debugBeforePromote = null;
        }
        // In the app the source and the document of the new photo trigger a redraw. They do not
        // change in this harness, so attach the base layer again and change the adjustments a
        // little.
        h.notifier
          ..detachBase()
          ..attachBase();
        now = now.copyWith(develop: now.develop.copyWith(exposure: now.develop.exposure + 0.05));
        h.setDoc(now);
        await h.quiet(what: 'after the photo change, $where');
        expect(h.state.liveTiles, isEmpty, reason: '$where: the promotion of the previous photo must not reach the screen');
        expect(h.state.liveBase, isNull, reason: '$where: the promotion of the previous photo must not reach the screen');
        await h.expectShowsCurrent('picture after the photo change, $where');
        // Paint a stroke as usual afterwards.
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare a session again');
        final p2 = h.notifier.liveStart(intent);
        final s2 = walk(77, fit ? 1.6 : zoom, id: 's_after');
        await paint(h, s2, const [30], p2, on: now, where: 'painting after the photo change, $where');
        h.notifier.liveCancel();
        await h.quiet(what: 'wind up');
        final scheduler = h.scheduler;
        final cache = h.container.read(renderCacheProvider);
        await h.dispose();
        for (var i = 0; i < 2000 && DocRenderExecutor.debugLiveRuns != runs0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(DocRenderExecutor.debugLiveRuns, runs0, reason: '$where: there are unfinished renders');
        cache.clear();
        expect(DocRenderExecutor.debugLiveSessions, sessions0, reason: '$where: there are unfinished sessions');
        expect(scheduler.debugActiveTasks, 0, reason: '$where: the scheduler still has tasks');
        for (var i = 0; i < 3; i++) {
          await pumpFrame();
        }
        for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await live.settle();
        expect(live.count, 0, reason: '$where: ${live.count} image handles were not released ${live.describe()}');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  // ---- Mask hint, rendered by the viewport. While painting, the targets of the mask session are the visible tiles, or the whole image at fit. ----
  group('mask hint', () {
    for (final fit in [false, true]) {
      test('every frame equals the cold render of maskView for the document with the prefix; promoted at the release, and no node runs after the commit (fit=$fit)', () async {
        // When zoomed in, detach the base layer. Covered by tiles, it and the whole mask hint are
        // redrawn when idle, a render of another level, and only those of the tiles are counted
        // here.
        final h = await harness(attach: fit);
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        h.notifier.showMask(_local);
        await h.quiet(what: 'open');
        await h.expectMaskShows(doc, _local, 'mask hint before the stroke (fit=$fit)');
        if (!fit) expect(h.state.maskTiles, isNotEmpty, reason: 'the mask hint comes in tiles when zoomed in');
        final p = placeInto(_local, _comp);
        final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        h.notifier.liveStart(intent);
        final s = walk(41, fit ? 1.6 : zoom, id: 's_mask1');
        for (final n in frames) {
          final part = strokePrefix(s, n);
          h.notifier.liveUpdate(part);
          await h.liveFrame();
          await h.expectMaskShows(p.apply(doc, part), _local, 'mask hint, first $n points (fit=$fit)');
        }
        final ex = h.notifier.debugExecutor!;
        final runs = Map.of(ex.debugNodeRuns);
        final fin = strokeCommitted(s);
        final committed = p.apply(doc, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: 'commit');
        fit ? await h.expectShowsCurrent('mask session, after the commit (fit=$fit)') : await h.expectLiveShows(committed, 'mask session, after the commit');
        await h.expectMaskShows(committed, _local, 'mask session, after the commit (fit=$fit)');
        expect(h.state.liveMaskTiles, isEmpty);
        expect(h.state.liveMask, isNull);
        expect(ex.debugNodeRuns, runs, reason: 'the committed effect and mask hint must hit the cache completely (fit=$fit)');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('released after one click, or given up (also by a canceled pointer): the mask hint equals the cold render (fit=$fit)', () async {
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        h.notifier.showMask(_local);
        final p = placeInto(_local, _comp);
        final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: 'prepare the session');
        // A click: one point.
        h.notifier.liveStart(intent);
        final dot = strokePrefix(walk(42, fit ? 1.6 : zoom, id: 's_dot'), 1);
        h.notifier.liveUpdate(dot);
        await h.liveFrame();
        await h.expectMaskShows(p.apply(doc, dot), _local, 'mask hint of a click (fit=$fit)');
        final fin = strokeCommitted(dot);
        final committed = p.apply(doc, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: 'commit');
        await h.expectMaskShows(committed, _local, 'mask hint after the release of a click (fit=$fit)');
        // Given up: back to the images before the stroke.
        h.notifier.liveStart(intent);
        final s = walk(43, fit ? 1.6 : zoom, id: 's_gone');
        for (final n in const [3, 20]) {
          h.notifier.liveUpdate(strokePrefix(s, n));
          await h.liveFrame();
        }
        await h.expectMaskShows(p.apply(committed, strokePrefix(s, 20)), _local, 'mask hint before giving up (fit=$fit)');
        h.notifier.liveCancel();
        await pumpFrame();
        await h.expectMaskShows(committed, _local, 'mask hint right after giving up (fit=$fit)');
        await h.quiet(what: 'discard');
        await h.expectMaskShows(committed, _local, 'mask hint after giving up (fit=$fit)');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('the viewport changes while painting (pan, zoom): another session opens with the new targets, every later frame equals the cold render, and the release works as usual', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      final p = placeInto(_local, _comp);
      final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      h.notifier.liveStart(intent);
      final s = walk(44, zoom, id: 's_move');
      for (final n in const [5, 20]) {
        h.notifier.liveUpdate(strokePrefix(s, n));
        await h.liveFrame();
      }
      // Pan a little, then zoom to a coarser level: once the viewport settles, a session opens for
      // the new targets and catches up with the whole stroke so far.
      for (final (z, c) in [(zoom, const Offset(0.55, 0.52)), (zoomFor(h, doc, 1), const Offset(0.5, 0.5))]) {
        h.view(z, c);
        await h.quiet(what: 'viewport changed', stroking: true);
        for (final n in const [30, 45]) {
          final part = strokePrefix(s, n);
          h.notifier.liveUpdate(part);
          await h.liveFrame();
          await h.expectMaskShows(p.apply(doc, part), _local, 'mask hint after the viewport change, first $n points (zoom $z)');
        }
      }
      final fin = strokeCommitted(strokePrefix(s, 45));
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: 'commit');
      await h.expectMaskShows(committed, _local, 'mask hint after the viewport change and the commit');
    }, timeout: const Timeout(Duration(minutes: 3)));

    /// Two centers close to each other that show the same tiles in a different order of distance.
    (Offset, Offset) nearby(ViewportHarness h, double zoom) {
      final seen = <(Offset, List<TileId>)>[];
      for (var dy = -0.06; dy <= 0.061; dy += 0.02) {
        for (var dx = -0.06; dx <= 0.061; dx += 0.02) {
          final at = Offset(0.5 + dx, 0.5 + dy);
          h.view(zoom, at);
          final tiles = h.notifier.debugVisibleTiles;
          for (final (other, before) in seen) {
            if (setEquals(tiles.toSet(), before.toSet()) && !listEquals(tiles, before)) return (other, at);
          }
          seen.add((at, tiles));
        }
      }
      fail('no such pair of centers was found');
    }

    for (final mask in [false, true]) {
      for (final painting in [false, true]) {
        test('a small pan ${painting ? 'while painting' : 'when ready'} that keeps the visible tiles: the session stays and its checkpoints are kept; it opens again only when they change'
            ' (${mask ? 'with' : 'without'} mask hint)', () async {
          final h = await harness();
          h.setDoc(doc);
          final zoom = zoomFor(h, doc, 0);
          final (from, to) = nearby(h, zoom);
          h.view(zoom, from);
          final tiles = h.notifier.debugVisibleTiles;
          if (mask) h.notifier.showMask(_local);
          h.container.read(selectedLocalIdProvider.notifier).set(_local);
          final p = placeInto(_local, _comp);
          final intent = LiveBrushIntent(p, mask: mask ? const LiveMaskTarget(_local) : null);
          await h.quiet(what: 'open');
          h.notifier.liveArm(intent);
          await h.quiet(what: 'prepare the session');
          expect(h.notifier.debugLiveReady, isTrue);
          final session = h.notifier.debugLiveSession, maskSession = h.notifier.debugLiveMaskSession;
          expect(session, isNotNull);
          expect(maskSession != null, mask);
          final cache = h.container.read(renderCacheProvider);
          final held = cache.debugHeldEntries;
          expect(held, isNotEmpty);

          final s = walk(46, zoom, id: 's_near');
          Future<void> shows(EditDocument d, String where) async {
            await h.expectLiveShows(d, 'small pan, $where');
            if (mask) await h.expectMaskShows(d, _local, 'small pan, $where');
          }

          // Whether a trace of the whole stroke, starting at its first point, has appeared.
          var whole = 0;
          final sub = h.container.listen(viewportRenderProvider, (_, v) {
            if (v.liveTraces.any((t) => t.from == 0)) whole++;
          });
          addTearDown(sub.close);
          if (painting) {
            h.notifier.liveStart(intent);
            await paint(h, s, const [1, 20], p, trace: true);
          }

          h.view(zoom, to);
          expect(h.notifier.debugVisibleTiles.toSet(), tiles.toSet(), reason: 'the same tiles are visible');
          expect(h.notifier.debugVisibleTiles, isNot(tiles), reason: 'their order of distance changed');
          await h.quiet(what: 'small pan', stroking: painting);
          expect(identical(h.notifier.debugLiveSession, session), isTrue, reason: 'the session is not opened again');
          expect(identical(h.notifier.debugLiveMaskSession, maskSession), isTrue, reason: 'neither is the one of the mask');
          expect(cache.debugHeldEntries, held, reason: 'the checkpoints are still kept');

          if (!painting) {
            expect(h.notifier.debugLiveReady, isTrue);
            h.notifier.liveStart(intent);
            await paint(h, s, const [1], p, trace: true);
            expect(h.notifier.debugLiveShownPoints, 1, reason: 'the first frame is the real result');
          }
          for (final n in const [30, 45]) {
            await paint(h, s, [n], p, trace: true);
            await shows(p.apply(doc, strokePrefix(s, n)), 'first $n points');
          }
          expect(whole, 0, reason: 'did not go back to a trace of the whole stroke');
          final fin = strokeCommitted(strokePrefix(s, 45));
          final committed = p.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: 'commit');
          await shows(committed, 'after the commit');

          final next = h.notifier.debugLiveSession;
          h.view(zoom, const Offset(0.75, 0.5));
          expect(h.notifier.debugVisibleTiles.toSet(), isNot(tiles.toSet()));
          await h.quiet(what: 'panned elsewhere');
          expect(h.notifier.debugLiveSession, isNotNull);
          expect(identical(h.notifier.debugLiveSession, next), isFalse, reason: 'the visible tiles changed, so it opens again');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    for (final fit in [false, true]) {
      for (final neutral in [false, true]) {
        test('the stroke with which a preset brush creates a local adjustment (${neutral ? 'strength 0: neutral effect' : 'dodge'}, fit=$fit): there is a live mask hint while painting', () async {
          final h = await harness();
          h.setDoc(doc);
          final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
          h.view(zoom);
          await h.quiet(what: 'open');
          const created = NodeId('l_new'), comp = NodeId('c_new');
          final p = placeNew(created, comp, neutral ? const {} : const {'exposure': 0.6});
          // The overlay includes the mask hint with this stroke when it is switched on (nothing is
          // selected, so none is shown before the stroke), and at strength 0 regardless of the
          // switch, only for the stroke.
          final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(created));
          h.notifier.liveArm(intent);
          await h.quiet(what: 'prepare the session');
          expect(h.state.maskLocal, isNull, reason: 'the local adjustment does not exist before the stroke');
          h.notifier.liveStart(intent);
          final s = walk(45, fit ? 1.6 : zoom, id: 's_first');
          for (final n in const [1, 12, 40]) {
            final part = strokePrefix(s, n);
            h.notifier.liveUpdate(part);
            await h.liveFrame();
            await h.expectMaskShows(p.apply(doc, part), created, 'mask hint of a new adjustment, first $n points (neutral=$neutral, fit=$fit)');
            if (!neutral) await h.expectLiveShows(p.apply(doc, part), 'effect of a new adjustment, first $n points (fit=$fit)');
          }
          final fin = strokeCommitted(strokePrefix(s, 40));
          final committed = p.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          // The switch is off (the stroke at strength 0): the overlay does not ask for it after the
          // release, so it is hidden.
          expect(h.state.maskLocal, isNull, reason: 'follows the switch after the release (the overlay has not asked to show it)');
          await h.quiet(what: 'commit');
          await h.expectShowsCurrent('new adjustment, after the commit (neutral=$neutral, fit=$fit)');
          // The switch is on: the new adjustment is selected after the commit and the overlay asks
          // to show it, so the promoted images stay.
          h.notifier.showMask(created);
          await h.quiet(what: 'show');
          await h.expectMaskShows(committed, created, 'mask hint of a new adjustment after the commit (neutral=$neutral, fit=$fit)');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    for (final how in const ['stroke after the preparation', 'stroke during the preparation', 'parameters changed during the preparation', 'pan during the preparation']) {
      test('the stroke with which a preset brush creates a local adjustment: its base images are prepared after it is ready ($how); every target is drawn only once, and from the first frame on it equals the cold render', () async {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(doc);
        final zoom = zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        const created = NodeId('l_new');
        final intent = LiveBrushIntent(
          placeNew(created, const NodeId('c_new'), const {'exposure': 0.6}),
          mask: const LiveMaskTarget(created),
        );
        final p = intent.placement;
        var d = doc;
        LiveSession session() => h.notifier.debugLiveSession!;
        h.notifier.liveArm(intent);
        if (how != 'stroke after the preparation') {
          final sw = Stopwatch()..start();
          while ((h.notifier.debugLiveSession?.debugFullTargets ?? 0) == 0 && sw.elapsed.inSeconds < 60) {
            await Future<void>.delayed(Duration.zero);
          }
          expect(session().lacksUnderlays, isTrue, reason: 'not completely prepared yet');
          expect(h.notifier.debugLiveReady, isTrue, reason: 'ready does not wait for the base images');
          final first = session();
          if (how == 'parameters changed during the preparation') h.setDoc(d = d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.1)));
          if (how == 'pan during the preparation') h.view(zoom, const Offset(0.75, 0.5));
          if (how != 'stroke during the preparation') {
            await h.quiet(what: how);
            expect(identical(session(), first), isFalse, reason: 'the session was opened again');
          }
        } else {
          await h.quiet(what: 'prepare the session');
        }
        if (how != 'stroke during the preparation') {
          expect(session().lacksUnderlays, isFalse);
          expect(session().debugFullTargets, session().debugTargets);
        }
        expect(session().debugTargets, greaterThan(1));
        final traces = h.notifier.debugTraceFrames;
        h.notifier.liveStart(intent);
        if (how == 'stroke during the preparation') {
          final had = session().debugFullTargets;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(session().debugFullTargets, lessThanOrEqualTo(had + 1), reason: 'the pointer down stops drawing more of them');
          expect(session().lacksUnderlays, isTrue);
        }
        final s = walk(45, zoom, id: 's_first');
        for (final n in const [1, 12, 40]) {
          await paint(h, s, [n], p, on: d, where: how, trace: true);
          await h.expectMaskShows(p.apply(d, strokePrefix(s, n)), created, '$how, first $n points');
          expect(session().debugFullTargets, session().debugTargets, reason: '$how: once per target');
        }
        expect(h.notifier.debugTraceFrames, traces, reason: 'the first frame is the real result');
        final fin = strokeCommitted(strokePrefix(s, 40));
        h.notifier.liveCommit(fin);
        h.setDoc(p.apply(d, fin));
        await h.quiet(what: 'commit');
        await h.expectShowsCurrent('$how, after the commit');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    for (final fit in [false, true]) {
      test('the stroke that created a local adjustment is undone and another one painted with the same placement: it is prepared as usual, and from the first frame on effect and mask hint equal the cold render'
          ' with only the second stroke, also after the release (fit=$fit)', () async {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: 'open');
        const created = NodeId('l_new');
        final intent = LiveBrushIntent(
          placeNew(created, const NodeId('c_new'), const {'exposure': 0.6}),
          mask: const LiveMaskTarget(created),
        );
        final p = intent.placement;
        final z = fit ? 1.6 : zoom;
        for (final (k, s) in [walk(46, z, id: 's_first'), walk(47, z, id: 's_second')].indexed) {
          final where = 'stroke ${k + 1} (fit=$fit)';
          h.notifier.liveArm(intent);
          await h.quiet(what: 'prepare the session');
          expect(h.notifier.debugLiveReady, isTrue, reason: where);
          expect(h.state.maskLocal, isNull, reason: where);
          final traces = h.notifier.debugTraceFrames;
          expect(identical(h.notifier.liveStart(intent), p), isTrue, reason: where);
          for (final n in const [1, 12, 40]) {
            final part = strokePrefix(s, n);
            await paint(h, s, [n], p, on: doc, where: where, trace: true);
            await h.expectMaskShows(p.apply(doc, part), created, '$where, mask hint of the first $n points');
          }
          expect(h.notifier.debugTraceFrames, traces, reason: where);
          final fin = strokeCommitted(strokePrefix(s, 40));
          final committed = p.apply(doc, fin);
          expect(committed.locals.length, doc.locals.length + 1);
          expect(committed.localById(created)!.components.whereType<BrushComponent>().single.strokes, [fin]);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          h.notifier.showMask(created);
          await h.quiet(what: 'commit');
          await h.expectShowsCurrent('$where, after the commit');
          await h.expectMaskShows(committed, created, '$where, mask hint after the commit');
          if (k > 0) continue;
          // Undo: back to the document before the stroke, which has no such item to show.
          h.setDoc(doc);
          h.notifier.showMask(null);
          await h.quiet(what: 'undo');
          await h.expectShowsCurrent('after undoing the new adjustment (fit=$fit)');
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    // When a drag changes the mask (gradient handles, mask opacity), the mask hint shows only the
    // whole image, which has a rhythm of its own, and changes to mask tiles after the release once
    // all of them are there. Handle or slider, with coarser tiles while dragging (the default on
    // Android) on or off. Rendering is slowed down by 6 ms per checkpoint, so that the document has
    // always changed again when a batch is done, as on a phone.
    for (final (what, coarse) in const [('handle', true), ('slider', false), ('handle', false), ('slider', true)]) {
      test('a drag that changes the mask ($what, coarser tiles ${coarse ? 'on' : 'off'}): in every state update the mask hint is only the whole image and equals the cold render of its document, and old mask tiles'
          ' do not appear; effect tiles change as usual; after the release the mask tiles equal the cold render, and the whole image stays until all are there', () async {
        ViewportRenderNotifier.dragCoarserTiles = coarse;
        final h = await harness();
        h.setDoc(doc);
        final zoom = zoomFor(h, doc, 0);
        h.view(zoom);
        final local = what == 'handle' ? const NodeId('l_grad') : _local;
        h.notifier.showMask(local);
        await h.quiet(what: 'open');
        await h.expectMaskShows(doc, local, 'mask hint before the drag ($what)', via: 'tiles');
        final fine = h.state.maskTiles.keys.first.lod;
        final old = h.state.maskTiles.values.toSet();
        final g0 = doc.localById(const NodeId('l_grad'))!.componentById(const NodeId('c_lin'))! as LinearGradientComponent;
        EditDocument step(int k) => what == 'handle'
            ? doc.updateLocal(
                local,
                (l) => l.updateComponent(
                  const NodeId('c_lin'),
                  (_) => g0.copyWith(start: g0.start + Vec2(1.5 * k, 0), end: g0.end + Vec2(1.5 * k, 0)),
                ),
              )
            : doc.updateLocal(
                local,
                (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).copyWith(opacity: 0.35 + 0.06 * (k % 10))),
              );
        var dragging = true, sawWhole = false;
        var effectUpdates = 0, wholeUpdates = 0, tilesWhileWhole = 0, blank = 0, oldBack = 0;
        Map<TileId, ui.Image>? lastTiles = h.state.tiles;
        ui.Image? lastWhole;
        final wholes = <(ui.Image, EditDocument)>[];
        final sub = h.container.listen(viewportRenderProvider, (_, st) {
          if (!identical(st.tiles, lastTiles)) {
            lastTiles = st.tiles;
            if (dragging) effectUpdates++;
          }
          if (h.notifier.debugMaskWhole) sawWhole = true;
          if (!sawWhole) return;
          // After the change to the whole image, only it is shown during the drag (no mask tiles),
          // and it stays after the release until all tiles are there. Tiles from before the drag
          // never appear again.
          if (st.maskTiles.values.any(old.contains)) oldBack++;
          if (st.maskTiles.isEmpty && st.maskBase == null && st.liveMask == null) blank++;
          if (dragging && st.maskTiles.isNotEmpty) tilesWhileWhole++;
          final b = st.maskBase;
          if (dragging && b != null && !identical(b, lastWhole)) {
            lastWhole = b;
            wholeUpdates++;
            final d = h.notifier.debugMaskBaseDoc;
            if (d != null && wholes.length < 6) wholes.add((b.clone(), d));
          }
        });
        addTearDown(sub.close);
        addTearDown(() => DocRenderExecutor.debugStepDelay = null);
        DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 6));
        h.setDragging(true);
        var d = doc;
        final sw = Stopwatch()..start();
        // Drag until the effect tiles have changed at least twice. A batch takes about a second on
        // the host, since rendering is slowed down and the task of the whole image runs beside it
        // on the same level.
        for (var k = 1; sw.elapsedMilliseconds < 2500 || (effectUpdates < 2 && sw.elapsedMilliseconds < 20000); k++) {
          d = step(k);
          h.setDoc(d);
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
        dragging = false;
        DocRenderExecutor.debugStepDelay = null;
        h.setDragging(false);
        await h.quiet(what: 'drag released ($what)');
        sub.close();
        expect(sawWhole, isTrue, reason: 'the drag changed the mask, so only the whole image must be shown ($what)');
        expect(tilesWhileWhole, 0, reason: '$tilesWhileWhole state updates during the drag still had mask tiles after the change to the whole image ($what)');
        expect(oldBack, 0, reason: 'mask tiles from before the drag appeared again $oldBack times ($what)');
        expect(blank, 0, reason: '$blank state updates had no mask hint ($what)');
        expect(effectUpdates, greaterThanOrEqualTo(2), reason: 'the effect tiles changed only $effectUpdates times during the drag ($what)');
        expect(wholeUpdates, greaterThanOrEqualTo(2), reason: 'the whole image changed only $wholeUpdates times during the drag ($what)');
        expect(h.notifier.debugMaskWhole, isFalse, reason: 'all mask tiles are there after the release, so the whole image is no longer shown alone ($what)');
        await h.expectMaskShows(d, local, 'mask hint after the drag ($what)', via: 'tiles');
        expect(h.state.maskTiles.keys.map((id) => id.lod).toSet(), {fine}, reason: 'the original level after the release');
        // Whole images shown during the drag (the first few) equal the cold render of their
        // document with the request used while dragging.
        for (final (img, dd) in wholes) {
          final cold = await h.coldMask(dd, local, ViewportRenderNotifier.maskBaseLodFor(dd), transient: true);
          final same = ViewportHarness.samePixels(await pixelsOf(img), cold);
          img.dispose();
          expect(same, isTrue, reason: 'a whole image shown during the drag differs from the cold render of its document ($what)');
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('a drag that does not change the mask (exposure of this local adjustment): the mask tiles stay the same, without a change to the whole image; effect tiles change as usual', () async {
      ViewportRenderNotifier.dragCoarserTiles = true;
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      h.notifier.showMask(_local);
      await h.quiet(what: 'open');
      await h.expectMaskShows(doc, _local, 'mask unchanged, before the drag', via: 'tiles');
      final before = Map.of(h.state.maskTiles);
      var effectUpdates = 0, whole = 0, changed = 0;
      Map<TileId, ui.Image>? lastTiles = h.state.tiles;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        if (!identical(st.tiles, lastTiles)) {
          lastTiles = st.tiles;
          effectUpdates++;
        }
        if (h.notifier.debugMaskWhole) whole++;
        if (st.maskTiles.length != before.length || st.maskTiles.entries.any((e) => !identical(before[e.key], e.value))) {
          changed++;
        }
      });
      addTearDown(sub.close);
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 6));
      h.setDragging(true);
      var d = doc;
      final sw = Stopwatch()..start();
      for (var k = 1; sw.elapsedMilliseconds < 1500; k++) {
        d = doc.updateLocal(
          _local,
          (l) => l.copyWith(effect: ParamsEffect(LocalParamValues({'exposure': 0.8 + 0.05 * (k % 12), 'saturation': -20}))),
        );
        h.setDoc(d);
        await Future<void>.delayed(const Duration(milliseconds: 8));
      }
      DocRenderExecutor.debugStepDelay = null;
      h.setDragging(false);
      await h.quiet(what: 'mask unchanged, released');
      sub.close();
      expect(whole, 0, reason: 'the mask did not change, so the whole image must not be used');
      expect(changed, 0, reason: 'the mask tiles changed $changed times (the mask did not change)');
      expect(effectUpdates, greaterThanOrEqualTo(2), reason: 'mask unchanged: the effect tiles changed only $effectUpdates times during the drag');
      await h.expectShowsCurrent('mask unchanged, after the drag');
      await h.expectMaskShows(d, _local, 'mask unchanged, after the drag', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    for (final (what, fit) in const [('handle', false), ('handle', true), ('handle and straighten together', true), ('exposure', true)]) {
      test('which document the whole mask hint draws during a drag ($what, fit=$fit): the latest one when the mask changed, without waiting for the throttle; the throttled one when the geometry changed too'
          ' or the mask did not change; only one is drawn at a time, and after the release it equals the cold render', () async {
        final h = await harness();
        h.setDoc(doc);
        h.view(fit ? 1 : zoomFor(h, doc, 0));
        const local = NodeId('l_grad'), comp = NodeId('c_lin');
        h.notifier.showMask(local);
        await h.quiet(what: 'open');
        ViewportRenderNotifier.debugRecordSelEvents = true;
        addTearDown(() => ViewportRenderNotifier.debugRecordSelEvents = false);
        h.notifier.debugSelEvents.clear();
        final emitted = Set<EditDocument?>.identity()..add(h.doc), painted = Set<EditDocument>.identity();
        final subDoc = h.container.listen(debouncedDocumentProvider, (_, d) => emitted.add(d));
        final sub = h.container.listen(viewportRenderProvider, (_, _) {
          final d = h.notifier.debugMaskBaseDoc;
          if (d != null) painted.add(d);
        });
        addTearDown(sub.close);
        addTearDown(subDoc.close);
        final g0 = doc.localById(local)!.componentById(comp)! as LinearGradientComponent;
        EditDocument step(int k) => what == 'exposure'
            ? doc.updateLocal(local, (l) => l.copyWith(effect: ParamsEffect(LocalParamValues({'exposure': 0.02 * k}))))
            : doc
                  .updateLocal(
                    local,
                    (l) => l.updateComponent(comp, (_) => g0.copyWith(start: g0.start + Vec2(1.0 * k, 0))),
                  )
                  .copyWith(
                    geometry: what == 'handle' ? doc.geometry : doc.geometry.copyWith(orient: OrientGeometry(straighten: 0.02 * k)),
                  );
        h.setDragging(true);
        var d = doc;
        int ahead() => painted.where((p) => !emitted.contains(p)).length;
        // Drag for at least a second. On a busy machine go on until enough images are drawn.
        bool enough() => painted.length > 3 && (what != 'handle' || ahead() > 3);
        final sw = Stopwatch()..start();
        for (var k = 1; sw.elapsedMilliseconds < 1000 || (!enough() && sw.elapsedMilliseconds < 20000); k++) {
          // Two steps right after each other, so the second one is always inside the throttle.
          for (final j in [2 * k - 1, 2 * k]) {
            h.setDoc(d = step(j));
            h.container.read(renderDocumentProvider);
          }
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
        final newer = ahead();
        final events = [for (final e in h.notifier.debugSelEvents) if (e.$1.startsWith('mb')) e.$1.substring(0, 3)];
        h.setDragging(false);
        await h.quiet(what: 'release');
        expect(painted.length, greaterThan(3));
        expect(newer, what == 'handle' ? greaterThan(3) : 0, reason: '$newer of ${painted.length} images were newer than the throttled document');
        for (final (i, e) in events.indexed) {
          expect(e, i.isEven ? 'mb0' : 'mb1', reason: 'the next one starts only after the previous one is done: $events');
        }
        await h.expectMaskShows(d, local, 'after the drag');
        await h.expectShowsCurrent('after the drag');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('a normal batch: effect tiles change before mask tiles', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      h.notifier.showMask(_local);
      await h.quiet(what: 'open');
      final effectBefore = Map.of(h.state.tiles), maskBefore = Map.of(h.state.maskTiles);
      var updates = 0;
      int? effectAt, maskAt;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        updates++;
        if (effectAt == null && st.tiles.entries.any((e) => effectBefore[e.key] != null && !identical(effectBefore[e.key], e.value))) {
          effectAt = updates;
        }
        if (maskAt == null && st.maskTiles.entries.any((e) => maskBefore[e.key] != null && !identical(maskBefore[e.key], e.value))) {
          maskAt = updates;
        }
      });
      addTearDown(sub.close);
      // Change the mask of this local adjustment without dragging (opacity of the brush component),
      // so that both effect and mask tiles have to change.
      final d = doc.updateLocal(_local, (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).copyWith(opacity: 0.5)));
      h.setDoc(d);
      await h.quiet(what: 'mask changed');
      sub.close();
      expect(effectAt, isNotNull, reason: 'the effect tiles did not change');
      expect(maskAt, isNotNull, reason: 'the mask tiles did not change');
      expect(effectAt! < maskAt!, isTrue, reason: 'effect tiles changed in state update $effectAt and mask tiles in $maskAt: the effect must come first');
      await h.expectShowsCurrent('after the change');
      await h.expectMaskShows(d, _local, 'after the change', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    // A stroke right after the selection, when the tiles of the mask hint are not drawn yet. The
    // effect side was prepared before the selection. The mask side uses the whole image, since the
    // first frame of a session does not draw whole mask tiles, and the hint shows only the whole
    // image during this stroke. One click, giving up and panning while painting work as usual.
    //
    // Both orders are deterministic:
    // - First order: the stroke starts right after the whole image queued by the selection is on
    //   screen, so a hint is there at the pointer down. The stroke starts in the microtask after
    //   that state update, when the task of the mask tiles is still waiting in kPresentGrace, so
    //   there cannot be any mask tiles yet.
    // - Second order: the event loop does not run between the selection and the stroke. The render
    //   of the whole image has not started and is held at a checkpoint by the live level, so there
    //   is no hint at the pointer down.
    //
    // Giving up means going back to before the stroke. With a hint at the pointer down (first
    // order), every state update after giving up has one. Without it (second order) there may be
    // none at first, but it must appear without any further input, first the whole image and then
    // the tiles. The whole image from before the stroke is not drawn while painting just for the
    // case of giving up, since that would add 1–3 passes to the start of every such stroke.
    for (final order in const ['first', 'second']) {
      for (final how in const ['paint', 'one click', 'discard', 'pan while painting']) {
        test('a stroke right after the selection, when the mask tiles are not current ($how, order $order): the effect side is prepared, and the mask side uses the whole image without drawing whole mask tiles in the first frame;'
            ' every frame equals the cold render, giving up goes back to before the stroke, and after the release the hint of the stroke is there in every state update until all mask tiles replace it', () async {
          final h = await harness();
          h.setDoc(doc);
          final zoom = zoomFor(h, doc, 0);
          h.view(zoom);
          // The brush points at this local adjustment with the mask hint off, so the session of the
          // effect is prepared.
          final p = placeInto(_local, _comp);
          h.notifier.liveArm(LiveBrushIntent(p));
          await h.quiet(what: 'prepare the effect session');
          expect(h.notifier.debugLiveReady, isTrue, reason: 'the session of the effect must be prepared');
          // Select it with the mask hint on and start the stroke at once: the mask tiles are not
          // drawn yet, since they are at the background level, after the opening of the session.
          final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
          h.notifier.showMask(_local);
          h.notifier.liveArm(intent);
          if (order == 'first') {
            final shown = Completer<void>();
            final sub = h.container.listen(viewportRenderProvider, (_, st) {
              if (st.maskBase != null && !shown.isCompleted) shown.complete();
            });
            await shown.future.timeout(const Duration(seconds: 60));
            sub.close();
          }
          final atDown = _maskKind(h.state);
          expect(atDown, order == 'first' ? 'whole' : 'none', reason: 'mask hint on screen at the pointer down (order $order)');
          expect(h.notifier.debugLiveSession?.readyToStart, isTrue, reason: 'the effect side is ready at the pointer down ($how, order $order)');
          expect(h.state.maskTiles, isEmpty, reason: 'there are no mask tiles yet at the pointer down');
          final placed = h.notifier.liveStart(intent);
          final s = walk(46, zoom, id: 's_m9');
          final pts = how == 'one click' ? const [1] : const [1, 12, 30];
          for (final n in pts) {
            final part = strokePrefix(s, n);
            h.notifier.liveUpdate(part);
            await h.liveFrame();
            await h.expectLiveShows(placed.apply(doc, part), 'right after the selection, effect of the first $n points ($how, order $order)');
            await h.expectMaskShows(placed.apply(doc, part), _local, 'right after the selection, mask hint of the first $n points ($how, order $order)', via: 'whole');
            final ms = h.notifier.debugLiveMaskSession!;
            expect(ms.baseKeys.length, 1, reason: 'the mask session uses the whole image (one target)');
            expect(ms.debugFullTargets, lessThanOrEqualTo(1), reason: 'the mask side drew ${ms.debugFullTargets} whole targets');
          }
          if (how == 'pan while painting') {
            h.view(zoom, const Offset(0.56, 0.52));
            // Once the viewport settles (kViewSettle), the session opens again for the new targets.
            // Do not wait until nothing runs: the task of the mask tiles queued by the selection is
            // at the background level and stays at a checkpoint until the release.
            await Future<void>.delayed(ViewportRenderNotifier.kViewSettle * 3);
            for (final n in const [40, 52]) {
              final part = strokePrefix(s, n);
              h.notifier.liveUpdate(part);
              await h.liveFrame();
              await h.expectMaskShows(placed.apply(doc, part), _local, 'mask hint after the pan, first $n points (order $order)', via: 'whole');
            }
          }
          // Record every new mask hint image of each state update (the whole image only when there
          // are no mask tiles to cover it, and all tiles), and compare each with the cold render
          // when nothing runs any more.
          final kinds = <String>[];
          var live = 0;
          final seen = Set<ui.Image>.identity();
          final wholes = <ui.Image>[];
          final tiles = <(TileId, ui.Image)>[];
          addTearDown(() {
            for (final i in [...wholes, for (final (_, i) in tiles) i]) {
              i.dispose();
            }
          });
          void record(ViewportRenderState st) {
            final w = st.maskTiles.isEmpty ? st.liveMask ?? st.maskBase : null;
            if (w != null && seen.add(w)) wholes.add(w.clone());
            for (final e in st.maskTiles.entries) {
              if (seen.add(e.value)) tiles.add((e.key, e.value.clone()));
            }
          }

          Future<void> expectRecorded(EditDocument d, String where) async {
            final cold = await h.coldMask(d, _local, ViewportRenderNotifier.maskBaseLodFor(d));
            for (final (i, w) in wholes.indexed) {
              if (!ViewportHarness.samePixels(await pixelsOf(w), cold)) fail('$where: whole mask hint ${i + 1} differs from the cold render');
            }
            for (final (id, t) in tiles) {
              final c = await h.coldMaskTiles(d, _local, id.lod, [id]);
              if (!ViewportHarness.samePixels(await pixelsOf(t), c[id]!)) fail('$where: mask hint tile $id differs from the cold render');
            }
          }

          if (how == 'discard') {
            // Giving up means going back to before the stroke: until nothing runs, no later state
            // update has the live layer, and every mask hint shown (whole image, tiles) equals the
            // cold render of the document before the stroke.
            final sub = h.container.listen(viewportRenderProvider, (_, st) {
              kinds.add(_maskKind(st));
              if (st.liveMask != null || st.liveMaskTiles.isNotEmpty || st.liveTiles.isNotEmpty || st.liveBase != null) live++;
              record(st);
            });
            addTearDown(sub.close);
            h.notifier.liveCancel();
            // No more input from here on. Run frame by frame (16 ms each) and note the frame in
            // which the whole image and the mask tiles appear.
            var frame = 0;
            int? wholeFrame, tilesFrame;
            final sw = Stopwatch()..start();
            while (tilesFrame == null && sw.elapsedMilliseconds < 60000) {
              await pumpFrame();
              frame++;
              if (wholeFrame == null && h.state.maskBase != null) wholeFrame = frame;
              if (tilesFrame == null && h.state.maskTiles.isNotEmpty) tilesFrame = frame;
              await Future<void>.delayed(const Duration(milliseconds: 16));
            }
            await h.quiet(what: 'given up right after the selection (order $order)');
            sub.close();
            debugPrint('given up right after the selection (order $order): whole image in frame $wholeFrame, mask tiles in frame $tilesFrame; state updates $kinds');
            expect(live, 0, reason: '$live state updates after giving up still had the live picture (order $order)');
            expect(kinds, isNotEmpty, reason: 'no state update after giving up (order $order)');
            if (atDown == 'none') {
              // No hint at the pointer down: there may be none right after giving up, but the first
              // one is the whole image, since the one queued by the selection is not lost, and the
              // tiles come later.
              expect(kinds.firstWhere((k) => k != 'none', orElse: () => 'none'), 'whole', reason: 'the whole image comes first after giving up (order $order)');
            } else {
              // A hint at the pointer down: from the first state update after giving up there is
              // always one, of the same or a sharper kind.
              expect(kinds.where((k) => k == 'none'), isEmpty, reason: 'state updates after giving up had no mask hint: $kinds (order $order)');
            }
            expect(wholeFrame, isNotNull, reason: 'the whole image did not appear after giving up (order $order)');
            expect(tilesFrame, isNotNull, reason: 'the mask tiles did not appear after giving up (order $order)');
            // Limits on the host only; on a device they just have to appear. The whole image is
            // held at a checkpoint when the stroke is given up and goes on as soon as the live
            // level is free, without a grace period: limit 6 frames. The mask tiles are drawn after
            // the level of the whole image ends plus kPresentGrace (40 ms, about 3 frames): limit
            // 20 frames.
            if (WidgetsBinding.instance is! LiveTestWidgetsFlutterBinding) {
              expect(wholeFrame, lessThanOrEqualTo(6), reason: 'the whole image appeared only in frame $wholeFrame after giving up (order $order)');
              expect(tilesFrame, lessThanOrEqualTo(20), reason: 'the mask tiles appeared only in frame $tilesFrame after giving up (order $order)');
            }
            await expectRecorded(doc, 'after giving up (order $order)');
            expect(h.notifier.debugMaskWhole, isFalse, reason: 'the mask tiles are back after giving up, so the whole image is no longer shown alone');
            await h.expectMaskShows(doc, _local, 'after giving up (order $order)', via: 'tiles');
            await h.expectShowsCurrent('after giving up (order $order)');
            return;
          }
          // Every state update from the release on has the mask hint of this stroke. Until all mask
          // tiles are there it is the whole image: the last frame while painting, the promoted one,
          // the one of the committed document. When nothing runs any more, each is compared with
          // the cold render of the committed document. The content before the stroke must never
          // appear.
          var without = 0;
          final sub = h.container.listen(viewportRenderProvider, (_, st) {
            record(st);
            if (st.maskTiles.isEmpty && st.liveMask == null && st.maskBase == null) without++;
          });
          addTearDown(sub.close);
          final fin = strokeCommitted(strokePrefix(s, pts.last == 1 ? 1 : (how == 'pan while painting' ? 52 : 30)));
          final committed = placed.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: 'commit right after the selection ($how, order $order)');
          sub.close();
          expect(without, 0, reason: '$without state updates after the release had no mask hint ($how, order $order)');
          await expectRecorded(committed, 'after the release ($how, order $order)');
          expect(h.notifier.debugMaskWhole, isFalse, reason: 'all mask tiles are there after the release, so the whole image is no longer shown alone ($how)');
          await h.expectShowsCurrent('stroke right after the selection, after the commit ($how, order $order)');
          await h.expectMaskShows(committed, _local, 'stroke right after the selection, after the commit ($how, order $order)', via: 'tiles');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    test('pan at 1:1: the whole image is below the tiles in every state update, so that newly visible areas are not empty; after it stops the mask tiles equal the cold render', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: 'open');
      await h.expectMaskShows(doc, _local, 'mask hint before the pan', via: 'tiles');
      var updates = 0, blank = 0;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        updates++;
        if (st.maskBase == null) blank++;
      });
      addTearDown(sub.close);
      for (final c in const [Offset(0.56, 0.5), Offset(0.56, 0.58), Offset(0.47, 0.54)]) {
        h.view(zoom, c);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await h.quiet(what: 'mask hint after the pan');
      sub.close();
      expect(updates, greaterThan(0));
      expect(blank, 0, reason: '$blank state updates during the pan had no whole image below (visible areas without mask tiles were empty)');
      await h.expectMaskShows(doc, _local, 'mask hint after the pan', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('another local adjustment is shown at 1:1 and then the first one again: no state update afterwards shows the hint of the previous one, and it equals the cold render in the end', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      h.notifier.showMask(_local);
      await h.quiet(what: 'open');
      final other = doc.locals.firstWhere((l) => l.id != _local).id;
      for (final (from, to) in [(_local, other), (other, _local)]) {
        final seen = Set<ui.Image>.identity();
        final wholes = <ui.Image>[];
        final tiles = <(TileId, ui.Image)>[];
        addTearDown(() {
          for (final i in [...wholes, for (final (_, i) in tiles) i]) {
            i.dispose();
          }
        });
        var wrongLocal = 0;
        final sub = h.container.listen(viewportRenderProvider, (_, st) {
          if (st.maskLocal != to) wrongLocal++;
          final w = st.maskBase;
          if (w != null && seen.add(w)) wholes.add(w.clone());
          for (final e in st.maskTiles.entries) {
            if (seen.add(e.value)) tiles.add((e.key, e.value.clone()));
          }
        });
        h.notifier.showMask(to);
        await h.quiet(what: '$from → $to');
        sub.close();
        expect(wrongLocal, 0, reason: 'after changing to $to, $wrongLocal state updates still showed another local adjustment');
        final cold = await h.coldMask(doc, to, ViewportRenderNotifier.maskBaseLodFor(doc));
        for (final w in wholes) {
          expect(ViewportHarness.samePixels(await pixelsOf(w), cold), isTrue, reason: 'the whole image after changing to $to is not its own');
        }
        for (final (id, t) in tiles) {
          final c = await h.coldMaskTiles(doc, to, id.lod, [id]);
          expect(ViewportHarness.samePixels(await pixelsOf(t), c[id]!), isTrue, reason: 'after changing to $to, mask tile $id is not its own');
        }
        await h.expectMaskShows(doc, to, '$from → $to', via: 'tiles');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('strokes in a row: a batch of mask tiles queued after the previous commit whose turn has not come does not replace the promoted tiles of this stroke by those before it', () async {
      final h = await harness(attach: false);
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');

      // The first stroke is painted as usual. Hold the preview level before the commit, so that the
      // mask tiles queued after it, at the background level, never get their turn.
      final p1 = h.notifier.liveStart(intent);
      final s1 = walk(51, zoom, id: 's_m14a');
      await paint(h, s1, const [1, 12, 30], p1);
      final hold = h.scheduler.begin(RenderLane.preview);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      final d1 = p1.apply(doc, strokeCommitted(s1));
      h.notifier.liveCommit(strokeCommitted(s1));
      h.setDoc(d1);
      expect(
        await _until(() => h.state.liveMaskTiles.isEmpty && h.state.liveTiles.isEmpty && identical(h.state.shownDoc, d1)),
        isTrue,
        reason: 'the picture did not settle after the commit of the first stroke (${h.notifier.debugBusy})',
      );

      // Second stroke: the mask side uses tiles, since those promoted by the previous stroke have
      // keys.
      final p2 = h.notifier.liveStart(intent);
      final s2 = walk(52, zoom, id: 's_m14b');
      await paint(h, s2, const [1, 12, 30], p2);
      expect(h.notifier.debugMaskWhole, isFalse, reason: 'the mask side of the second stroke must use tiles');
      expect(h.state.liveMaskTiles, isNotEmpty);
      final d2 = p2.apply(d1, strokeCommitted(s2));
      h.notifier.liveCommit(strokeCommitted(s2));
      h.setDoc(d2);
      expect(
        await _until(() => h.state.liveMaskTiles.isEmpty && h.state.liveTiles.isEmpty && identical(h.state.shownDoc, d2)),
        isTrue,
        reason: 'the picture did not settle after the commit of the second stroke (${h.notifier.debugBusy})',
      );
      // The promoted mask tiles have the committed content, compared bit by bit with the cold
      // render, and have keys.
      await h.expectMaskShows(d2, _local, 'mask hint after the promotion', via: 'tiles');
      final visible = h.visible(d2, h.displayLod(d2, zoom));
      Map<TileId, int> shownKeys() => {
        for (final v in visible)
          if (h.notifier.debugMaskKeys[v] != null) v: h.notifier.debugMaskKeys[v]!,
      };
      final want = shownKeys();
      expect(want.keys.toSet(), visible.toSet(), reason: 'all promoted mask tiles have keys');

      // Let it go: the batch queued earlier, with the document after the first stroke, gets its
      // turn. In every later state update the mask tiles with keys have the committed content.
      final seen = <Map<TileId, int>>[];
      final sub = h.container.listen(viewportRenderProvider, (_, _) => seen.add(shownKeys()));
      addTearDown(sub.close);
      hold.end();
      held = false;
      await h.quiet(what: 'let go');
      for (final (i, m) in seen.indexed) {
        for (final e in m.entries) {
          expect(e.value, want[e.key], reason: 'state update ${i + 1} after letting go: mask tile ${e.key} does not have the committed content');
        }
      }
      await h.expectMaskShows(d2, _local, 'mask hint when nothing runs any more', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('switching the mask hint on and off and selecting another local adjustment changes what is shown, and going back takes it from the cache', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: 'open');
      expect(h.state.maskLocal, isNull);
      h.notifier.showMask(_local);
      await h.quiet(what: 'on');
      await h.expectMaskShows(doc, _local, 'mask hint on');
      final keys = Map.of(h.notifier.debugMaskKeys);
      final other = doc.locals.firstWhere((l) => l.id != _local).id;
      h.notifier.showMask(other);
      await h.quiet(what: 'select another');
      await h.expectMaskShows(doc, other, 'mask hint of another adjustment');
      h.notifier.showMask(null);
      expect(h.state.maskLocal, isNull);
      expect(h.state.maskTiles, isEmpty);
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      h.notifier.showMask(_local);
      await h.quiet(what: 'select the first again');
      await h.expectMaskShows(doc, _local, 'mask hint of the first adjustment again');
      expect(h.notifier.debugMaskKeys, keys);
      expect(ex.debugNodeRuns, runs, reason: 'going back finds all mask hint tiles in the cache');
    });

    test('two strokes in a row at 1:1 (by tiles), a small pan and another stroke at once (mask tiles incomplete, so it uses the whole image): from the pointer down on, every state update'
        ' has a mask hint with the first two strokes', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      // No pause between the strokes: the whole image covered by mask tiles is drawn only when idle
      // (kHiddenBaseDelay). Hold the level before it, so that it never gets its turn.
      final hold = h.scheduler.begin(RenderLane.background);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      var now = doc;
      for (final (i, seed) in const [61, 62].indexed) {
        final p = h.notifier.liveStart(intent);
        final s = walk(seed, zoom, id: 's_m16_$i');
        await paint(h, s, const [1, 12, 30], p);
        expect(h.state.liveMaskTiles, isNotEmpty, reason: 'the mask side of stroke ${i + 1} must use tiles');
        final fin = strokeCommitted(s);
        final d = now = p.apply(now, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(d);
        expect(
          await _until(
            () =>
                h.state.liveMaskTiles.isEmpty &&
                h.state.liveTiles.isEmpty &&
                identical(h.state.shownDoc, d) &&
                h.notifier.debugLiveReady,
          ),
          isTrue,
          reason: 'the next stroke is not ready after the commit of stroke ${i + 1} (${h.notifier.debugBusy})',
        );
      }
      final before = now;
      await h.expectMaskShows(before, _local, 'mask hint after two strokes', via: 'tiles');
      expect(identical(h.notifier.debugMaskBaseDoc, before), isFalse, reason: 'this case needs the whole image to be the one from before both strokes');

      // Record the mask hints shown in every state update from the pointer down on: the whole image
      // (or the live one in its place) without mask tiles, otherwise the tiles.
      final wholes = <(ui.Image, bool)>[];
      final tiles = <(TileId, ui.Image)>[];
      final seen = Set<ui.Image>.identity();
      addTearDown(() {
        for (final i in [for (final (i, _) in wholes) i, for (final (_, i) in tiles) i]) {
          i.dispose();
        }
      });
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final w = st.maskTiles.isEmpty && st.liveMaskTiles.isEmpty ? st.liveMask ?? st.maskBase : null;
        if (w != null && seen.add(w)) wholes.add((w.clone(), st.liveMask != null));
        for (final e in st.maskTiles.entries) {
          if (seen.add(e.value)) tiles.add((e.key, e.value.clone()));
        }
      });
      addTearDown(sub.close);
      // A small pan, and a stroke before it settles: the column of tiles that became visible has no
      // mask tiles yet.
      h.view(zoom, const Offset(0.62, 0.5));
      final p = h.notifier.liveStart(intent);
      final s = walk(63, zoom, center: const Offset(0.62, 0.5), id: 's_m16_2');
      final prefixes = <EditDocument>[];
      for (final n in const [1, 12, 30]) {
        final part = strokePrefix(s, n);
        prefixes.add(p.apply(before, part));
        h.notifier.liveUpdate(part);
        await h.liveFrame();
      }
      await h.expectMaskShows(prefixes.last, _local, 'third stroke, mask hint while painting', via: 'whole');
      sub.close();
      h.notifier.liveCancel();
      hold.end();
      held = false;

      // Whole images: the live ones equal the cold render of their prefix, and those between the
      // pointer down and the first frame of the session equal the document after two strokes. Tiles
      // also show the document after two strokes.
      final lod = ViewportRenderNotifier.maskBaseLodFor(before);
      final coldBefore = await h.coldMask(before, _local, lod);
      final coldPrefixes = [for (final d in prefixes) await h.coldMask(d, _local, lod)];
      for (final (i, (w, live)) in wholes.indexed) {
        final px = await pixelsOf(w);
        final ok = live
            ? coldPrefixes.any((c) => ViewportHarness.samePixels(px, c))
            : ViewportHarness.samePixels(px, coldBefore);
        if (!ok) fail('whole mask hint ${i + 1} after the pointer down (${live ? 'live' : 'from before the stroke'}) lacks the first two strokes or is not a prefix of this one');
      }
      expect(wholes.where((w) => w.$2), isNotEmpty, reason: 'this stroke must have shown a whole mask hint');
      for (final (id, t) in tiles) {
        final c = await h.coldMaskTiles(before, _local, id.lod, [id]);
        if (!ViewportHarness.samePixels(await pixelsOf(t), c[id]!)) fail('mask tile $id shown after the pointer down does not have the content after two strokes');
      }
      await h.quiet(what: 'third stroke given up');
      await h.expectMaskShows(before, _local, 'third stroke given up', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('undo and redo at 1:1: outdated mask tiles change with the batch of the effect, without queuing behind the preview level (preparation of the session)', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: 'open');
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'prepare the session');
      final p = h.notifier.liveStart(intent);
      final s = walk(71, zoom, id: 's_m17');
      await paint(h, s, const [1, 12, 30], p);
      final fin = strokeCommitted(s);
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(d1);
      await h.quiet(what: 'commit at 1:1');
      await h.expectMaskShows(d1, _local, 'mask hint after the commit at 1:1', via: 'tiles');

      // Hold the preview level: after the undo, opening the session, the selected coverage and the
      // base layer do not get their turn. The mask tiles must not wait for them.
      final hold = h.scheduler.begin(RenderLane.preview);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      for (final (what, target) in [('undo', doc), ('redo', d1)]) {
        h.setDoc(target);
        expect(
          await _until(
            () => identical(h.state.shownDoc, target) && identical(h.notifier.debugMaskTilesDoc, target),
            timeoutMs: 5000,
          ),
          isTrue,
          reason: 'after the $what the effect tiles changed (${identical(h.state.shownDoc, target)}), but the mask tiles are still outdated',
        );
        await h.expectMaskShows(target, _local, 'mask hint after the $what', via: 'tiles');
      }
      hold.end();
      held = false;
      await h.quiet(what: 'let go after undo and redo');
      await h.expectMaskShows(d1, _local, 'mask hint after undo and redo', via: 'tiles');
      await h.expectShowsCurrent('mask hint after undo and redo');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('zoomed out to fit with the brush taken up while the whole mask hint, covered by mask tiles and delayed, is still queued: the preparation of the mask layer does not wait for it,'
        ' both finish, and the mask hint equals the cold render', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: 'open');
      await h.expectMaskShows(doc, _local, 'mask tiles before zooming out', via: 'tiles');

      // Hold the level of the histogram and the thumbnails: the delayed whole image is at the
      // lowest level and does not get its turn.
      final hold = h.scheduler.begin(RenderLane.background);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      // One change (another stroke): the whole image is covered by mask tiles, so it is delayed and
      // then queued.
      final p = placeInto(_local, _comp);
      final d1 = p.apply(doc, strokeCommitted(walk(81, zoom, id: 's_m18')));
      h.setDoc(d1);
      List<String> busy() => h.notifier.debugBusy.split(', ');
      expect(
        await _until(
          () =>
              busy().contains('whole mask hint') &&
              !busy().any((b) => b.contains('tile') || b.startsWith('selected coverage')) &&
              DocRenderExecutor.debugLiveRuns == 0,
          timeoutMs: 10000,
        ),
        isTrue,
        reason: 'the delayed whole mask hint was not queued (${h.notifier.debugBusy})',
      );
      await h.expectMaskShows(d1, _local, 'mask hint after the change', via: 'tiles');

      // Zoom out to fit and take up the brush with the mask hint: the coverage of the mask layer
      // has to be prepared too.
      h.view(1.0);
      h.notifier.liveArm(LiveBrushIntent(p, mask: const LiveMaskTarget(_local)));
      // The preparation reaches its end, or the step where it waits for the whole image.
      final still = Stopwatch()..start();
      expect(
        await _until(() {
          if (DocRenderExecutor.debugLiveRuns != 0) still.reset();
          return still.elapsedMilliseconds >= 300;
        }, timeoutMs: 10000),
        isTrue,
        reason: 'the preparation keeps drawing (${h.notifier.debugBusy})',
      );
      hold.end();
      held = false;
      await h.quiet(what: 'let go of the background level', timeoutMs: 15000);
      expect(h.notifier.debugSelBusy, 0);
      expect(h.notifier.debugLiveReady, isTrue, reason: 'the preparation is done and the session is ready');
      await h.expectMaskShows(d1, _local, 'mask hint at fit in the end', via: 'whole');
      await h.expectShowsCurrent('mask hint at fit in the end');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('panned at 1:1 to a place with only some of the tiles, a stroke is undone that touches only tiles outside the viewport, and a slider that does not change the mask is dragged before the mask tiles catch up;'
        ' after the release and the pan back, mask tiles outside the viewport with old content do not count as current', () async {
      final h = await harness();
      // Find a zoom and a position with LOD 0 where the tiles visible after the pan are part of
      // those in the center. On devices with a low pixel ratio, the first zoom with LOD 0 shows
      // only one row of tiles, so a higher one is needed.
      var zoom = 0.0;
      var v0 = <TileId>{}, v1 = <TileId>{};
      Offset? away;
      search:
      for (final z in const [1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0, 12.0, 16.0]) {
        if (h.displayLod(doc, z) != 0) continue;
        final all = h.visibleAt(doc, 0, z).toSet();
        for (var dy = -14; dy <= 14; dy++) {
          for (var dx = -14; dx <= 14; dx++) {
            final c = Offset(0.5 + dx / 100, 0.5 + dy / 100);
            final v = h.visibleAt(doc, 0, z, c).toSet();
            if (v.length < all.length && all.containsAll(v)) {
              zoom = z;
              v0 = all;
              v1 = v;
              away = c;
              break search;
            }
          }
        }
      }
      expect(away, isNotNull, reason: 'no such zoom and position for this pixel ratio');
      // A stroke only in the middle of a tile that the pan leaves out of view.
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final off = v0.difference(v1).map(layer.rectOf).firstWhere((r) => r.right - r.left >= 60 && r.bottom - r.top >= 60);
      final box = ui.Rect.fromLTRB(off.left + 22.0, off.top + 22.0, off.right - 22.0, off.bottom - 22.0);
      final s = walkStroke(91, Vec2(box.center.dx, box.center.dy), within: box, id: 's_m19', points: 20, radius: 4, step: 2);
      final d1 = placeInto(_local, _comp).apply(doc, strokeCommitted(s));
      h.view(zoom);
      h.setDoc(d1);
      h.notifier.showMask(_local);
      await h.quiet(what: 'opened with mask tiles');
      await h.expectMaskShows(d1, _local, 'opened with mask tiles', via: 'tiles');
      h.view(zoom, away!);
      await h.quiet(what: 'pan away');
      expect(h.state.maskTiles.keys.toSet().containsAll(v0), isTrue, reason: 'this case needs the mask tiles outside the viewport to be kept');

      // Hold the preview level: the batch of mask tiles after the undo does not get its turn, and
      // the drag starts now.
      final hold = h.scheduler.begin(RenderLane.preview);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      h.setDoc(doc);
      expect(
        await _until(() => identical(h.state.shownDoc, doc) && h.notifier.debugBusy.contains('mask hint tiles'), timeoutMs: 5000),
        isTrue,
        reason: 'the batch of mask tiles after the undo was not queued (${h.notifier.debugBusy})',
      );
      h.setDragging(true);
      var d = doc;
      for (var k = 1; k <= 3; k++) {
        d = doc.copyWith(develop: doc.develop.copyWith(exposure: doc.develop.exposure + 0.1 * k));
        h.setDoc(d);
        if (k == 1) {
          hold.end();
          held = false;
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      // Release: the document is still the one of the last preview.
      h.setDragging(false);
      await h.quiet(what: 'slider released');
      await h.expectMaskShows(d, _local, 'mask hint after the release of the slider', via: 'tiles');
      h.view(zoom);
      await h.quiet(what: 'pan back');
      await h.expectMaskShows(d, _local, 'mask hint after the pan back', via: 'tiles');
      await h.expectShowsCurrent('mask hint after the pan back');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('pointer down after zooming out to fit while the finer tiles are still kept: they are released in the update that shows the whole image of the session, so that they do not cover the stroke', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      final p = placeInto(_local, _comp);
      final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'opened at 1:1');
      expect(h.state.tiles, isNotEmpty);
      expect(h.state.maskTiles, isNotEmpty);

      // Zoomed out: finer tiles are kept for 2 s. Start the stroke before that.
      final kept = Stopwatch()..start();
      h.view(1.0);
      expect(h.state.tiles, isNotEmpty, reason: 'this case needs the tiles to be kept after zooming out');
      h.notifier.liveStart(intent);
      final s = walk(92, 1.6, id: 's_m20');
      final part = strokePrefix(s, 12);
      h.notifier.liveUpdate(part);
      await h.liveFrame();
      expect(h.state.liveBase, isNotNull, reason: 'this stroke must use the base layer');
      expect(kept.elapsedMilliseconds, lessThan(1800), reason: 'the first frame came too late: the kept tiles were released by their timer, so this run tested nothing');
      expect(h.state.tiles, isEmpty, reason: 'the effect tiles that were kept cover the live base layer');
      expect(h.state.maskTiles, isEmpty, reason: 'the mask tiles that were kept cover the live whole mask hint');
      await h.expectLiveShows(p.apply(doc, part), 'first 12 points at fit');
      await h.expectMaskShows(p.apply(doc, part), _local, 'first 12 points at fit', via: 'whole');
      await paint(h, s, const [30, 60], p, on: doc, where: 'while painting');
      final fin = strokeCommitted(s);
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(d1);
      await h.quiet(what: 'commit at fit');
      await h.expectShowsCurrent('after the commit at fit');
      await h.expectMaskShows(d1, _local, 'after the commit at fit', via: 'whole');
    }, timeout: const Timeout(Duration(minutes: 3)));

    // After zooming out to fit, tiles no longer needed are released after 2 s. The session opened
    // again for the whole image once the viewport settled and has nothing to do with them.
    for (final mask in [false, true]) {
      for (final again in [false, true]) {
        test('back to fit${again ? ', zoomed in and back again' : ''}: releasing the tiles keeps the prepared session, and the first frame of a stroke is the real result'
            ' (${mask ? 'with' : 'without'} mask hint)', () async {
          ViewportRenderNotifier.debugRecordSelEvents = true;
          addTearDown(() => ViewportRenderNotifier.debugRecordSelEvents = false);
          final h = await harness();
          h.setDoc(doc);
          final zoom = zoomFor(h, doc, 0);
          h.view(zoom);
          if (mask) h.notifier.showMask(_local);
          h.container.read(selectedLocalIdProvider.notifier).set(_local);
          final p = placeInto(_local, _comp);
          final intent = LiveBrushIntent(p, mask: mask ? const LiveMaskTarget(_local) : null);
          await h.quiet(what: 'open');
          h.notifier.liveArm(intent);
          await h.quiet(what: 'prepare the session');
          expect(h.notifier.debugLiveReady, isTrue);

          Map<TileId, ui.Image> tiles() => h.container.read(viewportRenderProvider).tiles;
          Future<void> fitAndReady() async {
            final old = h.notifier.debugLiveSession;
            h.view(1);
            expect(
              await _until(() => !identical(h.notifier.debugLiveSession, old) && h.notifier.debugLiveReady),
              isTrue,
              reason: 'opened again for the whole image once settled, and ready',
            );
          }

          final since = Stopwatch()..start();
          await fitAndReady();
          if (again) {
            final old = h.notifier.debugLiveSession;
            h.view(zoom);
            expect(await _until(() => !identical(h.notifier.debugLiveSession, old) && h.notifier.debugLiveReady), isTrue);
            // Zoom out the second time right at the release scheduled by the first: the viewport
            // has not settled, and the prepared session still uses tiles.
            final left = 1950 - since.elapsedMilliseconds;
            if (left > 0) await Future<void>.delayed(Duration(milliseconds: left));
            h.view(1);
            expect(await _until(() => tiles().isEmpty), isTrue, reason: 'the tiles are released');
            await h.quiet(what: 'tiles released');
          } else {
            expect(tiles(), isNotEmpty, reason: 'still in the grace period');
          }
          final session = h.notifier.debugLiveSession, maskSession = h.notifier.debugLiveMaskSession;
          expect(session, isNotNull);
          expect(maskSession != null, mask);
          final cache = h.container.read(renderCacheProvider);
          final held = cache.debugHeldEntries;
          int opens() => h.notifier.debugSelEvents.where((e) => e.$1 == 'open').length;
          final opened = opens();
          expect(opened, greaterThan(0));

          expect(await _until(() => tiles().isEmpty), isTrue, reason: 'the tiles are released');
          await h.quiet(what: 'tiles released');
          // Another grace period later nothing has started again.
          await Future<void>.delayed(const Duration(milliseconds: 2200));
          await h.quiet(what: 'a while later');
          expect(tiles(), isEmpty);
          expect(opens(), opened, reason: 'no other session was opened');
          expect(identical(h.notifier.debugLiveSession, session), isTrue, reason: 'the session is not opened again');
          expect(identical(h.notifier.debugLiveMaskSession, maskSession), isTrue, reason: 'neither is the one of the mask');
          expect(held.containsAll(cache.debugHeldEntries), isTrue, reason: 'no more checkpoints are kept than before');
          expect(h.notifier.debugLiveReady, isTrue);

          final s = walk(47, 1.6, id: 's_fit');
          h.notifier.liveStart(intent);
          await paint(h, s, const [1], p, trace: true);
          expect(h.notifier.debugLiveShownPoints, 1, reason: 'the first frame is the real result');
          expect(identical(h.notifier.debugLiveSession, session), isTrue);
          await paint(h, s, const [30], p, trace: true);
          final part = p.apply(doc, strokePrefix(s, 30));
          await h.expectLiveShows(part, 'first 30 points after the tiles were released');
          if (mask) await h.expectMaskShows(part, _local, 'first 30 points after the tiles were released');
          h.notifier.liveCancel();
          await h.quiet(what: 'discard');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    test('panned back to a place seen before while the mask side fails (its shader is not loaded): effect tiles from the cache are shown as usual', () async {
      // The local adjustment has a neutral effect, so the effect images do not have it and need no
      // mask_compose, while the display of its mask does.
      final all = await loadShaderRegistry();
      final h = await ViewportHarness.create(
        image: image,
        display: _display,
        idleEdge: 130,
        draggingEdge: 70,
        overrides: [shaderRegistryProvider.overrideWith((ref) async => all.without({ShaderId.maskCompose}))],
      );
      addTearDown(h.dispose);
      final d = EditDocument(
        source: doc.source,
        locals: [
          localOf(_local.value, [
            BrushComponent(
              id: _comp,
              strokes: [strokeOf('s_m15', const [Vec2(60, 50), Vec2(240, 170), Vec2(420, 260)], radius: 40)],
            ),
          ], const {}),
        ],
      );
      h.setDoc(d);
      final zoom = zoomFor(h, d, 0);
      const first = Offset(0.3, 0.3), second = Offset(0.7, 0.7);
      h.view(zoom, first);
      await h.quiet(what: 'first place');
      final seen = h.visible(d, 0).toSet();
      h.view(zoom, second);
      await h.quiet(what: 'second place');
      expect(seen.difference(h.visible(d, 0).toSet()), isNotEmpty, reason: 'some tiles must leave the viewport after the pan');
      h.notifier.showMask(_local);
      await h.quiet(what: 'mask hint switched on');
      expect(h.state.maskBase, isNull, reason: 'the shader that displays the mask is missing, which makes the mask side fail in this case');
      h.view(zoom, first);
      await h.quiet(what: 'panned back');
      await pumpFrame();
      for (final e in h.state.tiles.entries) {
        expect(e.value.debugDisposed, isFalse, reason: 'tile ${e.key} on screen was disposed');
      }
      await h.expectShowsCurrent('panned back');
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}
