// The picture while painting with clone and the history brush. The overlay of the retouch tools
// passes the stroke so far to the scheduling of the preview area (the live* interface of
// `ViewportRenderNotifier`, shared with the local brush), so the screen shows the real result. This
// file covers the overlay side; see viewport_live_stroke_test.dart for the preview area and
// render/v2/live_session_test.dart for the session.
//
// - Clone: the pointer down calls liveStart and every point liveUpdate. Every version sent is a
//   prefix of the committed stroke, with the same id, radius and hardness. The release calls
//   liveCommit first and then commits to the document. The committed stroke is the one that the
//   placement returned by liveStart puts in, with offset = source − pointer down. The overlay draws
//   no indicator of its own.
// - Prepare in advance: between sampling and the first stroke the offset is unknown, so nothing is
//   announced and the session opens at the pointer down. Once aligned it is announced, and every
//   later stroke uses the same offset. Sampling again stops this. The history brush announces once
//   a source is chosen. Unmounting the overlay withdraws it.
// - History brush: at the first use of a source, the placement writes the snapshot into the
//   document together with the stroke. Snapshots referenced by the source snapshot are written too,
//   found transitively in the document of that history entry, so that history brush strokes inside
//   it work after a jump back. One undo removes the stroke and the snapshots. An existing snapshot
//   with the same id is not replaced. When the source is rewritten after preparing (spot heal
//   results), it is announced again and the rewritten one is committed.
// - Heal uses a live session too, but its result does not update every frame (`lags`, with the
//   estimated ring in `retouchReach`). Spot heal also sends every point, but shows only the trace
//   (`traceOnly`) and commits a stroke without a source.
// - Giving up (second finger before confirmation, pointer cancel) calls liveCancel and commits
//   nothing. When the overlay is unmounted or the tool changes in the middle of a stroke, a
//   confirmed stroke is still committed.
// - The radius follows the local scale at the first point. Under a keystone the scale varies, and
//   the width must not change from frame to frame.
// - Read-only: no live session and no commit. A stroke refused because the document became
//   read-only after the pointer down changes neither the aligned offset nor the sample point.
// - Spot heal: the source is found and written back even if the overlay is unmounted right after
//   the release, since `SpotHealResolver` does it.
// - A stroke that starts outside the domain of the geometry (an empty corner under strong barrel
//   correction) and then enters it behaves like one that starts at the first point inside. For all
//   four tools the committed stroke equals the reference in every item except the radius, which now
//   follows the first point inside instead of the middle point. Do not record the reference
//   (fixtures/retouch_outside_start/head_a2bba7e.json) again, since the rule for the radius has
//   changed. A stroke entirely outside commits nothing.
//
// Real widgets, gestures and DocumentNotifier. A stand-in that only records calls replaces the
// scheduling of the preview area (helpers/fake_viewport.dart). Display coordinates × 2 = C
// coordinates when there is no geometry.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/input/stroke_gestures.dart' show StrokeOwnership;
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart' show DocGraphBuilder;
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_runtime.dart' show retouchRuntimeFor;
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/live_trace_layer.dart';

import 'helpers/doc_v2_samples.dart' show photoLikeSource;
import 'helpers/fake_viewport.dart';
import 'helpers/render_helpers.dart' show loadShaderRegistry;
import 'helpers/temp_dir.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _down = Offset(100, 150);

