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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/input/stroke_gestures.dart' show StrokeOwnership;
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart' show DocGraphBuilder;
import 'package:e4pix/retouch/retouch_overlay.dart';
import 'package:e4pix/retouch/retouch_runtime.dart' show retouchRuntimeFor;
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/live_trace_layer.dart';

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
    dir = Directory.systemTemp.createTempSync('e4pix_retouch_live_');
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

  testWithDir('⑧ 污点修复：松手之后 overlay 马上卸载，源点照样搜到、写回', (tester) async {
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
    expect(pending(), isTrue, reason: '提交的是没有源点的一笔');
    // Alternate between real async work (GPU, readback) and the microtasks queued in the fake clock
    // zone.
    for (var i = 0; i < 3000 && pending(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(pending(), isFalse, reason: 'overlay 卸载了，源点照样写回');
    expect(doc().retouchStrokes.single.id, id);
    expect(searches, 1);
    expect(c.read(documentProvider).history.last.doc.retouchStrokes.single.data, doc().retouchStrokes.single.data);
  });

  testWithDir('① 仿制：涂抹中交给预览区的每个版本与提交的是同一笔；先 liveCommit、再提交进文档；overlay 不画示意', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier)
      ..setBrush(RetouchToolKind.clone, const RetouchBrush(radius: 0.02, hardness: 0.8))
      ..setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    expect(vp.armed, isNull, reason: '取样之后、第一笔之前偏移还没有定：没有可备的');

    final g = await begin(tester);
    expect(vp.strokes, hasLength(1));
    final live = vp.strokes.single;
    expect(live.intent.placement.local, isNull, reason: '修饰的一笔不属于哪个局部调整');
    expect(live.intent.mask, isNull);
    final primary = Theme.of(tester.element(find.byType(RetouchOverlay))).colorScheme.primary;
    expect(live.intent.traceColor, primary.withValues(alpha: 0.25), reason: '笔迹用范围示意的颜色（主题色 25%），不是蒙版提示的红色');
    expect(live.intent.traceColor, retouchTraceColor(primary));
    expect(live.updates, hasLength(9), reason: '落点 + 每个移动事件各交一次');
    expect(live.updates.first.points.length, 1, reason: '落下那一刻就交了落点（不等拖动阈值）');
    expect(live.displays.last, hasLength(9), reason: '连同显示坐标的点：真实结果出不来的帧里预览区画笔迹');
    expect(live.displays.last!.first, _down);
    expect(live.displayWidths.last, closeTo(2 * 0.02 * 400, 1e-9));
    expect(doc().retouchStrokes, isEmpty);

    await g.up();
    await tester.pump();
    final rs = doc().retouchStrokes.single;
    final s = rs.stroke;
    expect(vp.log.where((e) => e == 'commit'), hasLength(1));
    expect(identical(live.committed, s), isTrue, reason: '交给预览区的和进文档的是同一个对象');
    expect(live.docAtCommit!.retouchStrokes, isEmpty, reason: 'liveCommit 的时候文档里还没有这一笔');
    expect(live.rejected, isFalse);
    expect(rs.toolId, 'clone');
    expect((rs.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300), reason: '偏移 = 源点 − 落点');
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

  testWithDir('② 提前备：对齐之后才报、之后每一笔同一个偏移；重新取样又不报；历史画笔选了源就报；修复不报；卸载时收回', (tester) async {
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
    expect(vp.armed, isNotNull, reason: '对齐之后：把会话备好');
    // What is announced in advance has the trace color too, since the preview area may use it
    // directly at the pointer down.
    expect(vp.armed!.traceColor, vp.strokes.single.intent.traceColor);
    expect(vp.armed!.traceColor, isNotNull);
    final key = vp.armed!.placement.key;
    expect(key, vp.strokes.single.intent.placement.key, reason: '备的就是刚才那一笔用的偏移');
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

  testWithDir('③ 历史画笔：第一次用这个源时快照与这一笔一起写进文档；放法给出的就是提交的文档', (tester) async {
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
    expect(again.retouch.layers.single.id, doc().retouch.layers.single.id, reason: '新建的那一层的 id 是放法里定好的');
    expect(c.read(documentProvider).history.last.labelKeys, [RetouchToolKind.history.titleKey]);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('③b 历史画笔：跳回去之后选后面一条作源，第一笔把源快照引用的快照一起写进文档；撤销一次一起撤掉', (tester) async {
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

  testWithDir('③d 历史画笔：备好之后源被改写了（快照的 id 不变）：重新报，这一笔写进文档的是改写后的快照', (tester) async {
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

  testWithDir('③c 历史画笔：当前文档里已有同 id 的快照时不换（那一份可能更新）', (tester) async {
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

  group('③d 快照的早晚', () {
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

    testWithDir('源引用的快照比现在晚（时钟往回调过、别的设备上改的）：新快照晚于它们，写进文档之后引用都能用', (tester) async {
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
      expect(DocGraphBuilder.localApplies(sub.locals.single, sub), isTrue, reason: '里面的恢复历史画面');
      expect(retouchRuntimeFor('history')!.canRender(sub.retouchStrokes.single, sub), isTrue, reason: '里面的历史记录画笔');
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('引用的都比现在早、没有引用：就是现在', (tester) async {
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

  testWithDir('②′ 改大小、硬度：仿制、历史记录画笔不重新报（备好的会话留着）；修复只在要读的外圈变了时重新报', (tester) async {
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
      expect(vp.arms, arms, reason: '${t.name}：放法没有变');
      expect(identical(vp.armed, armed), isTrue, reason: t.name);
    }

    tool.value = RetouchToolKind.heal;
    await to(RetouchToolKind.heal, 0.02, 0.8);
    expect(vp.armed!.retouchReach, 32);
    final arms = vp.arms;
    await to(RetouchToolKind.heal, 0.0205, 0.4);
    expect(vp.arms, arms, reason: '外圈没有变');
    await to(RetouchToolKind.heal, 0.04, 0.4);
    expect(vp.arms, arms + 1);
    expect(vp.armed!.retouchReach, greaterThan(32));
    tool.value = null;
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('④ 修复走实时会话（结果不逐帧：lags，带着估的外圈），对齐之后提前报；污点修复只出笔迹（traceOnly）、提交没有源点的一笔', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier)
      ..setBrush(RetouchToolKind.heal, const RetouchBrush(radius: 0.02, hardness: 0.8))
      ..setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.heal);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    expect(vp.armed, isNull, reason: '取样之后、第一笔之前偏移还没有定：没有可备的');
    var g = await begin(tester);
    final live = vp.strokes.single;
    expect(live.intent.placement.local, isNull);
    expect(live.intent.lags, isTrue, reason: '修复的结果不逐帧：预览区先出笔迹，结果算完一次换一次');
    // The brush radius is 0.02 × 800 = 16 C pixels and the ring of the membrane 0.5 × 16 + 4 = 12:
    // together 28, rounded up to a multiple of 16.
    expect(live.intent.retouchReach, 32);
    expect(live.intent.traceColor, isNotNull);
    expect(live.updates, hasLength(9), reason: '落点 + 每个移动事件各交一次');
    expect(live.displays.last, hasLength(9));
    expect(doc().retouchStrokes, isEmpty);
    await g.up();
    await tester.pump();
    final rs = doc().retouchStrokes.single;
    expect(rs.toolId, 'heal');
    expect((rs.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300), reason: '偏移 = 源点 − 落点');
    expect(vp.log.where((e) => e == 'commit'), hasLength(1));
    expect(identical(live.committed, rs.stroke), isTrue, reason: '交给预览区的和进文档的是同一个对象');
    expect(live.docAtCommit!.retouchStrokes, isEmpty, reason: 'liveCommit 的时候文档里还没有这一笔');
    expect(live.intent.placement.apply(live.docAtCommit!, rs.stroke).retouchStrokes.single, rs);
    for (final (i, u) in live.updates.indexed) {
      expect(u.id, rs.stroke.id);
      expect(u.radius, rs.stroke.radius);
      expect(u.points.length, i + 1);
    }
    await tester.pump();
    // Once aligned it is announced, with the same offset and ring.
    expect(vp.armed, isNotNull, reason: '对齐之后：把会话备好');
    expect(vp.armed!.lags, isTrue);
    expect(vp.armed!.retouchReach, 32);
    expect(vp.armed!.placement.key, live.intent.placement.key);

    tool.value = RetouchToolKind.spotHeal;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull, reason: '污点修复没有可备的：不报');
    final n = vp.strokes.length;
    g = await begin(tester, pointer: 2, at: const Offset(80, 60));
    // Spot heal also sends every point, but shows only the trace and opens no session (traceOnly).
    // The overlay draws no indicator of its own.
    expect(vp.strokes, hasLength(n + 1), reason: '污点修复的一笔也交给预览区（它画笔迹）');
    expect(vp.strokes.last.intent.traceOnly, isTrue);
    expect(vp.strokes.last.intent.lags, isFalse);
    expect(vp.strokes.last.intent.traceColor, isNotNull);
    await g.up();
    await tester.pump();
    expect(doc().retouchStrokes.last.toolId, 'spotHeal');
    expect((doc().retouchStrokes.last.data as SpotHealData).isPending, isTrue, reason: '提交的是没有源点的一笔');
    expect(vp.log.where((e) => e == 'commit'), hasLength(2), reason: '先告诉预览区这一笔定了（它留着笔迹），再提交');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('⑤ 放弃 → liveCancel、不提交；画到一半被卸载 / 换了工具：认定了的照样 liveCommit + 提交', (tester) async {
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
    expect(c.read(retouchToolProvider).alignedOffset, isNull, reason: '放弃的一笔不定下对齐偏移');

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
    expect(doc().retouchStrokes, hasLength(1), reason: '之后的抬起不再产生笔画');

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

  testWithDir('⑥ 半径按第一个点处的局部尺度（透视）：涂抹中每个版本的半径相同', (tester) async {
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
    expect((atFirst - atMid).abs(), greaterThan(0.05), reason: '这份透视下两处的尺度确实不同');
    expect(s.radius, closeTo(atFirst, 1e-6));
    for (final u in vp.strokes.single.updates) {
      expect(u.radius, s.radius);
    }
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('⑦ 只读：不走实时会话，什么都不提交', (tester) async {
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

  testWithDir('⑦ 补 落笔之后文档变成只读：拒绝提交的一笔不定对齐偏移、不挪取样点', (tester) async {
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
    expect(identical(c.read(documentProvider).doc, before), isTrue, reason: '只读：没有提交');
    expect(vp.strokes.last.rejected, isTrue);
    expect(c.read(retouchToolProvider).alignedOffset, isNull, reason: '没有提交的一笔不定下对齐偏移');
    expect(c.read(retouchToolProvider).source, const Vec2(600, 120), reason: '取样点不动');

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

  group('⑨ 从几何定义域之外落笔、再走进来', () {
    // Strong barrel correction (k1 = −0.3): the four corners of the output have no preimage. The
    // stroke goes inward along the diagonal from the top left corner, and the sampler drops its
    // first points.
    const lens = DocumentGeometry(lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3));
    const start = Offset(2, 2), step = Offset(6, 4.5);
    const moves = 24;
    final refFile = File(p.join('test', 'fixtures', 'retouch_outside_start', 'head_a2bba7e.json'));
    final record = Platform.environment['E4PIX_RECORD_OUTSIDE'] == '1';

    /// The first display position with a preimage among the pointer down and the moves, which is
    /// the first point the sampler keeps.
    Offset firstInside(EditDocument d) {
      final chain = d.chain;
      final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: _size);
      for (var i = 0; i <= moves; i++) {
        final pos = start + step * i.toDouble();
        if (chain.toCanonical(view.displayToOutput(pos)) != null) {
          expect(i, greaterThan(3), reason: '落点和头几个点应当在定义域之外');
          return pos;
        }
      }
      fail('这一笔没有走进定义域');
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
          // E4PIX_RECORD_OUTSIDE=1 recorded the reference into fixtures. It was meant only for the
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
          expect(got[k], want[k], reason: '$k 与改之前不同');
        }
        for (final k in meta.keys) {
          expect(meta[k], want[k], reason: '$k 与改之前不同');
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
        expect(want['radius']! as double, closeTo(atMid, 1e-6), reason: '改之前按中间那个点');
        expect(atFirst / atMid, greaterThan(1.5), reason: '这份几何下两处的尺度确实不同');

        // The preview area opens at the first point inside, like for a stroke that starts there,
        // and every version sent is a prefix of the committed stroke. The trace (points in display
        // coordinates) starts at that point. The release calls liveCommit once with the committed
        // stroke, and nothing is given up or refused.
        final live = vp.strokes.single;
        expect(vp.log.where((e) => e == 'start'), hasLength(1));
        expect(vp.log.where((e) => e == 'commit'), hasLength(1));
        expect(vp.log.where((e) => e == 'cancel' || e == 'rejected'), isEmpty);
        expect(identical(live.committed, s), isTrue, reason: '交给预览区的和进文档的是同一个对象');
        expect(live.docAtCommit!.retouchStrokes, isEmpty);
        expect(live.updates.first.points.length, 1, reason: '第一个落进来的点就交了（不等下一个）');
        expect(live.updates, hasLength(s.points.length), reason: '落进来之后每个点交一次');
        for (final u in live.updates) {
          expect(u.id, s.id);
          expect(u.radius, s.radius);
        }
        expect(live.displays.first!.first, inside, reason: '笔迹从第一个落进来的点开始');
        expect(live.displays.last, hasLength(s.points.length));
        expect(live.intent.placement.apply(live.docAtCommit!, s).retouchStrokes.single, rs);
        expect(live.intent.traceOnly, tool == RetouchToolKind.spotHeal);
        expect(live.intent.lags, tool == RetouchToolKind.heal);
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWithDir('整笔都在定义域之外：不开、不提交；走进来之后放弃：liveCancel、不提交', (tester) async {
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

  test('⑧ 笔迹层照给的颜色画：修饰的笔迹是主题色 25%，没有给颜色的（局部画笔）仍是蒙版提示的颜色', () async {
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
        expect(got[k], closeTo(want[k], 3), reason: '$why 通道 $k：$got 对 $want');
      }
    }

    final tint = retouchTraceColor(const Color(0xFF2196F3));
    expect(tint.a, closeTo(0.25, 1e-6));
    near(await at(LiveTrace(pts, w, color: tint), 40, 30), rgba(tint), '修饰的笔迹');
    near(await at(LiveTrace(pts, w), 40, 30), rgba(kTraceColor), '局部画笔的笔迹');
    expect((await at(LiveTrace(pts, w, color: tint), 40, 40))[3], 0, reason: '离折线超过半个宽度的地方没有');
  });
}
