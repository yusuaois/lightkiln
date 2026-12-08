// 仿制、历史画笔涂抹中的画面（阶段 7c）：修饰工具的 overlay 把「到目前为止的这一笔」交给预览区的调度
// （`ViewportRenderNotifier` 的 live* 接口，与局部画笔同一套），画面上是真实的结果。这里看 overlay 这一头
// （预览区那一头在 viewport_live_stroke_test.dart「修饰笔画」，会话本身在 render/v2/live_session_test.dart）：
//
// ① 仿制：落笔 → liveStart；每个点 → liveUpdate，交出去的每个版本与松手时提交的是**同一笔**（id、半径、硬度，点是
//    提交的那一笔的前缀）；抬起 → 先 liveCommit、再提交进文档（那一刻文档里还没有这一笔）；提交的修饰笔画就是
//    liveStart 返回的放法放进去的那一条（取样偏移 = 源 − 落点）；overlay 自己不画示意；
// ② 提前备：取样之后、第一笔之前偏移还没有定，不报（那一笔落笔时现开）；对齐之后报，之后每一笔用的是同一个偏移；
//    重新取样又不报（修复与仿制共用取样：同样不报）；历史画笔选了历史源就报；overlay 卸载时收回；
// ③ 历史画笔：第一次用这个源时放法把快照一起写进文档（与涂抹中每帧的画面同一份文档）；
// ④ 修复（7c 第二个会话）也走实时会话，只是结果不逐帧（放法之外带着 `lags` 和估的外圈 `retouchReach`）；
//    对齐之后提前报。污点修复（第三个会话）同样逐点交给预览区，但只出笔迹（`traceOnly`），提交没有源点的一笔；
// ⑤ 放弃（认定之前第二根手指、指针取消）→ liveCancel，不提交；画到一半被卸载 / 换了工具 → 认定了的照样
//    liveCommit + 提交；
// ⑥ 半径按第一个点处的局部尺度（透视下各处尺度不同：涂抹中每帧的宽度不能跟着变）；
// ⑦ 只读：不走实时会话，什么都不提交；
// ⑧ 污点修复：松手之后 overlay 马上卸载，源点照样搜到、写回——写回由 `SpotHealResolver` 做，与 overlay 的生命周期
//    无关（真的解析器、真的执行器和搜索）。
//
// 真实控件、真实手势、真实 DocumentNotifier；预览区的调度换成只记调用的替身（helpers/fake_viewport.dart）。
// 显示坐标 × 2 = C 坐标（没有几何时）。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/retouch/retouch_overlay.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/live_trace_layer.dart';

