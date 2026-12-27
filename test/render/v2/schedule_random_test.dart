// Random test of scheduling: extends the random test of the render cache
// (render_cache_random_test.dart) to the scheduler of the preview (ViewportRenderNotifier: base,
// visible tiles, prefetch, yielding, cancellation) with the real executor and cache in a
// ProviderContainer.
//
// Each step does one of these at random:
// - Edit the document, as in the cache test; zoom; pan; drag a slider (several changes, then
//   release); interact with a brush (prefetch yields until pointer up).
// - Paint a live stroke in random frames, sometimes changing the viewport or develop on the way,
//   then commit, cancel, or commit and undo at once. As from the overlay, it carries display
//   coordinates, so frames that are not ready show the trace. Half of the strokes have the mask
//   hint on.
//
// Some seeds use a source like a RAW, whose full-size pixels are attached in the middle of a
// stroke, or concentrate on retouch strokes (spot heal sources arrive some steps later), on the
// mask hint (toggled, switched, its strength dragged) or on history restore.
//
// After each step it goes on at once, waits a little (half rendered), or waits until everything is
// at rest. Checks:
// - At rest, the picture (base + tiles in the viewport) matches the cold render without a cache
//   **bit for bit**: no outdated result reached the screen and no cached intermediate was misused.
// - Whenever the preview reports that it is complete, it shows the current document.
// - At the end no image handles leak, no render is running, the scheduler has no tasks and the
//   pacer no marks.
//
// The first seeds also vary whether tiles are one level coarser during a drag and whether prefetch
// has a limit on tile cost. Seeds are fixed; a failure prints seed, step and edits, so it can be
// replayed. SCHEDULE_STEPS sets the number of steps (default 45). Also in the sched group of the
// device suite, where pacing is on by default and thus tested too.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/retouch_tools.dart';
import 'package:lightkiln/core/registry/spot_heal_edits.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/random_session.dart';
import '../../helpers/viewport_harness.dart';

const int _w = 480, _h = 320;
const int _steps = int.fromEnvironment('SCHEDULE_STEPS', defaultValue: 45);

/// Display size: at zoom 1 the picture takes about 120×80 physical pixels (just enough for the base
/// at LOD 2), 2× needs LOD 1 and 4× LOD 0.
const _display = Size(40, 80 / 3);