Widget _host(ProviderContainer c, ValueNotifier<RetouchToolKind?> tool) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 400,
          height: 300,
          child: InteractiveViewer(
            maxScale: 8,
            panEnabled: false,
            child: ValueListenableBuilder<RetouchToolKind?>(
              valueListenable: tool,
              builder: (_, t, _) =>
                  t == null ? const SizedBox.expand() : RetouchOverlay(imageDisplaySize: _size, tool: t),
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// Deletes the temp folder at the end of the test, still inside the fake clock zone (see
  /// [deleteTempDirIn]).
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });
  late FakeViewport vp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_retouch_live_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        viewportRenderProvider.overrideWith(FakeViewport.new),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    vp = FakeViewport.of(c)..docNow = () => c.read(documentProvider).doc;
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester, {DocumentGeometry geometry = DocumentGeometry.identity}) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(EditDocument(source: _grid, geometry: geometry));
  }

  EditDocument doc() => c.read(documentProvider).doc!;

  /// Pointer down and [moves] moves of 12 px each (three exceed the drag threshold). Does not
  /// release.
  Future<TestGesture> begin(WidgetTester tester, {int moves = 8, int pointer = 1, Offset at = _down}) async {
    final g = await tester.startGesture(at, kind: PointerDeviceKind.touch, pointer: pointer);
    await tester.pump();
    for (var i = 0; i < moves; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    return g;
  }

  testWithDir('spot heal: the source is found and written back even if the overlay is unmounted right after the release', (tester) async {
    // This case needs the real resolver, executor and search: a separate container with a source
    // image and shaders.
    late ShaderRegistry shaders;
    late ui.Image image;
    await tester.runAsync(() async {
      shaders = await loadShaderRegistry();
      image = await photoLikeSource(_grid.width, _grid.height, seed: 9, sensorNoise: 3);
    });
    addTearDown(image.dispose);
    c.dispose();
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        viewportRenderProvider.overrideWith(FakeViewport.new),
        previewSourceProvider.overrideWith((ref) => image),
        shaderRegistryProvider.overrideWith((ref) => shaders),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.listen(spotHealResolverProvider, (_, _) {});
    vp = FakeViewport.of(c)..docNow = () => c.read(documentProvider).doc;
    // The fake clock zone cannot wait for a real isolate, so score in place, with the same result.
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);
    var searches = 0;
    c.read(spotHealResolverProvider.notifier).debugOnSearched = (_, _) => searches++;
    await open(tester);
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.spotHeal);
    await tester.pumpWidget(_host(c, tool));
    final g = await begin(tester, moves: 4);
    await g.up();
    // Unmount right after the release (tool changed or retouch panel closed).
    tool.value = null;
    await tester.pump();
    expect(find.byType(RetouchOverlay), findsNothing);
    final id = doc().retouchStrokes.single.id;
    bool pending() => (doc().retouchStrokes.single.data as SpotHealData).isPending;
    expect(pending(), isTrue, reason: 'the committed stroke has no source');
    // Alternate between real async work (GPU, readback) and the microtasks queued in the fake clock
    // zone.
    for (var i = 0; i < 3000 && pending(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(pending(), isFalse, reason: 'the source is written back although the overlay is unmounted');
    expect(doc().retouchStrokes.single.id, id);
    expect(searches, 1);
    expect(c.read(documentProvider).history.last.doc.retouchStrokes.single.data, doc().retouchStrokes.single.data);
  });

  testWithDir('clone: every version sent while painting is the committed stroke; liveCommit comes before the commit to the document; the overlay draws no indicator', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier)
      ..setBrush(RetouchToolKind.clone, const RetouchBrush(radius: 0.02, hardness: 0.8))
      ..setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    expect(vp.armed, isNull, reason: 'the offset is unknown between sampling and the first stroke, so there is nothing to prepare');

    final g = await begin(tester);
    expect(vp.strokes, hasLength(1));
    final live = vp.strokes.single;
    expect(live.intent.placement.local, isNull, reason: 'a retouch stroke does not belong to a local adjustment');
    expect(live.intent.mask, isNull);
    final primary = Theme.of(tester.element(find.byType(RetouchOverlay))).colorScheme.primary;
    expect(live.intent.traceColor, primary.withValues(alpha: 0.25), reason: 'the trace uses the range indicator color (theme color at 25%), not the red of the mask hint');
    expect(live.intent.traceColor, retouchTraceColor(primary));
    expect(live.updates, hasLength(9), reason: 'one update for the pointer down and one for every move');
    expect(live.updates.first.points.length, 1, reason: 'the first point is handed over at pointer down, without waiting for the drag threshold');
    expect(live.displays.last, hasLength(9), reason: 'includes the points in display coordinates: the preview area draws the trace in frames without the real result');
    expect(live.displays.last!.first, _down);
    expect(live.displayWidths.last, closeTo(2 * 0.02 * 400, 1e-9));
    expect(doc().retouchStrokes, isEmpty);

    await g.up();
    await tester.pump();
    final rs = doc().retouchStrokes.single;
    final s = rs.stroke;
    expect(vp.log.where((e) => e == 'commit'), hasLength(1));
    expect(identical(live.committed, s), isTrue, reason: 'the preview and the document get the same object');
    expect(live.docAtCommit!.retouchStrokes, isEmpty, reason: 'at liveCommit the document does not have the stroke yet');
    expect(live.rejected, isFalse);
    expect(rs.toolId, 'clone');
    expect((rs.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300), reason: 'offset = source − pointer down');
    // The placement puts in exactly this one: passing the same stroke to the placement returned by
    // liveStart gives a document of equal content.
    final again = live.intent.placement.apply(live.docAtCommit!, s);
    expect(again.retouchStrokes.single, rs);
    // The committed stroke: C coordinates = display × 2, brush size 2% × 800.
    expect(s.radius, closeTo(0.02 * 800, 1e-6));
    expect(s.hardness, 0.8);
    expect(s.points.length, 9);
    for (final (i, u) in live.updates.indexed) {
      expect(u.id, s.id);
      expect(u.radius, s.radius);
      expect(u.hardness, s.hardness);
      expect(u.points.length, i + 1);
      for (var k = 0; k <= i; k++) {
        expect(u.points.x(k), s.points.x(k));
        expect(u.points.y(k), s.points.y(k));
      }
    }
    expect(c.read(documentProvider).history.last.labelKeys, [RetouchToolKind.clone.titleKey]);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('prepare in advance: announced only once aligned, with the same offset for every later stroke; sampling again stops it; the history brush announces once a source is chosen; heal does not; unmounting withdraws it', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    expect(vp.armed, isNull);

    // The first stroke fixes the aligned offset.
    var g = await begin(tester);
    await g.up();
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNotNull, reason: 'aligned: prepare the session');
    // What is announced in advance has the trace color too, since the preview area may use it
    // directly at the pointer down.
    expect(vp.armed!.traceColor, vp.strokes.single.intent.traceColor);
    expect(vp.armed!.traceColor, isNotNull);
    final key = vp.armed!.placement.key;
    expect(key, vp.strokes.single.intent.placement.key, reason: 'what is prepared is the offset the last stroke used');
    expect(vp.armOwner, isNotNull);

    // The second stroke starts elsewhere with the same offset (the sample point follows the
    // pointer).
    g = await begin(tester, at: const Offset(60, 220), pointer: 2);
    expect(vp.strokes.last.intent.placement.key, key);
    await g.up();
    await tester.pump();
    final strokes = doc().retouchStrokes.toList();
    expect(strokes, hasLength(2));
    expect((strokes[1].data as OffsetToolData).offset, (strokes[0].data as OffsetToolData).offset);

    // Sampling again: the offset is unknown again.
    c.read(retouchToolProvider.notifier).setSource(const Vec2(100, 500));
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);

    // Heal shares the sample point with clone. After sampling again its offset is unknown too, so
    // nothing is announced.
    tool.value = RetouchToolKind.heal;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);

    // History brush: nothing is announced without a history source, only once one is chosen.
    tool.value = RetouchToolKind.history;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);
    c.read(historyPanelProvider.notifier).selectBrushSource(0);
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNotNull);
    expect(vp.armed!.placement.key, ('retouch', 'history', c.read(historyPanelProvider).brushSource));

    // Unmounting withdraws it.
    tool.value = null;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);
    expect(vp.log.last, 'disarm');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('history brush: at the first use of a source its snapshot is written together with the stroke, and the placement gives the committed document', (tester) async {
    await open(tester);
    c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)));
    c.read(historyPanelProvider.notifier).selectBrushSource(0);
    final source = c.read(historyPanelProvider).brushSource!;
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.history);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    final g = await begin(tester);
    final live = vp.strokes.single;
    expect(doc().snapshots, isEmpty);
    await g.up();
    await tester.pump();
    final rs = doc().retouchStrokes.single;
    expect(rs.toolId, 'history');
    expect((rs.data as HistoryToolData).snapshotId, source.snapshotId);
    expect(doc().snapshots[source.snapshotId], source.snapshot);
    expect(identical(live.committed, rs.stroke), isTrue);
    final again = live.intent.placement.apply(live.docAtCommit!, rs.stroke);
    expect(again.snapshots.keys, [source.snapshotId]);
    expect(again.retouch.layers.single.id, doc().retouch.layers.single.id, reason: 'the placement fixes the id of the new layer');
    expect(c.read(documentProvider).history.last.labelKeys, [RetouchToolKind.history.titleKey]);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('history brush: after a jump back with a later entry as source, the first stroke also writes the snapshots the source snapshot references, and one undo removes them all', (tester) async {
    await open(tester);
    const hx = NodeId('h_x');
    final x = HistorySnapshot(label: 'x', at: DateTime.utc(2000), fromRevision: 0, develop: const DevelopParams(exposure: -0.5));
    final ref = RetouchStroke(
      stroke: Stroke(id: const NodeId('s_hx'), radius: 10, points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(60, 10)])),
      toolId: 'history',
      toolVersion: 1,
      data: const HistoryToolData(snapshotId: hx),
    );
    // One entry with a history brush stroke whose source is snapshot h_x in the document, then one
    // that changes the exposure.
    final start = c.read(documentProvider).index;
    c.read(documentProvider.notifier).apply((d) => d.withSnapshot(hx, x).appendRetouchStroke(ref));
    c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)));
    final last = c.read(documentProvider).index;
    // Jump back to the start, with the later entries still there, and choose the last entry as
    // source. The current document has no h_x.
    c.read(historyPanelProvider.notifier).revertTo(start);
    expect(doc().snapshots, isEmpty);
    c.read(historyPanelProvider.notifier).selectBrushSource(last);
    final source = c.read(historyPanelProvider).brushSource!;
    expect(source.referenced.keys, [hx]);
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.history);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    final g = await begin(tester);
    await g.up();
    await tester.pump();
    final d = doc();
    expect(d.snapshots.keys, [source.snapshotId, hx]);
    expect(identical(d.snapshots[hx], x), isTrue);
    // The reference of the history brush stroke inside the source snapshot works, in the document
    // and in the sub-document of the snapshot.
    expect(source.snapshot.retouch.readableStrokes.single.data, const HistoryToolData(snapshotId: hx));
    expect(d.snapshotRefStatus(hx), SnapshotRefStatus.ok);
    expect(d.snapshotDocument(source.snapshotId)!.snapshotRefStatus(hx), SnapshotRefStatus.ok);
    // Second stroke: the snapshots are there, so nothing more is written.
    final g2 = await begin(tester, at: const Offset(60, 220), pointer: 2);
    await g2.up();
    await tester.pump();
    expect(identical(doc().snapshots, d.snapshots), isTrue);
    // Two undos remove both strokes and both snapshots, back to the entry jumped to.
    c.read(documentProvider.notifier).undo();
    expect(doc().snapshots.keys, [source.snapshotId, hx]);
    c.read(documentProvider.notifier).undo();
    expect(doc().snapshots, isEmpty);
    expect(doc().retouchStrokes, isEmpty);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('history brush: when the source is rewritten after preparing, with the same snapshot id, it is announced again and the stroke commits the rewritten snapshot', (tester) async {
    await open(tester);
    final spot = RetouchStroke(
      stroke: Stroke(id: const NodeId('s_spot'), radius: 10, points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(20, 10)])),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final start = c.read(documentProvider).index;
    c.read(documentProvider.notifier).apply((d) => d.appendRetouchStroke(spot));
    c.read(historyPanelProvider.notifier).selectBrushSource(c.read(documentProvider).index);
    c.read(historyPanelProvider.notifier).revertTo(start);
    final source = c.read(historyPanelProvider).brushSource!;
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.history);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    final arms = vp.arms;
    c.read(historyPanelProvider.notifier).followRewrite((d) => d.withSpotHealOffset(spot.id, const Vec2(30, 0)), const {});
    await tester.pump();
    await tester.pump();
    final now = c.read(historyPanelProvider).brushSource!;
    expect(now.snapshotId, source.snapshotId);
    expect(now.snapshot, isNot(source.snapshot));
    expect(vp.arms, arms + 1);
    final g = await begin(tester);
    await g.up();
    await tester.pump();
    expect(doc().snapshots[source.snapshotId], now.snapshot);
    // A rewrite that does not touch the source: not announced again.
    final after = vp.arms;
    c.read(historyPanelProvider.notifier).followRewrite((d) => d.withSpotHealOffset(spot.id, const Vec2(9, 0)), const {});
    await tester.pump();
    await tester.pump();
    expect(identical(c.read(historyPanelProvider).brushSource, now), isTrue);
    expect(vp.arms, after);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('history brush: an existing snapshot with the same id in the document is not replaced, as it may be newer', (tester) async {
    await open(tester);
    const hx = NodeId('h_x');
    final x = HistorySnapshot(label: 'x', at: DateTime.utc(2000), fromRevision: 0, develop: const DevelopParams(exposure: -0.5));
    final ref = RetouchStroke(
      stroke: Stroke(id: const NodeId('s_hx'), radius: 10, points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(60, 10)])),
      toolId: 'history',
      toolVersion: 1,
      data: const HistoryToolData(snapshotId: hx),
    );
    c.read(documentProvider.notifier).apply((d) => d.withSnapshot(hx, x).appendRetouchStroke(ref));
    c.read(historyPanelProvider.notifier).selectBrushSource(c.read(documentProvider).index);
    // After choosing the source, replace h_x in the current document by a newer one.
    final newer = HistorySnapshot(label: 'x', at: DateTime.utc(2000), fromRevision: 1, develop: const DevelopParams(exposure: -0.4));
    c.read(documentProvider.notifier).apply((d) => d.withSnapshot(hx, newer));
    final source = c.read(historyPanelProvider).brushSource!;
    expect(identical(source.referenced[hx], x), isTrue);
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.history);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    final g = await begin(tester);
    await g.up();
    await tester.pump();
    expect(doc().snapshots.keys, [hx, source.snapshotId]);
    expect(identical(doc().snapshots[hx], newer), isTrue);
    await tester.pump(const Duration(seconds: 1));
  });

  group('time order of snapshots', () {
    const hx = NodeId('h_x'), hy = NodeId('h_y');
    final painted = RetouchStroke(
      stroke: Stroke(id: const NodeId('s_hx'), radius: 10, points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(60, 10)])),
      toolId: 'history',
      toolVersion: 1,
      data: const HistoryToolData(snapshotId: hx),
    );
    const restored = LocalAdjustment(id: NodeId('l_hy'), effect: HistoryRestoreEffect(hy));
    HistorySnapshot snap(DateTime at) =>
        HistorySnapshot(label: 'x', at: at, fromRevision: 0, develop: const DevelopParams(exposure: -0.5));

    testWithDir('snapshots referenced by the source are later than now (clock set back, edited on another device): the new snapshot is later than them, and every reference works after the commit', (tester) async {
      await open(tester);
      final later = DateTime.now().toUtc().add(const Duration(hours: 1));
      c.read(documentProvider.notifier).apply(
        (d) => d
            .withSnapshot(hx, snap(later.subtract(const Duration(minutes: 5))))
            .withSnapshot(hy, snap(later))
            .appendRetouchStroke(painted)
            .copyWith(locals: [restored]),
      );
      c.read(historyPanelProvider.notifier).selectBrushSource(c.read(documentProvider).index);
      final source = c.read(historyPanelProvider).brushSource!;
      expect(source.referenced.keys, unorderedEquals([hx, hy]));
      expect(source.snapshot.at, later.add(const Duration(milliseconds: 1)));

      final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.history);
      await tester.pumpWidget(_host(c, tool));
      await tester.pump();
      final g = await begin(tester);
      await g.up();
      await tester.pump();
      final d = doc();
      expect(d.snapshots.keys, unorderedEquals([hx, hy, source.snapshotId]));
      final sub = d.snapshotDocumentWithLocals(source.snapshotId)!;
      expect(sub.snapshots.keys, unorderedEquals([hx, hy]));
      expect(DocGraphBuilder.localApplies(sub.locals.single, sub), isTrue, reason: 'the history restore inside');
      expect(retouchRuntimeFor('history')!.canRender(sub.retouchStrokes.single, sub), isTrue, reason: 'the history brush inside');
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('all references earlier than now, or none: the time is now', (tester) async {
      await open(tester);
      c.read(documentProvider.notifier).apply((d) => d.withSnapshot(hx, snap(DateTime.utc(2000))).appendRetouchStroke(painted));
      final panel = c.read(historyPanelProvider.notifier);
      for (final index in [c.read(documentProvider).index, 0]) {
        final before = DateTime.now().toUtc();
        panel.selectBrushSource(index);
        final at = c.read(historyPanelProvider).brushSource!.snapshot.at;
        expect(at.isBefore(before), isFalse);
        expect(at.isAfter(DateTime.now().toUtc()), isFalse);
      }
      await tester.pump(const Duration(seconds: 1));
    });
  });

  testWithDir('changing size or hardness: clone and the history brush are not announced again and keep the prepared session; heal is announced again only when its ring changes', (tester) async {
    await open(tester);
    final tools = c.read(retouchToolProvider.notifier)..setSource(const Vec2(600, 120));
    c.read(historyPanelProvider.notifier).selectBrushSource(0);
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    // The first stroke fixes the offset.
    final g = await begin(tester);
    await g.up();
    Future<void> to(RetouchToolKind t, double radius, double hardness) async {
      tools.setBrush(t, RetouchBrush(radius: radius, hardness: hardness));
      await tester.pump();
      await tester.pump();
    }

    for (final t in [RetouchToolKind.clone, RetouchToolKind.history]) {
      tool.value = t;
      await to(t, 0.03, 0.5);
      expect(vp.armed, isNotNull, reason: t.name);
      final arms = vp.arms, armed = vp.armed;
      for (final (r, h) in [(0.031, 0.5), (0.06, 0.52), (0.2, 1.0), (0.005, 0.0)]) {
        await to(t, r, h);
      }
      expect(vp.arms, arms, reason: '${t.name}: the placement did not change');
      expect(identical(vp.armed, armed), isTrue, reason: t.name);
    }

    tool.value = RetouchToolKind.heal;
    await to(RetouchToolKind.heal, 0.02, 0.8);
    expect(vp.armed!.retouchReach, 32);
    final arms = vp.arms;
    await to(RetouchToolKind.heal, 0.0205, 0.4);
    expect(vp.arms, arms, reason: 'the ring did not change');
    await to(RetouchToolKind.heal, 0.04, 0.4);
    expect(vp.arms, arms + 1);
    expect(vp.armed!.retouchReach, greaterThan(32));
    tool.value = null;
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('heal uses a live session whose result lags (with the estimated ring), announced once aligned; spot heal shows only the trace (traceOnly) and commits a stroke without a source', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier)
      ..setBrush(RetouchToolKind.heal, const RetouchBrush(radius: 0.02, hardness: 0.8))
      ..setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.heal);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    expect(vp.armed, isNull, reason: 'the offset is unknown between sampling and the first stroke, so there is nothing to prepare');
    var g = await begin(tester);
    final live = vp.strokes.single;
    expect(live.intent.placement.local, isNull);
    expect(live.intent.lags, isTrue, reason: 'the result of heal does not update every frame: the trace comes first, and each finished result replaces it');
    // The brush radius is 0.02 × 800 = 16 C pixels and the ring of the membrane 0.5 × 16 + 4 = 12:
    // together 28, rounded up to a multiple of 16.
    expect(live.intent.retouchReach, 32);
    expect(live.intent.traceColor, isNotNull);
    expect(live.updates, hasLength(9), reason: 'one update for the pointer down and one for every move');
    expect(live.displays.last, hasLength(9));
    expect(doc().retouchStrokes, isEmpty);
    await g.up();
    await tester.pump();
    final rs = doc().retouchStrokes.single;
    expect(rs.toolId, 'heal');
    expect((rs.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300), reason: 'offset = source − pointer down');
    expect(vp.log.where((e) => e == 'commit'), hasLength(1));
    expect(identical(live.committed, rs.stroke), isTrue, reason: 'the preview and the document get the same object');
    expect(live.docAtCommit!.retouchStrokes, isEmpty, reason: 'at liveCommit the document does not have the stroke yet');
    expect(live.intent.placement.apply(live.docAtCommit!, rs.stroke).retouchStrokes.single, rs);
    for (final (i, u) in live.updates.indexed) {
      expect(u.id, rs.stroke.id);
      expect(u.radius, rs.stroke.radius);
      expect(u.points.length, i + 1);
    }
    await tester.pump();
    // Once aligned it is announced, with the same offset and ring.
    expect(vp.armed, isNotNull, reason: 'aligned: prepare the session');
    expect(vp.armed!.lags, isTrue);
    expect(vp.armed!.retouchReach, 32);
    expect(vp.armed!.placement.key, live.intent.placement.key);

    tool.value = RetouchToolKind.spotHeal;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull, reason: 'spot heal has nothing to prepare, so nothing is announced');
    final n = vp.strokes.length;
    g = await begin(tester, pointer: 2, at: const Offset(80, 60));
    // Spot heal also sends every point, but shows only the trace and opens no session (traceOnly).
    // The overlay draws no indicator of its own.
    expect(vp.strokes, hasLength(n + 1), reason: 'a spot heal stroke goes to the preview area too, which draws the trace');
    expect(vp.strokes.last.intent.traceOnly, isTrue);
    expect(vp.strokes.last.intent.lags, isFalse);
    expect(vp.strokes.last.intent.traceColor, isNotNull);
    await g.up();
    await tester.pump();
    expect(doc().retouchStrokes.last.toolId, 'spotHeal');
    expect((doc().retouchStrokes.last.data as SpotHealData).isPending, isTrue, reason: 'the committed stroke has no source');
    expect(vp.log.where((e) => e == 'commit'), hasLength(2), reason: 'the preview area is told first that the stroke is final, so that it keeps the trace, and then it is committed');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('giving up calls liveCancel and commits nothing; when the overlay is unmounted or the tool changes in the middle of a stroke, a confirmed one is still committed', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();

    // A second finger goes down before confirmation.
    var g = await begin(tester, moves: 2);
    final g2 = await tester.startGesture(const Offset(300, 200), kind: PointerDeviceKind.touch, pointer: 7);
    await tester.pump();
    expect(vp.strokes.last.cancelled, isTrue);
    expect(doc().retouchStrokes, isEmpty);
    await g.up();
    await g2.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(doc().retouchStrokes, isEmpty);
    expect(c.read(retouchToolProvider).alignedOffset, isNull, reason: 'a stroke that was given up does not fix the aligned offset');

    // Pointer canceled.
    g = await begin(tester, moves: 6, pointer: 3);
    await g.cancel();
    await tester.pump();
    await tester.pump(StrokeOwnership.leaveWait); // A canceled stroke is discarded only after this wait, in case the app is being left.
    expect(vp.strokes.last.cancelled, isTrue);
    expect(doc().retouchStrokes, isEmpty);

    // The tool changes in the middle of a stroke (same overlay): the stroke ends here and is
    // committed with the old tool.
    g = await begin(tester, moves: 6, pointer: 4);
    final live = vp.strokes.last;
    tool.value = RetouchToolKind.heal;
    await tester.pump();
    await tester.pump();
    var rs = doc().retouchStrokes.single;
    expect(rs.toolId, 'clone');
    expect(identical(live.committed, rs.stroke), isTrue);
    expect(live.docAtCommit!.retouchStrokes, isEmpty);
    expect(rs.stroke.points.length, 7);
    await g.up();
    await tester.pump();
    expect(doc().retouchStrokes, hasLength(1), reason: 'the later release produces no stroke');

    // The overlay is unmounted in the middle of a stroke.
    tool.value = RetouchToolKind.clone;
    await tester.pump();
    await tester.pump();
    g = await begin(tester, moves: 6, pointer: 5, at: const Offset(60, 220));
    final live2 = vp.strokes.last;
    tool.value = null;
    await tester.pump();
    await tester.pump();
    expect(doc().retouchStrokes, hasLength(2));
    rs = doc().retouchStrokes.last;
    expect(identical(live2.committed, rs.stroke), isTrue);
    expect(vp.log.last, 'disarm');
    await g.up();
    await tester.pump(const Duration(seconds: 1));
    expect(doc().retouchStrokes, hasLength(2));
  });

  testWithDir('the radius follows the local scale at the first point (keystone): it is the same in every version while painting', (tester) async {
    const geometry = DocumentGeometry(perspective: PerspectiveParams(topLeftX: 0.12, topRightX: -0.12));
    await open(tester, geometry: geometry);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(500, 300));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    final g = await tester.startGesture(const Offset(80, 60), kind: PointerDeviceKind.touch);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(10, 18));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await g.up();
    await tester.pump();
    final s = doc().retouchStrokes.single.stroke;
    final chain = doc().chain;
    final first = Vec2(s.points.x(0), s.points.y(0));
    final mid = Vec2(s.points.x(5), s.points.y(5));
    final rOut = 0.02 * chain.outputSize.width;
    final atFirst = rOut / chain.similarityAt(first)!.scale;
    final atMid = rOut / chain.similarityAt(mid)!.scale;
    expect((atFirst - atMid).abs(), greaterThan(0.05), reason: 'the scales at the two places do differ under this keystone');
    expect(s.radius, closeTo(atFirst, 1e-6));
    for (final u in vp.strokes.single.updates) {
      expect(u.radius, s.radius);
    }
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('read-only: no live session and no commit', (tester) async {
    await open(tester);
    // The source grid of the document does not match this photo: read-only.
    c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: SourceInfo(1000, 600)));
    expect(c.read(documentProvider).readOnly, isTrue);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    final g = await tester.startGesture(_down, kind: PointerDeviceKind.touch);
    await tester.pump();
    await g.up();
    await tester.pump();
    expect(vp.strokes, isEmpty);
    expect(vp.armed, isNull);
    expect(doc().retouchStrokes, isEmpty);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('the document becomes read-only after the pointer down: the refused stroke neither fixes the aligned offset nor moves the sample point', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    final docs = c.read(documentProvider.notifier);
    const mismatch = EditDocument(source: SourceInfo(1000, 600));

    // First stroke after sampling: a sidecar read again while painting does not match the grid of
    // this photo.
    var g = await begin(tester);
    docs.applyLoaded(mismatch);
    expect(c.read(documentProvider).readOnly, isTrue);
    var before = c.read(documentProvider).doc;
    await g.up();
    await tester.pump();
    expect(identical(c.read(documentProvider).doc, before), isTrue, reason: 'read-only: nothing is committed');
    expect(vp.strokes.last.rejected, isTrue);
    expect(c.read(retouchToolProvider).alignedOffset, isNull, reason: 'a stroke that is not committed does not fix the aligned offset');
    expect(c.read(retouchToolProvider).source, const Vec2(600, 120), reason: 'the sample point does not move');

    // Editable again: this stroke fixes the aligned offset, and the sample point rests at the
    // position matching the end.
    docs.applyLoaded(const EditDocument(source: _grid));
    expect(c.read(documentProvider).readOnly, isFalse);
    await tester.pump();
    g = await begin(tester, pointer: 2);
    await g.up();
    await tester.pump();
    expect(doc().retouchStrokes, hasLength(1));
    final aligned = c.read(retouchToolProvider);
    expect(aligned.alignedOffset, const Vec2(600 - 200, 120 - 300));

    // A stroke refused after alignment: neither the offset nor the sample point moves.
    g = await begin(tester, pointer: 3, at: const Offset(60, 220));
    docs.applyLoaded(mismatch);
    expect(c.read(documentProvider).readOnly, isTrue);
    before = c.read(documentProvider).doc;
    await g.up();
    await tester.pump();
    expect(identical(c.read(documentProvider).doc, before), isTrue);
    expect(vp.strokes.last.rejected, isTrue);
    expect(c.read(retouchToolProvider).alignedOffset, aligned.alignedOffset);
    expect(c.read(retouchToolProvider).source, aligned.source);
    await tester.pump(const Duration(seconds: 1));
  });

  group('starting outside the domain of the geometry and then entering it', () {
    // Strong barrel correction (k1 = −0.3): the four corners of the output have no preimage. The
    // stroke goes inward along the diagonal from the top left corner, and the sampler drops its
    // first points.
    const lens = DocumentGeometry(lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3));
    const start = Offset(2, 2), step = Offset(6, 4.5);
    const moves = 24;
    final refFile = File(p.join('test', 'fixtures', 'retouch_outside_start', 'head_a2bba7e.json'));
    final record = Platform.environment['LIGHTKILN_RECORD_OUTSIDE'] == '1';

    /// The first display position with a preimage among the pointer down and the moves, which is
    /// the first point the sampler keeps.
    Offset firstInside(EditDocument d) {
      final chain = d.chain;
      final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: _size);
      for (var i = 0; i <= moves; i++) {
        final pos = start + step * i.toDouble();
        if (chain.toCanonical(view.displayToOutput(pos)) != null) {
          expect(i, greaterThan(3), reason: 'the pointer down and the first few points must be outside the domain');
          return pos;
        }
      }
      fail('the stroke did not enter the domain');
    }

    Map<String, Object?> strokeJson(RetouchStroke rs) {
      final s = rs.stroke, pts = s.points;
      return {
        'toolId': rs.toolId,
        'toolVersion': rs.toolVersion,
        'data': switch (rs.data) {
          OffsetToolData(:final offset) => {'offset': [offset.x, offset.y]},
          SpotHealData(:final isPending) => {'spotPending': isPending},
          // Snapshot ids differ in every run, so record whether it is the chosen history source
          // (snapshotIsSource in meta).
          HistoryToolData(:final snapshotId) => {'snapshot': snapshotId != null},
          _ => {'other': '${rs.data}'},
        },
        'radius': s.radius,
        'hardness': s.hardness,
        'flow': s.flow,
        'opacity': s.opacity,
        'mode': s.mode.name,
        'x': [for (var k = 0; k < pts.length; k++) pts.x(k)],
        'y': [for (var k = 0; k < pts.length; k++) pts.y(k)],
        'pressure': [...pts.pressure],
        'dt': [...pts.dt],
      };
    }

    for (final tool in RetouchToolKind.values) {
      testWithDir(tool.name, (tester) async {
        await open(tester, geometry: lens);
        final notifier = c.read(retouchToolProvider.notifier);
        notifier.setBrush(tool, const RetouchBrush(radius: 0.02, hardness: 0.75));
        String? snapId;
        switch (tool) {
          case RetouchToolKind.clone || RetouchToolKind.heal:
            notifier.setSource(const Vec2(560, 380));
          case RetouchToolKind.history:
            c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)));
            c.read(historyPanelProvider.notifier).selectBrushSource(0);
            snapId = c.read(historyPanelProvider).brushSource!.snapshotId.value;
          case RetouchToolKind.spotHeal:
            break;
        }
        final toolN = ValueNotifier<RetouchToolKind?>(tool);
        await tester.pumpWidget(_host(c, toolN));
        await tester.pump();
        final before = doc();
        final inside = firstInside(before);
        final g = await tester.startGesture(start, kind: PointerDeviceKind.touch);
        await tester.pump();
        for (var i = 0; i < moves; i++) {
          await g.moveBy(step);
          await tester.pump(const Duration(milliseconds: 8));
        }
        await g.up();
        await tester.pump();
        final rs = doc().retouchStrokes.single;
        final got = strokeJson(rs);
        final h = c.read(documentProvider).history.last;
        final meta = {
          'labelKeys': h.labelKeys,
          'layers': doc().retouch.layers.length,
          'snapshotWritten': snapId != null && doc().snapshots.containsKey(NodeId(snapId)),
          'snapshotIsSource': snapId != null && rs.data == HistoryToolData(snapshotId: NodeId(snapId)),
        };
        if (record) {
          // LIGHTKILN_RECORD_OUTSIDE=1 recorded the reference into fixtures. It was meant only for the
          // code before the rule for the radius changed.
          final all = refFile.existsSync()
              ? (jsonDecode(refFile.readAsStringSync()) as Map<String, Object?>)
              : <String, Object?>{};
          all[tool.name] = {...got, ...meta};
          refFile.parent.createSync(recursive: true);
          refFile.writeAsStringSync(const JsonEncoder.withIndent(' ').convert(all));
          await tester.pump(const Duration(seconds: 1));
          return;
        }
        final want = (jsonDecode(refFile.readAsStringSync()) as Map<String, Object?>)[tool.name]! as Map<String, Object?>;
        // Every item equals the reference except the radius.
        for (final k in got.keys) {
          if (k == 'radius') continue;
          expect(got[k], want[k], reason: '$k differs from the reference');
        }
        for (final k in meta.keys) {
          expect(meta[k], want[k], reason: '$k differs from the reference');
        }
        // The radius now follows the local scale at the first point inside, like a stroke that
        // starts there. The reference used the middle point of the stroke.
        final chain = doc().chain;
        final s = rs.stroke;
        final rOut = 0.02 * chain.outputSize.width;
        final atFirst = rOut / chain.similarityAt(Vec2(s.points.x(0), s.points.y(0)))!.scale;
        final mid = s.points.length ~/ 2;
        final atMid = rOut / chain.similarityAt(Vec2(s.points.x(mid), s.points.y(mid)))!.scale;
        expect(s.radius, closeTo(atFirst, 1e-6));
        expect(want['radius']! as double, closeTo(atMid, 1e-6), reason: 'the reference uses the middle point');
        expect(atFirst / atMid, greaterThan(1.5), reason: 'the scales at the two places do differ under this geometry');

        // The preview area opens at the first point inside, like for a stroke that starts there,
        // and every version sent is a prefix of the committed stroke. The trace (points in display
        // coordinates) starts at that point. The release calls liveCommit once with the committed
        // stroke, and nothing is given up or refused.
        final live = vp.strokes.single;
        expect(vp.log.where((e) => e == 'start'), hasLength(1));
        expect(vp.log.where((e) => e == 'commit'), hasLength(1));
        expect(vp.log.where((e) => e == 'cancel' || e == 'rejected'), isEmpty);
        expect(identical(live.committed, s), isTrue, reason: 'the preview and the document get the same object');
        expect(live.docAtCommit!.retouchStrokes, isEmpty);
        expect(live.updates.first.points.length, 1, reason: 'the first point inside is sent at once, without waiting for the next');
        expect(live.updates, hasLength(s.points.length), reason: 'once inside, every point is sent once');
        for (final u in live.updates) {
          expect(u.id, s.id);
          expect(u.radius, s.radius);
        }
        expect(live.displays.first!.first, inside, reason: 'the trace begins at the first point inside');
        expect(live.displays.last, hasLength(s.points.length));
        expect(live.intent.placement.apply(live.docAtCommit!, s).retouchStrokes.single, rs);
        expect(live.intent.traceOnly, tool == RetouchToolKind.spotHeal);
        expect(live.intent.lags, tool == RetouchToolKind.heal);
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWithDir('a stroke entirely outside the domain opens and commits nothing; giving up after entering it calls liveCancel and commits nothing', (tester) async {
      await open(tester, geometry: lens);
      c.read(retouchToolProvider.notifier).setSource(const Vec2(560, 380));
      final toolN = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
      await tester.pumpWidget(_host(c, toolN));
      await tester.pump();
      // Moves back and forth only in the empty corner.
      var g = await tester.startGesture(start, kind: PointerDeviceKind.touch);
      await tester.pump();
      for (var i = 0; i < 8; i++) {
        await g.moveBy(Offset(i.isEven ? 5 : -5, 1));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g.up();
      await tester.pump();
      expect(vp.strokes, isEmpty);
      expect(doc().retouchStrokes, isEmpty);
      // The pointer is canceled after entering, when the stroke is confirmed.
      g = await tester.startGesture(start, kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      for (var i = 0; i < moves; i++) {
        await g.moveBy(step);
        await tester.pump(const Duration(milliseconds: 8));
      }
      expect(vp.strokes, hasLength(1));
      await g.cancel();
      await tester.pump();
      await tester.pump(StrokeOwnership.leaveWait); // A canceled stroke is discarded only after this wait, in case the app is being left.
      expect(vp.strokes.single.cancelled, isTrue);
      expect(doc().retouchStrokes, isEmpty);
      await tester.pump(const Duration(seconds: 1));
    });
  });

  test('the trace layer uses the given color: the theme color at 25% for retouch strokes, and the mask hint color when none is given (local brush)', () async {
    const w = 10.0;
    final pts = [const Offset(20, 30), const Offset(60, 30), const Offset(60, 70)];
    Future<List<int>> at(LiveTrace t, int x, int y) async {
      final rec = ui.PictureRecorder();
      LiveTracePainter([t]).paint(Canvas(rec), const Size(100, 100));
      final img = await rec.endRecording().toImage(100, 100);
      final bd = (await img.toByteData(format: ui.ImageByteFormat.rawStraightRgba))!;
      img.dispose();
      return [for (var k = 0; k < 4; k++) bd.getUint8((y * 100 + x) * 4 + k)];
    }

    List<int> rgba(Color c) => [(c.r * 255).round(), (c.g * 255).round(), (c.b * 255).round(), (c.a * 255).round()];
    void near(List<int> got, List<int> want, String why) {
      for (var k = 0; k < 4; k++) {
        expect(got[k], closeTo(want[k], 3), reason: '$why channel $k: $got, expected $want');
      }
    }

    final tint = retouchTraceColor(const Color(0xFF2196F3));
    expect(tint.a, closeTo(0.25, 1e-6));
    near(await at(LiveTrace(pts, w, color: tint), 40, 30), rgba(tint), 'trace of a retouch stroke');
    near(await at(LiveTrace(pts, w), 40, 30), rgba(kTraceColor), 'trace of the local brush');
    expect((await at(LiveTrace(pts, w, color: tint), 40, 40))[3], 0, reason: 'nothing more than half the width away from the polyline');
  });
}