import 'helpers/doc_v2_samples.dart' show photoLikeSource;
import 'helpers/fake_viewport.dart';
import 'helpers/render_helpers.dart' show loadShaderRegistry;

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

  RetouchOverlayPainter painter(WidgetTester tester) =>
      tester.widget<CustomPaint>(find.byType(CustomPaint).last).painter! as RetouchOverlayPainter;

  /// 落下、移动 [moves] 次（每次 12 px：三次就过了拖动阈值）。不抬起
  Future<TestGesture> begin(WidgetTester tester, {int moves = 8, int pointer = 1, Offset at = _down}) async {
    final g = await tester.startGesture(at, kind: PointerDeviceKind.touch, pointer: pointer);
    await tester.pump();
    for (var i = 0; i < moves; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    return g;
  }

  testWidgets('⑧ 污点修复：松手之后 overlay 马上卸载，源点照样搜到、写回', (tester) async {
    // 这一条要真的解析器、执行器和搜索：另建一个容器，给它源图和 shader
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
    // 假时钟的区域里等不到真的 isolate：打分就地算（结果相同）
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);
    var searches = 0;
    c.read(spotHealResolverProvider.notifier).debugOnSearched = (_, _) => searches++;
    await open(tester);
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.spotHeal);
    await tester.pumpWidget(_host(c, tool));
    final g = await begin(tester, moves: 4);
    await g.up();
    // 松手之后马上卸载（换了工具 / 收起了修饰面板）
    tool.value = null;
    await tester.pump();
    expect(find.byType(RetouchOverlay), findsNothing);
    final id = doc().retouchStrokes.single.id;
    bool pending() => (doc().retouchStrokes.single.data as SpotHealData).isPending;
    expect(pending(), isTrue, reason: '提交的是没有源点的一笔');
    // 真实的异步（GPU、读回）与假时钟区里排着的微任务交替走
    for (var i = 0; i < 3000 && pending(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(pending(), isFalse, reason: 'overlay 卸载了，源点照样写回');
    expect(doc().retouchStrokes.single.id, id);
    expect(searches, 1);
    expect(c.read(documentProvider).history.last.doc.retouchStrokes.single.data, doc().retouchStrokes.single.data);
  });

  testWidgets('① 仿制：涂抹中交给预览区的每个版本与提交的是同一笔；先 liveCommit、再提交进文档；overlay 不画示意', (tester) async {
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
    expect(painter(tester).stroke, isNull, reason: 'overlay 自己不画这一笔的示意');
    expect(painter(tester).waiting, isEmpty);

    await g.up();
    await tester.pump();
    final rs = doc().retouchStrokes.single;
    final s = rs.stroke;
    expect(vp.log.where((e) => e == 'commit'), hasLength(1));
    expect(identical(live.committed, s), isTrue, reason: '交给预览区的和进文档的是同一个对象');
    expect(live.docAtCommit!.retouchStrokes, isEmpty, reason: 'liveCommit 的时候文档里还没有这一笔');
    expect(live.rejected, isFalse);
    expect(painter(tester).waiting, isEmpty, reason: '松手之后没有等着画面的示意：画面上已经是真实结果');
    expect(rs.toolId, 'clone');
    expect((rs.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300), reason: '偏移 = 源点 − 落点');
    // 放法放进去的就是这一条：把同一笔交给 liveStart 返回的放法，得到内容相同的文档
    final again = live.intent.placement.apply(live.docAtCommit!, s);
    expect(again.retouchStrokes.single, rs);
    // 提交的笔画：C 坐标 = 显示 × 2；笔刷大小 2% × 800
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

  testWidgets('② 提前备：对齐之后才报、之后每一笔同一个偏移；重新取样又不报；历史画笔选了源就报；修复不报；卸载时收回', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();
    expect(vp.armed, isNull);

    // 第一笔定下对齐偏移
    var g = await begin(tester);
    await g.up();
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNotNull, reason: '对齐之后：把会话备好');
    // 提前报的那一份也带着笔迹的颜色：落笔时预览区可能直接用它（会话是按它开的）
    expect(vp.armed!.traceColor, vp.strokes.single.intent.traceColor);
    expect(vp.armed!.traceColor, isNotNull);
    final key = vp.armed!.placement.key;
    expect(key, vp.strokes.single.intent.placement.key, reason: '备的就是刚才那一笔用的偏移');
    expect(vp.armOwner, isNotNull);

    // 第二笔从别处落下：偏移不变（取样点跟着光标走）
    g = await begin(tester, at: const Offset(60, 220), pointer: 2);
    expect(vp.strokes.last.intent.placement.key, key);
    await g.up();
    await tester.pump();
    final strokes = doc().retouchStrokes.toList();
    expect(strokes, hasLength(2));
    expect((strokes[1].data as OffsetToolData).offset, (strokes[0].data as OffsetToolData).offset);

    // 重新取样：偏移又没有定
    c.read(retouchToolProvider.notifier).setSource(const Vec2(100, 500));
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);

    // 修复：与仿制共用取样，刚重新取样、偏移还没有定——同样不报（对齐之后报，见 ④）
    tool.value = RetouchToolKind.heal;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);

    // 历史画笔：没有历史源时不报；选了就报
    tool.value = RetouchToolKind.history;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);
    c.read(historyPanelProvider.notifier).selectBrushSource(0);
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNotNull);
    final snapId = c.read(historyPanelProvider).brushSource!.snapshotId;
    expect(vp.armed!.placement.key, ('retouch', 'history', snapId));

    // 卸载：收回
    tool.value = null;
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);
    expect(vp.log.last, 'disarm');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('③ 历史画笔：第一次用这个源时快照与这一笔一起写进文档；放法给出的就是提交的文档', (tester) async {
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

  testWidgets('④ 修复走实时会话（结果不逐帧：lags，带着估的外圈），对齐之后提前报；污点修复只出笔迹（traceOnly）、提交没有源点的一笔', (tester) async {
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
    // 笔的半径 0.02 × 800 = 16 个 C 像素，膜的外圈 0.5 × 16 + 4 = 12：28，向上取到 16 的整倍数
    expect(live.intent.retouchReach, 32);
    expect(live.intent.traceColor, isNotNull);
    expect(live.updates, hasLength(9), reason: '落点 + 每个移动事件各交一次');
    expect(live.displays.last, hasLength(9));
    expect(painter(tester).stroke, isNull, reason: 'overlay 自己不画这一笔的示意');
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
    expect(painter(tester).waiting, isEmpty, reason: '松手之后没有等着画面的示意：由预览区留着结果和笔迹');
    for (final (i, u) in live.updates.indexed) {
      expect(u.id, rs.stroke.id);
      expect(u.radius, rs.stroke.radius);
      expect(u.points.length, i + 1);
    }
    await tester.pump();
    // 对齐之后：提前报，同一个偏移、同样的外圈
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
    // 污点修复（阶段 7c 第三段）：同样逐点交给预览区，但只出笔迹、不开会话（traceOnly）；overlay 自己不画示意
    expect(vp.strokes, hasLength(n + 1), reason: '污点修复的一笔也交给预览区（它画笔迹）');
    expect(vp.strokes.last.intent.traceOnly, isTrue);
    expect(vp.strokes.last.intent.lags, isFalse);
    expect(vp.strokes.last.intent.traceColor, isNotNull);
    expect(painter(tester).stroke, isNull, reason: 'overlay 自己不画这一笔的示意');
    await g.up();
    await tester.pump();
    expect(doc().retouchStrokes.last.toolId, 'spotHeal');
    expect((doc().retouchStrokes.last.data as SpotHealData).isPending, isTrue, reason: '提交的是没有源点的一笔');
    expect(vp.log.where((e) => e == 'commit'), hasLength(2), reason: '先告诉预览区这一笔定了（它留着笔迹），再提交');
    expect(painter(tester).waiting, isEmpty);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('⑤ 放弃 → liveCancel、不提交；画到一半被卸载 / 换了工具：认定了的照样 liveCommit + 提交', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
    final tool = ValueNotifier<RetouchToolKind?>(RetouchToolKind.clone);
    await tester.pumpWidget(_host(c, tool));
    await tester.pump();

    // 认定之前第二根手指落下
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

    // 指针被取消
    g = await begin(tester, moves: 6, pointer: 3);
    await g.cancel();
    await tester.pump();
    expect(vp.strokes.last.cancelled, isTrue);
    expect(doc().retouchStrokes, isEmpty);

    // 画到一半换了工具（同一个 overlay）：这一笔画到这里为止，按原来的工具提交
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

    // 画到一半 overlay 被卸载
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

  testWidgets('⑥ 半径按第一个点处的局部尺度（透视）：涂抹中每个版本的半径相同', (tester) async {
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

  testWidgets('⑦ 只读：不走实时会话，什么都不提交', (tester) async {
    await open(tester);
    // 文档的源图网格与这张图对不上：只读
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