/// Seeds for history restore: the spot heal in the snapshot that has no source yet.
const _restoreSpot = NodeId('s_hr_spot');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ui.Image image;

  setUpAll(() async {
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
    // Shader warmup needs real frames one by one. Skip it, as its images would count as leaks.
    ViewportRenderNotifier.debugWarmup = false;
  });
  final coarseDefault = ViewportRenderNotifier.dragCoarserTiles;
  final maxTileMsDefault = ViewportRenderNotifier.prefetchMaxTileMs;
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    ViewportRenderNotifier.debugWarmup = true;
    ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    image.dispose();
  });

  /// Start document of the seeds for history restore: [name] of `historyRestoreDocs`, whose
  /// snapshot `h_r1` gets a spot heal without a source.
  EditDocument restoreStart(String name) {
    final d = historyRestoreDocs(_w, _h)[name]!;
    const id = NodeId('h_r1');
    final snap = d.snapshots[id]! as HistorySnapshot;
    final spot = RetouchStroke(
      stroke: strokeOf(_restoreSpot.value, [const Vec2(_w / 2 + 20, _h / 2 + 10)], radius: 9),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final retouch = EditDocument(source: d.source, retouch: snap.retouch).appendRetouchStroke(spot).retouch;
    return d.copyWith(snapshots: {...d.snapshots, id: snap.withRetouch(retouch)});
  }

  EditDocument start({String? restore}) {
    if (restore != null) return restoreStart(restore);
    final d = sampleDocs(_w, _h)['locals']!;
    return d.copyWith(
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_c0', [const Vec2(120, 90), const Vec2(150, 110)], radius: 12),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(90, 40)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Runs a random session.
  ///
  /// With [raw] the source is like a RAW: the UI holds level 1 of the pyramid, and the full-size
  /// pixels are attached in the middle of a stroke. Until then only the base is shown, even when
  /// zoomed in. [retouchSeed] makes two of three steps a live retouch stroke, taking turns among
  /// the four tools.
  ///
  /// With [maskDragSeed] the slider step drags the strength of the local adjustment whose mask hint
  /// is shown, or the exposure if none is. During the drag the mask hint is a whole image only, and
  /// after release its tiles are swapped in together. It takes no additional random numbers.
  Future<void> session(
    int seed, {
    bool raw = false,
    bool retouchSeed = false,
    bool maskSeed = false,
    bool maskDragSeed = false,
    bool maskPanSeed = false,
    bool gateSeed = false,
    String? restore,
    int steps = _steps,
  }) async {
    // Run once first, so that things shared by the process and never released, such as the
    // placeholder sampler image, do not count as leaks.
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(start(restore: restore));
    warm.view(2);
    await warm.quiet(what: 'warmup');
    SourcePixels? px;
    ui.Image? level;
    if (raw) {
      final own = px = await sourcePixelsOf(image);
      level = await pyramidLevelFromPixels(warm.shaders, own, 1);
      SourcePixels.attach(level, null);
      addTearDown(() {
        SourcePixels.attach(level!, null);
        level.dispose();
        px!.release();
      });
    }
    await warm.dispose();

    final live = LiveImages(traces: const bool.fromEnvironment('LEAK_TRACES'));
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns;
    final h = await ViewportHarness.create(
      image: level ?? image,
      display: _display,
      idleEdge: 130,
      draggingEdge: 70,
      fullSource: !raw,
    );
    // With gateSeed, the brush component has Auto Mask parameters.
    final first = start(restore: restore);
    final s = RandomEditSession(seed, gateSeed ? withAutoMask(first) : first, w: _w, h: _h);
    final rnd = math.Random(seed * 7919 + 1);
    // Some properties of live strokes (display coordinates, mask hint, waiting after release) use
    // another random sequence, so that the main sequence of edits stays the same.
    final rnd2 = math.Random(seed * 104729 + 7);
    // Seeds for the mask hint toggle it and switch its local adjustment at random, with a sequence
    // of their own.
    final rnd3 = math.Random(seed * 15485863 + 11);
    var maskToggles = 0, maskViewsChecked = 0, maskDrags = 0;
    // The seed for pan → undo → drag uses another random sequence for the waits of those steps.
    final rnd4 = math.Random(seed * 32452843 + 13);
    var panBacks = 0;
    // Seeds for history restore: how often the picture checked at rest had an active history
    // restore.
    var restoreChecks = 0;
    // Seeds for history restore: number of strokes with a live session while a history restore was
    // active, and how many of them painted in its own mask.
    var restoreSessions = 0, restoreOwn = 0;
    var zoom = 1.0;
    var center = const Offset(0.5, 0.5);
    var interrupted = 0, checked = 0, maxTiles = 0, lives = 0;
    var withDisplay = 0, withMask = 0, masksChecked = 0, keptTraces = 0, retouches = 0, heals = 0;
    var clones = 0, histories = 0, spotsThenNext = 0;
    // Whether the pixels are attached, and whether that happened in the middle of a stroke.
    var attached = !raw, attachedInStroke = false;
    final unpromoted0 = LiveSession.debugUnpromoted;
    // Time since the last commit that was undone at once (see check).
    final sinceUndone = Stopwatch();

    String where(int i) =>
        'seed $seed, step $i (${s.log.isEmpty ? 'start' : s.log.last})\n'
        'last edits: ${s.log.skip(math.max(0, s.log.length - 14)).join(' → ')}';

    // Whenever the preview reports that it is complete, it shows the current document.
    String? violation;
    final sub = h.container.listen(viewportRenderProvider, (_, st) {
      if (st.complete && !identical(st.shownDoc, h.doc)) violation ??= 'the preview reports complete but does not show the current document (after ${s.log.length} edits)';
    });

    h.setDoc(s.doc);
    h.view(zoom, center);

    // Spot heal: the stroke is committed without a source and renders skip it. Here its source
    // arrives two steps later, while other steps go on, or at the latest before a check. If the
    // stroke is gone from the current document (undone), the result is dropped. For every other
    // stroke nothing is found, and it is removed from all history entries, as
    // `DocumentNotifier.rewriteHistory` does.
    //
    // Writing back works as in `SpotHealResolver`: one result everywhere, in the current retouch
    // layers and in every snapshot. A snapshot that a history brush created from an earlier entry
    // may still hold the stroke without a source, and a stroke that is only in a snapshot gets its
    // source too.
    final spotsPending = <(NodeId, int)>[];
    var stepNow = 0, spots = 0, spotsGone = 0, spotsResolved = 0, spotsInSnapshots = 0;
    void resolveSpots({bool all = false}) {
      // Seeds for retouch: before a check, every stroke of the current document (retouch layers and
      // snapshots) without a source gets one, including those that came back by redo or were added
      // by random edits.
      if (all && retouchSeed) {
        for (final id in s.doc.pendingSpotHeals) {
          if (!spotsPending.any((e) => e.$1 == id)) spotsPending.add((id, stepNow));
        }
      }
      for (final e in [...spotsPending]) {
        if (!all && e.$2 > stepNow) continue;
        spotsPending.remove(e);
        final id = e.$1;
        if (!s.doc.hasPendingSpotHeal(id)) continue;
        // A snapshot in the history has this stroke without a source, taken before the source
        // arrived, so writing back has to change the snapshots too.
        if (s.history.any((d) => d.snapshots.values.any((v) => v is HistorySnapshot && v.retouch.readableStrokes.any(
            (r) => r.id == id && r.data is SpotHealData && (r.data as SpotHealData).isPending)))) {
          spotsInSnapshots++;
        }
        final gone = (seed + spotsGone + spotsResolved).isEven;
        final offset = Vec2(34.0 + 9 * (spotsResolved % 5), -28.0 + 11 * (spotsResolved % 4));
        EditDocument f(EditDocument d) => gone ? d.withoutPendingSpotHeal(id) : d.withSpotHealOffset(id, offset);

        for (var k = 0; k < s.history.length; k++) {
          s.history[k] = f(s.history[k]);
        }
        s.doc = s.history[s.at];
        gone ? spotsGone++ : spotsResolved++;
        s.log.add(gone ? 'no source found for the spot heal: removed' : 'spot heal source written back');
        h.setDoc(s.doc);
      }
    }

    Future<void> check(int i) async {
      // At rest no trace should be on screen. Spot heals without a source keep theirs, so let their
      // searches finish first.
      resolveSpots(all: true);
      if (retouchSeed) {
        expect(s.doc.pendingSpotHeals, isEmpty, reason: '${where(i)}: some spot heals have no source (retouch layers or snapshots)');
      }
      await h.quiet(what: where(i));
      expect(violation, isNull, reason: where(i));
      await h.expectShowsCurrent(where(i));
      if (s.doc.locals.any((l) => l.effect is HistoryRestoreEffect && DocGraphBuilder.localApplies(l, s.doc))) {
        restoreChecks++;
      }
      // Seeds for the mask hint: the shown hint matches the cold render of the current document. If
      // that local adjustment has no mask to show (deleted, all components off), there is no image
      // at all.
      final ml = h.state.maskLocal;
      if (maskSeed && ml != null) {
        if (DocGraphBuilder.build(s.doc, maskLocal: ml).maskEnd.containsKey(ml)) {
          await h.expectMaskShows(s.doc, ml, '${where(i)}: mask hint');
          maskViewsChecked++;
        } else {
          expect(h.state.maskTiles.isEmpty && h.state.maskBase == null, isTrue, reason: '${where(i)}: no mask to show, but there is an image');
        }
      }
      // A stroke undone right after commit: both changes fall into the same turn, so the preview
      // never saw a document with the stroke, and the trace kept at release is removed by its own
      // check a second later (or at once when the document changes again). Being at rest waits only
      // 200 ms, so wait for that check. Such traces exist only when the session was not ready at
      // release.
      while (h.state.liveTraces.isNotEmpty && sinceUndone.isRunning && sinceUndone.elapsedMilliseconds < 1500) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      sinceUndone.stop();
      // Fallback to the trace: at rest no trace is on screen.
      expect(h.state.liveTraces, isEmpty, reason: '${where(i)}: a trace is still there (${h.notifier.debugBusy})');
      maxTiles = math.max(maxTiles, h.state.tiles.length);
      checked++;
    }

    /// Placement for a history brush: sometimes with a snapshot already in the document, sometimes
    /// with a new one from an earlier history entry that is written together with the stroke, as
    /// the overlay does for the first use of a history source.
    BrushStrokePlacement historyPlacement() {
      final snaps = [for (final e in s.doc.snapshots.entries) if (e.value is HistorySnapshot) e.key];
      if (snaps.isNotEmpty && rnd2.nextBool()) return placeHistory(snaps[rnd2.nextInt(snaps.length)]);
      // In a retouch seed with spot heals waiting for their source, take the snapshot from the
      // current entry. The stroke in it has no source yet, so writing back has to change the
      // snapshot too.
      final from = retouchSeed && spotsPending.isNotEmpty ? s.history[s.at] : s.history[rnd2.nextInt(s.at + 1)];
      return placeHistory(
        NodeId('h_live_$histories'),
        snapshot: HistorySnapshot(
          label: 'live',
          at: DateTime.utc(2026, 12, 1).add(Duration(minutes: histories)),
          fromRevision: from.revision,
          develop: from.develop,
          retouch: from.retouch,
        ),
      );
    }

    /// Paints a live stroke. Returns false when the document has no brush component and nothing was
    /// done.
    ///
    /// With [attachNow] the full-size pixels are attached in the middle of the stroke.
    Future<bool> liveStroke({bool attachNow = false}) async {
      final at = retouchSeed ? null : s.brushTarget();
      if (!retouchSeed && at == null) return false;
      // One of three strokes is a retouch stroke, with the same calls, another placement (in a
      // retouch layer) and no mask hint. In retouch seeds all are.
      final retouch = retouchSeed || rnd2.nextInt(3) == 0;
      if (retouch) retouches++;
      // Half of the strokes have the mask hint, as with the overlay switch on; the preview renders
      // it. For other strokes it is off before they start.
      final masked = !retouch && rnd2.nextBool();
      if (masked) withMask++;
      h.notifier.showMask(masked ? at!.local : null);
      // Kinds of retouch strokes, chosen without more random numbers so that other steps stay the
      // same. Every second one is a heal, which does not give a result per frame: it shows the
      // trace and replaces the result whenever one is ready. The margin estimated before the stroke
      // is sometimes 0, so the range has to grow. Every third one is a spot heal, which opens no
      // session, shows only the trace and commits a stroke without a source. Retouch seeds take
      // turns among clone, history brush, heal and spot heal.
      final kind = !retouch
          ? null
          : retouchSeed
          ? const ['clone', 'history', 'heal', 'spot'][(retouches - 1) % 4]
          : retouches % 3 == 0
          ? 'spot'
          : retouches.isEven
          ? 'heal'
          : 'clone';
      final spot = kind == 'spot';
      if (spot) spots++;
      final heal = kind == 'heal';
      if (heal) heals++;
      final history = kind == 'history';
      if (history) histories++;
      if (kind == 'clone') clones++;
      final offset = retouch ? Vec2(20.0 + rnd2.nextInt(60), -40.0 + rnd2.nextInt(80)) : Vec2.zero;
      final intent = spot
          ? LiveBrushIntent(placeSpot(), traceOnly: true)
          : heal
          ? LiveBrushIntent(placeHeal(offset), lags: true, retouchReach: heals.isEven ? 0 : 24)
          : history
          ? LiveBrushIntent(historyPlacement())
          : retouch
          ? LiveBrushIntent(placeClone(offset))
          : LiveBrushIntent(placeInto(at!.local, at.comp), mask: masked ? LiveMaskTarget(at.local) : null);
      // Pass display coordinates along like the overlay, and sometimes not, like other callers.
      // Where the trace is drawn does not matter here, so convert as if the document had no
      // geometry.
      final display = rnd2.nextInt(6) != 0;
      if (display) withDisplay++;
      final unpromoted = LiveSession.debugUnpromoted;
      // Touched a brush stroke with a color gate (`LiveGateTouched`): this stroke has no session
      // anymore, so do not wait for it.
      final gateTouches = LiveSession.debugGateTouches;
      // Sometimes prepare ahead (brush selected some time before the stroke), sometimes open the
      // session when it starts.
      if (rnd.nextBool()) {
        h.notifier.liveArm(intent);
        await Future<void>.delayed(Duration(milliseconds: rnd.nextInt(120)));
      }
      h.scheduler.interactionBegan();
      final p = h.notifier.liveStart(intent);
      final points = 3 + rnd.nextInt(44);
      final stroke = s.liveStroke(points);
      for (var k = 0; k < points;) {
        k = math.min(points, k + 1 + rnd.nextInt(12));
        final part = strokePrefix(stroke, k);
        if (display) {
          const c2d = 40 / _w;
          h.notifier.liveUpdate(
            part,
            display: [for (var j = 0; j < part.points.length; j++) Offset(part.points[j].x * c2d, part.points[j].y * c2d)],
            displayWidth: 2 * part.radius * c2d,
          );
        } else {
          h.notifier.liveUpdate(part);
        }
        if (attachNow && !attached) {
          // Background decode is done: the pixels are attached to the same image, whose handle and
          // identity stay, and it can render full size from now on.
          attached = attachedInStroke = true;
          s.log.add('full-size pixels attached while painting');
          SourcePixels.attach(level!, px);
          h.setFullSource(true);
        }
        // A frame: sometimes wait for it, sometimes the next point follows at once.
        if (rnd.nextInt(3) == 0 && LiveSession.debugGateTouches == gateTouches) {
          await h.liveFrame();
        } else {
          await pumpFrame();
          await Future<void>.delayed(Duration(milliseconds: rnd.nextInt(25)));
        }
        final e = rnd.nextInt(30);
        if (e == 0) {
          // The viewport changes on the way.
          zoom = const [1.0, 2.0, 4.0][rnd.nextInt(3)];
          center = Offset(0.2 + 0.6 * rnd.nextDouble(), 0.2 + 0.6 * rnd.nextDouble());
          s.log.add('zoom ×$zoom while painting');
          h.view(zoom, center);
        } else if (e == 1) {
          // The document changes on the way (develop is changed elsewhere).
          s.commit('develop changed while painting', s.doc.copyWith(develop: s.doc.develop.copyWith(exposure: s.doc.develop.exposure + 0.07)));
          h.setDoc(s.doc);
        }
      }
      if (restore != null &&
          (h.notifier.debugLiveSession?.affects ?? false) &&
          s.doc.locals.any((l) => l.effect is HistoryRestoreEffect && DocGraphBuilder.localApplies(l, s.doc))) {
        restoreSessions++;
        if (!retouch && s.doc.localById(at!.local)?.effect is HistoryRestoreEffect) restoreOwn++;
      }
      final end = rnd.nextInt(10);
      if (end < 2) {
        h.notifier.liveCancel();
        s.log.add('live stroke: cancelled');
      } else {
        final fin = strokeCommitted(stroke);
        h.notifier.liveCommit(fin);
        s.commit('live stroke ($points points)', p.apply(s.doc, fin));
        h.setDoc(s.doc);
        lives++;
        // Retouch seeds: the source arrives only after five steps. Meanwhile a history brush can
        // create a snapshot from an entry that has the stroke without a source.
        if (spot) spotsPending.add((fin.id, stepNow + (retouchSeed ? 5 : 2)));
        if (end == 2) {
          // Undo right after commit.
          s.at -= 1;
          s.doc = s.history[s.at];
          s.log.add('undone at once');
          h.setDoc(s.doc);
          sinceUndone
            ..reset()
            ..start();
        }
      }
      h.scheduler.interactionEnded();
      if (h.state.liveTraces.isNotEmpty) keptTraces++;
      if (masked && end > 2 && rnd2.nextBool()) {
        // Mask hint: what is shown after release (the promoted images, swapped into the viewport
        // with their keys) matches the cold render of the committed mask. Strokes that were not
        // promoted (only the trace at release, or other request properties) keep their last frame
        // until a normal render replaces it, so they are not compared.
        await h.quiet(what: '${where(s.log.length)}: after the live stroke');
        if (h.state.maskLocal == at!.local && LiveSession.debugUnpromoted == unpromoted) {
          await h.expectMaskShows(s.doc, at.local, '${where(s.log.length)}: mask hint after release');
          masksChecked++;
        }
      }
      if (rnd.nextInt(4) == 0) h.notifier.liveArm(null);
      return true;
    }

    /// Zoomed in with the mask hint in tiles: pans until only some tiles stay visible, undoes a
    /// stroke that touches only tiles outside the viewport and drags the exposure, all without
    /// waiting. After release (the document is that of the last preview) it pans back and checks.
    ///
    /// Returns false when this is not possible, for example without a local adjustment that has a
    /// brush component.
    Future<bool> panUndoDrag(int i) async {
      final l = s.editableLocals.where((l) => l.components.any((c) => c is BrushComponent)).firstOrNull;
      if (l == null) return false;
      const z = 4.0, c0 = Offset(0.5, 0.5);
      final lod = h.displayLod(s.doc, z);
      if (lod >= h.notifier.baseLodFor(s.doc, dragging: false)) return false;
      final v0 = h.visibleAt(s.doc, lod, z).toSet();
      Offset? away;
      var v1 = <TileId>{};
      search:
      for (var dy = -14; dy <= 14; dy++) {
        for (var dx = -14; dx <= 14; dx++) {
          final c = Offset(0.5 + dx / 100, 0.5 + dy / 100);
          final v = h.visibleAt(s.doc, lod, z, c).toSet();
          if (v.length < v0.length && v0.containsAll(v)) {
            away = c;
            v1 = v;
            break search;
          }
        }
      }
      if (away == null) return false;
      // The sample document has no geometry: output layer pixels × 2^lod are C.
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, lod);
      final k = (1 << lod).toDouble();
      final off = v0.difference(v1).map(layer.rectOf).where((r) => r.right - r.left >= 60 && r.bottom - r.top >= 60).firstOrNull;
      if (off == null) return false;
      final box = ui.Rect.fromLTRB((off.left + 22) * k, (off.top + 22) * k, (off.right - 22) * k, (off.bottom - 22) * k);
      final before = s.doc;
      final st = walkStroke(
        rnd4.nextInt(1 << 30),
        Vec2(box.center.dx, box.center.dy),
        within: box,
        id: s.id('s'),
        points: 16,
        radius: 4 * k,
        step: 2 * k,
      );
      final comp = l.components.whereType<BrushComponent>().first.id;
      s.commit('stroke outside the viewport', placeInto(l.id, comp).apply(before, strokeCommitted(st)));
      h.setDoc(s.doc);
      h.notifier.showMask(l.id);
      zoom = z;
      center = c0;
      h.view(z, c0);
      await h.quiet(what: '${where(i)}: centered view');
      center = away;
      h.view(z, away);
      s.commit('pan, undo the stroke outside the viewport', before);
      h.setDoc(s.doc);
      h.setDragging(true);
      var d = before;
      for (var n = 1; n <= 3; n++) {
        d = before.copyWith(develop: before.develop.copyWith(exposure: before.develop.exposure + 0.1 * n));
        h.setDoc(d);
        await Future<void>.delayed(Duration(milliseconds: rnd4.nextInt(40)));
      }
      s.commit('slider released', d);
      h.setDoc(s.doc);
      h.setDragging(false);
      if (rnd4.nextBool()) await Future<void>.delayed(Duration(milliseconds: rnd4.nextInt(300)));
      center = c0;
      s.log.add('pan back');
      h.view(z, c0);
      await check(i);
      panBacks++;
      return true;
    }

    // Seeds for history restore: half of the edits are its own kinds, as in the group for history
    // restore of the cache test, with another random sequence.
    final rnd5 = math.Random(seed * 49979687 + 17);
    final removedRestores = <LocalAdjustment>[];
    var restoreEdits = 0, restoreStrokes = 0;
    var spotWritten = false;
    void writeSnapshotSpot() {
      spotWritten = true;
      s.commit('spot heal in the snapshot written back', s.doc.withSpotHealOffset(_restoreSpot, const Vec2(60, -30)));
    }

    void restoreEdit() {
      restoreEdits++;
      final d = s.doc;
      final mine = [for (final l in d.locals) if (l.effect is HistoryRestoreEffect) l.id];
      final target = mine.isEmpty ? null : mine[rnd5.nextInt(mine.length)];
      EditDocument mapTarget(LocalAdjustment Function(LocalAdjustment l) f) =>
          d.copyWith(locals: [for (final l in d.locals) l.id == target ? f(l) : l]);
      switch (rnd5.nextInt(7)) {
        case 0: // Delete / put back (in the middle).
          if (target != null && rnd5.nextBool()) {
            removedRestores.add(d.localById(target)!);
            s.commit('history restore ${target.value} deleted', d.removeLocal(target));
          } else if (removedRestores.isNotEmpty) {
            final l = removedRestores.removeLast();
            s.commit('history restore ${l.id.value} put back', d.copyWith(locals: [...d.locals]..insert(math.min(1, d.locals.length), l)));
          }
        case 1: // Use another snapshot.
          if (target != null) {
            final snaps = [for (final e in d.snapshots.entries) if (e.value is HistorySnapshot) e.key];
            final next = snaps[rnd5.nextInt(snaps.length)];
            s.commit('snapshot ${target.value} → ${next.value}', mapTarget((l) => l.copyWith(effect: HistoryRestoreEffect(next))));
          }
        case 2: // Change the current develop.
          s.commit('current exposure changed', d.copyWith(develop: d.develop.copyWith(exposure: rnd5.nextDouble() * 2 - 1)));
        case 3: // Add a stroke to its brush.
          if (target != null) {
            final p = Vec2(rnd5.nextDouble() * _w, rnd5.nextDouble() * _h);
            final stroke = strokeOf('s_hr_x${restoreStrokes++}', [p, p + const Vec2(40, 25)], radius: 20 + rnd5.nextDouble() * 30);
            s.commit(
              'stroke added to the brush of ${target.value}',
              mapTarget((l) {
                final i = l.components.indexWhere((c) => c is BrushComponent);
                if (i < 0) return l.addComponent(BrushComponent(id: NodeId('c_hr_x$restoreStrokes'), strokes: [stroke]));
                final b = l.components[i] as BrushComponent;
                return l.updateComponent(b.id, (_) => b.copyWith(strokes: [...b.strokes, stroke]));
              }),
            );
          }
        case 4: // Write back the spot heal in the snapshot (only the first time has something to write).
          writeSnapshotSpot();
        case 5 || 6: // Undo / redo.
          s.undoRedo();
      }
    }

    for (var i = 1; i <= steps; i++) {
      stepNow = i;
      resolveSpots();
      // Seeds for history restore: halfway through, write back the spot heal in the snapshot if
      // that has not happened yet.
      if (restore != null && !spotWritten && i == steps ~/ 2) {
        writeSnapshotSpot();
        h.setDoc(s.doc);
      }
      if (maskPanSeed && i % 5 == 3 && await panUndoDrag(i)) continue;
      final n = rnd.nextInt(100);
      // Pixels not attached yet: attach them in the middle of the first stroke after a third of the
      // steps, or in a later step when the document has no brush component.
      final attachNow = !attached && i > steps ~/ 3;
      // Retouch seeds: two of three steps are a stroke, the others keep their usual shares.
      final liveNow = retouchSeed ? n % 3 != 0 : n < 12;
      // The last step was a spot heal whose source has not arrived: this step goes on as usual.
      if (spotsPending.isNotEmpty) spotsThenNext++;
      // Seeds for the mask hint: about every fourth step toggles it or shows another local
      // adjustment, reported as the overlay does when the selection or the switch changes.
      if (maskSeed && rnd3.nextInt(4) == 0) {
        final ids = [for (final l in s.doc.locals) if (!l.isPlaceholder) l.id];
        final pick = ids.isEmpty || rnd3.nextInt(3) == 0 ? null : ids[rnd3.nextInt(ids.length)];
        h.notifier.showMask(pick);
        s.log.add('mask hint → ${pick?.value}');
        maskToggles++;
      }
      if ((liveNow || attachNow) && await liveStroke(attachNow: attachNow)) {
        // Live stroke.
      } else if (n < 52) {
        final before = s.doc;
        if (restore != null && rnd5.nextBool()) {
          restoreEdit();
        } else {
          s.step();
        }
        if (!identical(s.doc, before)) h.setDoc(s.doc);
      } else if (n < 67) {
        zoom = const [1.0, 1.4, 2.0, 2.6, 4.0, 5.0][rnd.nextInt(6)];
        center = Offset(0.2 + 0.6 * rnd.nextDouble(), 0.2 + 0.6 * rnd.nextDouble());
        s.log.add('zoom ×$zoom');
        h.view(zoom, center);
      } else if (n < 82) {
        center = Offset(0.15 + 0.7 * rnd.nextDouble(), 0.15 + 0.7 * rnd.nextDouble());
        s.log.add('pan');
        h.view(zoom, center);
      } else if (n < 92) {
        // Drag a slider: several changes during the drag (preview and tiles follow), then the last
        // value at release.
        s.log.add('drag a slider');
        h.setDragging(true);
        final base = s.doc;
        var d = base;
        // Seeds that change the mask during a drag: drag the strength of the local adjustment whose
        // mask hint is shown.
        final ml = maskDragSeed ? h.state.maskLocal : null;
        final mLocal = ml == null ? null : base.localById(ml);
        final dragMask = mLocal != null && !mLocal.isPlaceholder;
        if (dragMask) {
          s.log.add('drags the strength of ${ml!.value}');
          maskDrags++;
        }
        for (var k = 0, m = 3 + rnd.nextInt(4); k < m; k++) {
          d = dragMask
              ? base.updateLocal(ml!, (l) => l.copyWith(amount: (l.amount - 0.12 * (k + 1)).clamp(0.05, 1.0)))
              : base.copyWith(develop: base.develop.copyWith(exposure: base.develop.exposure + 0.1 * (k + 1)));
          h.setDoc(d);
          await Future<void>.delayed(Duration(milliseconds: rnd.nextInt(45)));
        }
        s.commit('slider released', d);
        h.setDoc(s.doc);
        h.setDragging(false);
      } else {
        // Brush interaction: pointer down … up, which commits a stroke.
        s.log.add('brush interaction');
        h.scheduler.interactionBegan();
        await Future<void>.delayed(Duration(milliseconds: 10 + rnd.nextInt(90)));
        final before = s.doc;
        s.brush();
        if (!identical(s.doc, before)) h.setDoc(s.doc);
        h.scheduler.interactionEnded();
      }
      // Then go on at once, wait a little (half rendered), or wait until at rest and check.
      final w = rnd.nextInt(100);
      if (w < 42) {
        interrupted++;
      } else if (w < 86) {
        interrupted++;
        await Future<void>.delayed(Duration(milliseconds: 1 + rnd.nextInt(80)));
      } else {
        await check(i);
      }
    }
    await check(steps);
    if (raw) expect(attachedInStroke, isTrue, reason: 'seed $seed: the full-size pixels were not attached in the middle of a stroke (no brush component in the document?)');
    if (maskSeed) {
      expect(maskToggles, greaterThanOrEqualTo(8), reason: 'seed $seed: toggled the mask hint only $maskToggles times');
      expect(maskViewsChecked, greaterThanOrEqualTo(3), reason: 'seed $seed: checked the mask hint at rest only $maskViewsChecked times');
    }
    if (maskDragSeed) expect(maskDrags, greaterThanOrEqualTo(2), reason: 'seed $seed: dragged a mask only $maskDrags times');
    if (restore != null) {
      expect(restoreEdits, greaterThanOrEqualTo(5), reason: 'seed $seed: only $restoreEdits edits of history restore');
      expect(restoreChecks, greaterThanOrEqualTo(3), reason: 'seed $seed: only $restoreChecks checks with an active history restore');
      expect(restoreSessions, greaterThanOrEqualTo(3), reason: 'seed $seed: only $restoreSessions live sessions with an active history restore');
      expect(restoreOwn, greaterThanOrEqualTo(1), reason: 'seed $seed: no live stroke painted in the mask of a history restore');
      // ignore: avoid_print
      print('seed $seed: $restoreSessions live sessions with an active history restore, $restoreOwn of them painting in its mask');
      expect(spotWritten, isTrue);
    }
    if (maskPanSeed) expect(panBacks, greaterThanOrEqualTo(3), reason: 'seed $seed: only $panBacks runs of pan, undo, drag a slider, pan back');
    if (retouchSeed) {
      for (final (name, n) in [('clone', clones), ('history brush', histories), ('heal', heals), ('spot heal', spots)]) {
        expect(n, greaterThanOrEqualTo(5), reason: 'seed $seed: $name has only $n strokes');
      }
      expect(spotsThenNext, greaterThan(0), reason: 'seed $seed: no step went on before the source of a spot heal arrived');
      expect(spotsInSnapshots, greaterThan(0), reason: 'seed $seed: no spot heal was in a snapshot when its source was written back (strokes without a source in snapshots are not tested)');
      expect(s.doc.pendingSpotHeals, isEmpty, reason: 'seed $seed: some spot heals still have no source at the end (retouch layers or snapshots)');
    }
    final traceFrames = h.notifier.debugTraceFrames;

    // At the end nothing leaks.
    sub.close();
    final scheduler = h.scheduler;
    await h.dispose();
    expect(scheduler.debugActiveTasks, 0, reason: 'the scheduler still has tasks');
    expect(scheduler.debugWaiting, 0, reason: 'some tasks still wait at a checkpoint');
    expect(DocRenderExecutor.debugLiveRuns, runs0, reason: 'some renders are still running');
    expect(GpuPacer.debugOutstanding, 0, reason: 'the pacer still has outstanding marks');
    await live.settle();
    expect(live.created, greaterThan(100));
    expect(live.count, 0, reason: '${live.count} image handles not disposed (of ${live.created} created)\n${live.describe()}');
    // ignore: avoid_print
    print('seed $seed: $steps steps ($lives live strokes committed; $retouches retouch strokes (clone $clones, history brush $histories, heal $heals, spot heal $spots: source written back $spotsResolved, not found $spotsGone,'
        ' $spotsThenNext steps before the source arrived, $spotsInSnapshots also in a snapshot when written back); $withDisplay with display coordinates, $traceFrames frames with a trace, trace kept at release'
        ' $keptTraces times; $withMask with the mask hint, $masksChecked compared; mask hint toggled $maskToggles times and checked $maskViewsChecked times at rest'
        '${maskDragSeed ? ', $maskDrags drags that change a mask' : ''};'
        ' not promoted ${LiveSession.debugUnpromoted - unpromoted0} times'
        '${raw ? '; pixels attached in the middle of a stroke' : ''}), $interrupted steps went on before the render was done; $checked checks,'
        ' at most $maxTiles tiles on screen;'
        ' ${live.created} image handles created');
  }

  for (final (seed, coarse, ringLimit) in [(1, true, false), (2, false, true), (3, true, true)]) {
    test('random edits / zoom / pan with interruptions (seed $seed, coarser tiles during a drag ${coarse ? 'on' : 'off'},'
        ' prefetch limit ${ringLimit ? 'default' : 'none'}): the picture at rest matches the cold render, nothing leaks', () async {
      ViewportRenderNotifier.dragCoarserTiles = coarse;
      ViewportRenderNotifier.prefetchMaxTileMs = ringLimit ? maxTileMsDefault : double.infinity;
      await session(seed);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('random edits / zoom / pan with interruptions (seed 4, source like a RAW: full-size pixels attached in the middle of a stroke):'
      ' the picture at rest matches the cold render, nothing leaks', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(4, raw: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('random edits / zoom / pan with interruptions (seed 5, retouch strokes: clone, history brush, heal and spot heal in turn):'
      ' the picture at rest matches the cold render, nothing leaks', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(5, retouchSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  for (final (seed, coarse) in [(7, true), (8, false)]) {
    test('random edits / zoom / pan with interruptions (seed $seed, mask hint toggled and switched at random, coarser tiles during a drag ${coarse ? 'on' : 'off'}):'
        ' picture and mask hint at rest match the cold render, nothing leaks', () async {
      ViewportRenderNotifier.dragCoarserTiles = coarse;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
      await session(seed, maskSeed: true);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('random edits / zoom / pan with interruptions (seed 16, mask hint toggled and switched at random, the slider drags the strength of the shown local adjustment,'
      ' coarser tiles during a drag): picture and mask hint at rest match the cold render, nothing leaks', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(16, maskSeed: true, maskDragSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('random edits / zoom / pan with interruptions (seed 17, mask hint, every few steps: pan until only some tiles stay visible, undo a stroke outside the viewport,'
      ' drag the exposure, all without waiting, and pan back after release): picture and mask hint at rest match the cold render, nothing leaks', () async {
    ViewportRenderNotifier.dragCoarserTiles = false;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(17, maskSeed: true, maskPanSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  for (final (seed, masks) in [(9, false), (13, true)]) {
    test('random edits / zoom / pan with interruptions (seed $seed, brush component with a color gate${masks ? ', mask hint toggled at random' : ', retouch strokes'}):'
        ' the picture at rest matches the cold render, nothing leaks', () async {
      ViewportRenderNotifier.dragCoarserTiles = true;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
      await session(seed, maskSeed: masks, retouchSeed: !masks, gateSeed: true);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('random edits / zoom / pan with interruptions (seed 6, retouch strokes, source like a RAW: full-size pixels attached in the middle of a retouch stroke):'
      ' the picture at rest matches the cold render, nothing leaks', () async {
    ViewportRenderNotifier.dragCoarserTiles = false;
    ViewportRenderNotifier.prefetchMaxTileMs = double.infinity;
    await session(6, raw: true, retouchSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  // History restore: half of the edits are its own kinds (add / delete, another snapshot, current
  // develop, a stroke in its brush, a spot heal in the snapshot written back, undo / redo), the
  // rest is as usual, including live strokes in its mask, with parametric brushes and with retouch
  // tools. Seed 21 uses two levels of nested snapshots.
  for (final (seed, doc, coarse) in [(20, 'restore', true), (21, 'nested', false)]) {
    test('random edits / zoom / pan with interruptions (seed $seed, history restore "$doc", coarser tiles during a drag ${coarse ? 'on' : 'off'}):'
        ' the picture at rest matches the cold render, nothing leaks', () async {
      ViewportRenderNotifier.dragCoarserTiles = coarse;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
      await session(seed, restore: doc, steps: 2 * _steps);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
