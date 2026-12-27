// The picture while painting with the local brush. The overlay hands the stroke so far to the
// preview scheduler (the live* methods of `ViewportRenderNotifier`), which shows the real result.
// This file tests the overlay. viewport_live_stroke_test.dart tests the preview area,
// render/v2/live_session_test.dart the session.
//
// - Pointer down calls liveStart and every point liveUpdate. Every version handed over is the
//   stroke that is committed later: same id, radius, hardness and opacity, with a prefix of its
//   points. Release calls liveCommit first and then commits to the document, with the placement
//   liveStart returned.
// - The radius uses the local scale at the first point. Under perspective the scale varies, but the
//   width must not change while painting.
// - Mask hint: with the switch on it is updated every frame. With it off it stays hidden, except
//   while painting with a neutral effect.
// - Preparing: a brush in hand reports where a stroke would go, and reports again when the selected
//   component or the mask hint switch changes. A point tool or an unmounted overlay withdraws it,
//   unless another overlay has taken over.
// - Giving up (second finger before the confirmation, pointer canceled) calls liveCancel and
//   commits nothing. A confirmed stroke whose overlay is unmounted is committed.
// - Preset brush (dodge): the first stroke creates a local adjustment, and painting and commit use
//   the same placement and id. Painting again after an undo uses that placement again.
// - A refused commit (read-only, document unchanged) calls liveCancelCommitted.
// - A brush on a history restore works like any other, live session included.
// - Changing the size or hardness does not report again.
//
// Uses real controls, gestures and DocumentNotifier. The preview scheduler is a stand-in that
// records calls (helpers/fake_viewport.dart). Display coordinates × 2 = C without geometry.

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/input/stroke_gestures.dart' show StrokeOwnership;
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/sections/local/preset_brush_section.dart';
import 'package:e4pix/widgets/preview/live_trace_layer.dart';

import 'helpers/fake_viewport.dart';
import 'helpers/temp_dir.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _down = Offset(100, 150);
const _localId = NodeId('l_brush');

Widget _host(ProviderContainer c, {Widget overlay = const LocalMaskOverlay(imageDisplaySize: _size), ValueNotifier<bool>? show}) =>
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 400,
              height: 300,
              // The structure of the preview area: the overlay is inside an InteractiveViewer.
              // While a brush is in hand, one finger does not pan and two still zoom.
              child: InteractiveViewer(
                maxScale: 8,
                panEnabled: false,
                child: show == null
                    ? overlay
                    : ValueListenableBuilder<bool>(
                        valueListenable: show,
                        builder: (_, v, _) => v ? overlay : const SizedBox.expand(),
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
    dir = Directory.systemTemp.createTempSync('e4pix_live_stroke_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        viewportRenderProvider.overrideWith(FakeViewport.new),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    // The expectations below are written for a brush size of 0.03.
    c.read(brushSettingsProvider.notifier).setRadius(0.03);
    vp = FakeViewport.of(c)..docNow = () => c.read(documentProvider).doc;
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  /// Opens a photo with one local adjustment and an empty brush component. [params] are the
  /// parameters of its effect, neutral when empty.
  Future<void> open(
    WidgetTester tester, {
    Map<String, double> params = const {'exposure': 1},
    DocumentGeometry geometry = DocumentGeometry.identity,
    bool select = true,
    LocalEffect? effect,
    Map<NodeId, Snapshot> snapshots = const {},
  }) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        geometry: geometry,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: effect ?? ParamsEffect(LocalParamValues(params)),
          ),
        ],
        snapshots: snapshots,
      ),
    );
    if (select) c.read(selectedLocalIdProvider.notifier).set(_localId);
  }

  List<Stroke> strokes([NodeId id = _localId]) =>
      c.read(documentProvider).doc!.localById(id)!.components.whereType<BrushComponent>().expand((b) => b.strokes).toList();

  /// Pointer down and [moves] moves of 12 px each (three exceed the drag threshold). Does not
  /// release.
  Future<TestGesture> begin(WidgetTester tester, {int moves = 8, int pointer = 1, Offset step = const Offset(12, 0)}) async {
    final g = await tester.startGesture(_down, kind: PointerDeviceKind.touch, pointer: pointer);
    await tester.pump();
    for (var i = 0; i < moves; i++) {
      await g.moveBy(step);
      await tester.pump(const Duration(milliseconds: 8));
    }
    return g;
  }

  testWithDir('① 涂抹中交给预览区的每个版本与提交的是同一笔；先 liveCommit、再提交进文档', (tester) async {
    await open(tester);
    c.read(brushSettingsProvider.notifier)
      ..setHardness(0.4)
      ..setFlow(0.6);
    await tester.pumpWidget(_host(c));
    await tester.pump();

    final g = await begin(tester);
    expect(vp.strokes, hasLength(1));
    final live = vp.strokes.single;
    expect(live.updates, hasLength(9), reason: '落点 + 每个移动事件各交一次');
    expect(live.updates.first.points.length, 1, reason: '落下那一刻就交了落点（不等拖动阈值）');
    expect(strokes(), isEmpty);

    await g.up();
    await tester.pump();
    final s = strokes().single;
    expect(vp.log.where((e) => e == 'commit'), hasLength(1));
    expect(identical(live.committed, s), isTrue, reason: '交给预览区的和进文档的是同一个对象');
    expect(live.docAtCommit!.localById(_localId)!.components.whereType<BrushComponent>().single.strokes, isEmpty,
        reason: 'liveCommit 的时候文档里还没有这一笔');
    expect(live.rejected, isFalse);
    // The committed stroke: C = display × 2, brush size 3% × 800.
    expect(s.radius, closeTo(0.03 * 800, 1e-6));
    expect(s.hardness, 0.4);
    expect(s.opacity, 0.6);
    expect(s.points.length, 9);
    for (final (i, u) in live.updates.indexed) {
      expect(u.id, s.id);
      expect(u.radius, s.radius);
      expect(u.hardness, s.hardness);
      expect(u.opacity, s.opacity);
      expect(u.flow, s.flow);
      expect(u.mode, s.mode);
      expect(u.points.length, i + 1);
      for (var k = 0; k <= i; k++) {
        expect(u.points.x(k), s.points.x(k));
        expect(u.points.y(k), s.points.y(k));
      }
    }
    // The placement returned by liveStart, applied to the document before the stroke, gives the
    // stroke of the document after the commit.
    final placed = live.intent.placement.apply(live.docAtCommit!, s);
    expect(identical(placed.localById(_localId)!.components.whereType<BrushComponent>().single.strokes.single, s), isTrue);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('② 半径按第一个点处的局部尺度：透视下涂抹中每个版本的半径都与提交的相同', (tester) async {
    await open(
      tester,
      geometry: const DocumentGeometry(perspective: PerspectiveParams(topLeftX: 0.18, topRightX: -0.18)),
    );
    await tester.pumpWidget(_host(c));
    await tester.pump();
    // Paint from top to bottom, where perspective changes the local scale.
    final g = await tester.startGesture(const Offset(200, 40), kind: PointerDeviceKind.touch);
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(0, 22));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await g.up();
    await tester.pump();
    final s = strokes().single;
    final live = vp.strokes.single;
    expect(live.updates.map((u) => u.radius).toSet(), {s.radius});
    final chain = c.read(documentProvider).doc!.chain;
    final rOut = 0.03 * chain.outputSize.width;
    final first = chain.similarityAt(s.points[0])!.scale, mid = chain.similarityAt(s.points[5])!.scale;
    expect(s.radius, closeTo(rOut / first, 1e-6));
    expect((first - mid).abs() / first, greaterThan(0.02), reason: '这份文档里两处的尺度确实不同（否则这个用例什么都没测）');
    await tester.pump(const Duration(seconds: 1));
  });

  group('③ 蒙版提示', () {
    // The preview area draws the mask hint. The overlay only reports whose hint to show
    // (`showMask`), and the placement of a stroke says whether to show it while painting
    // (`intent.mask`). Both are checked here.
    testWithDir('开着：实时的蒙版提示逐帧显示；松手后照常显示', (tester) async {
      await open(tester);
      await tester.pumpWidget(_host(c));
      await tester.pump();
      expect(vp.maskShown, _localId, reason: '蒙版提示开着：显示选中的那一个');
      final g = await begin(tester);
      final live = vp.strokes.single;
      expect(live.intent.mask?.local, _localId, reason: '蒙版提示开着：涂抹中逐帧更新它');
      await g.up();
      await tester.pump();
      expect(vp.maskShown, _localId, reason: '松手后还是它（预览区接着显示晋升出来的那几张），不闪');
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('关着、效果不是中性的：不显示，只看真实效果', (tester) async {
      await open(tester);
      c.read(maskOverlayVisibleProvider.notifier).set(false);
      await tester.pumpWidget(_host(c));
      await tester.pump();
      expect(vp.maskShown, isNull);
      final g = await begin(tester);
      expect(vp.strokes.single.intent.mask, isNull, reason: '不要蒙版的实时会话');
      expect(vp.maskShown, isNull);
      await g.up();
      await tester.pump(const Duration(seconds: 1));
      expect(vp.maskShown, isNull);
    });

    testWithDir('关着、效果是中性的：涂抹期间临时显示，松手后收起', (tester) async {
      await open(tester, params: const {});
      c.read(maskOverlayVisibleProvider.notifier).set(false);
      await tester.pumpWidget(_host(c));
      await tester.pump();
      expect(vp.maskShown, isNull);
      final g = await begin(tester);
      expect(vp.strokes.single.intent.mask?.local, _localId, reason: '画上去看不出来：涂抹期间临时显示蒙版提示');
      await g.up();
      await tester.pump();
      expect(vp.maskShown, isNull, reason: '松手后按开关恢复成不显示（开关关着，overlay 一直没有报要显示它）');
      // Once the effect is not neutral, the hint is no longer shown.
      c.read(documentProvider.notifier).apply(
        (d) => d.updateLocal(_localId, (l) => l.copyWith(effect: ParamsEffect(LocalParamValues(const {'exposure': 0.5})))),
        labelKeys: const ['local'],
      );
      await tester.pump();
      final g2 = await begin(tester, pointer: 2);
      expect(vp.strokes.last.intent.mask, isNull);
      await g2.up();
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('别的局部调整、收起来：报的跟着变', (tester) async {
      await open(tester);
      await tester.pumpWidget(_host(c));
      await tester.pump();
      expect(vp.maskShown, _localId);
      c.read(maskOverlayVisibleProvider.notifier).set(false);
      await tester.pump();
      expect(vp.maskShown, isNull, reason: '开关关掉');
      c.read(maskOverlayVisibleProvider.notifier).set(true);
      await tester.pump();
      expect(vp.maskShown, _localId);
      await tester.pumpWidget(_host(c, overlay: const SizedBox.shrink()));
      await tester.pump();
      expect(vp.maskShown, isNull, reason: 'overlay 卸载：它报的收回');
      expect(vp.maskLog, contains('hideMask'));
    });
  });

  testWithDir('④ 提前备：指着哪里报给预览区；选中的组件、开关变了重新报；点选工具、卸载时收回', (tester) async {
    await open(tester);
    final show = ValueNotifier(true);
    await tester.pumpWidget(_host(c, show: show));
    await tester.pump();
    expect(vp.armed, isNotNull);
    expect(vp.armed!.placement.local, _localId);
    expect(vp.armed!.mask?.local, _localId);
    final arms = vp.arms;
    // Hover or rebuild: the target is the same, so nothing is reported again.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: _down);
    await mouse.moveTo(_down + const Offset(30, 10));
    await tester.pump();
    expect(vp.arms, arms);
    await mouse.removePointer();
    await tester.pump();
    // Mask hint off: the live session no longer needs the mask.
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    await tester.pump();
    await tester.pump();
    expect(vp.arms, arms + 1);
    expect(vp.armed!.mask, isNull);
    // With a component selected, the stroke goes elsewhere.
    c.read(selectedComponentIdProvider.notifier).set(const NodeId('c_brush'));
    await tester.pump();
    await tester.pump();
    expect(vp.arms, arms + 2);
    // Smart select is a point tool, not a brush.
    c.read(brushSettingsProvider.notifier).setMode(BrushMode.wand);
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNull);
    c.read(brushSettingsProvider.notifier).setMode(BrushMode.paint);
    await tester.pump();
    await tester.pump();
    expect(vp.armed, isNotNull);
    // Unmounting withdraws the report.
    show.value = false;
    await tester.pump();
    await tester.pump();
    expect(vp.log.last, 'disarm');
    expect(vp.armed, isNull);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('⑤ 放弃 → liveCancel，不提交；画到一半被卸载 → 认定了的照样 liveCommit + 提交', (tester) async {
    await open(tester);
    final show = ValueNotifier(true);
    await tester.pumpWidget(_host(c, show: show));
    await tester.pump();
    // Pointer canceled.
    final g = await begin(tester);
    await g.cancel();
    await tester.pump();
    await tester.pump(StrokeOwnership.leaveWait); // A canceled stroke is discarded only after this wait, in case the app is being left.
    expect(vp.strokes.single.cancelled, isTrue);
    expect(vp.strokes.single.committed, isNull);
    expect(strokes(), isEmpty);
    // A second finger before the confirmation (path below the drag threshold): the stroke is given
    // up. Its first points were handed to the preview as usual.
    final f1 = await begin(tester, moves: 2, pointer: 5, step: const Offset(5, 0));
    expect(vp.strokes.last.updates, hasLength(3));
    final f2 = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.touch, pointer: 6);
    await tester.pump();
    expect(vp.strokes.last.cancelled, isTrue);
    await f1.up();
    await f2.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(strokes(), isEmpty);
    // Unmounted midway, after the confirmation.
    await begin(tester, pointer: 2);
    show.value = false;
    await tester.pump();
    await tester.pump();
    final last = vp.strokes.last;
    expect(last.committed, isNotNull);
    expect(identical(strokes().single, last.committed), isTrue);
    expect(vp.log.sublist(vp.log.lastIndexOf('commit')), ['commit', 'disarm']);
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('⑥ 预设画笔（减淡）：涂抹中用的放法和提交的是同一个，新建的局部调整 id 相同', (tester) async {
    await open(tester, select: false);
    await tester.pumpWidget(
      _host(
        c,
        overlay: LocalMaskOverlay(
          imageDisplaySize: _size,
          presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.dodge),
          isPresetItem: (l) => isPresetLocal(l, PresetBrush.dodge),
        ),
      ),
    );
    await tester.pump();
    expect(vp.armed, isNotNull, reason: '预设画笔在手：备好');
    final before = c.read(documentProvider).doc!.locals.length;
    final steps = c.read(documentProvider).history.length;
    final g = await begin(tester);
    final live = vp.strokes.single;
    expect(live.intent.mask?.local, live.intent.placement.local, reason: '这一笔新建局部调整：它的蒙版提示涂抹中就有（7d）');
    await g.up();
    await tester.pump();
    final doc = c.read(documentProvider).doc!;
    expect(doc.locals.length, before + 1);
    final created = doc.locals.last;
    expect(created.id, live.intent.placement.local, reason: '新建的就是涂抹中画面里的那一个');
    expect(c.read(selectedLocalIdProvider), created.id);
    expect(identical(strokes(created.id).single, live.committed), isTrue);
    expect(c.read(documentProvider).history.length, steps + 1, reason: '新建 + 这一笔是同一次编辑');
    await tester.pump();
    // The second stroke goes into the same item.
    final g2 = await begin(tester, pointer: 2);
    expect(vp.strokes.last.intent.placement.local, created.id);
    await g2.up();
    await tester.pump();
    expect(c.read(documentProvider).doc!.locals.length, before + 1);
    expect(strokes(created.id), hasLength(2));
    await tester.pump(const Duration(seconds: 1));
  });

  for (final visible in [false, true]) {
    testWithDir('⑥′ 预设画笔的强度拖到 0（新建的局部调整效果是中性的）：开关${visible ? '开着' : '关着'}，这一笔都有蒙版提示；松手后按开关', (tester) async {
      await open(tester, select: false);
      c.read(maskOverlayVisibleProvider.notifier).set(visible);
      final st = c.read(presetBrushProvider);
      c.read(presetBrushProvider.notifier).set(st.copyWith(ev: 0));
      await tester.pumpWidget(
        _host(
          c,
          overlay: LocalMaskOverlay(
            imageDisplaySize: _size,
            presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.dodge),
            isPresetItem: (l) => isPresetLocal(l, PresetBrush.dodge),
          ),
        ),
      );
      await tester.pump();
      final g = await begin(tester);
      final live = vp.strokes.last;
      expect(live.intent.mask?.local, live.intent.placement.local, reason: '强度 0（开关 $visible）：涂抹期间有蒙版提示');
      await g.up();
      await tester.pump();
      final created = c.read(documentProvider).doc!.locals.last;
      expect(created.id, live.intent.placement.local);
      expect(c.read(selectedLocalIdProvider), created.id);
      expect(vp.maskShown, visible ? created.id : null, reason: '松手后按开关（$visible）');
      // With a strength other than 0 and the switch off, there is no mask hint, only the real
      // result.
      if (!visible) {
        c.read(presetBrushProvider.notifier).set(st.copyWith(ev: 0.5));
        c.read(selectedLocalIdProvider.notifier).set(null);
        await tester.pump();
        final g2 = await begin(tester, pointer: 2);
        expect(vp.strokes.last.intent.mask, isNull, reason: '强度不是 0、开关关着：不显示');
        await g2.up();
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWithDir('⑦ 提交被拒绝（文档没有变）：liveCancelCommitted', (tester) async {
    await open(tester);
    await tester.pumpWidget(_host(c));
    await tester.pump();
    final g = await begin(tester);
    // The local adjustment is removed after pointer down, for example by an undo, so the stroke has
    // no place to go.
    c.read(documentProvider.notifier).apply((d) => d.removeLocal(_localId), labelKeys: const ['local']);
    await g.up();
    await tester.pump();
    expect(vp.strokes.single.committed, isNotNull);
    expect(vp.strokes.single.rejected, isTrue, reason: '文档没有变：让预览区把画面换回来');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('⑧ 笔迹的几何（7b 第四段）：经过的点 = 采样器的显示坐标；宽度 = 落笔处笔在屏幕上的直径（缩放 1 倍、8 倍，透视、镜头）', (tester) async {
    const persp = DocumentGeometry(perspective: PerspectiveParams(topLeftX: 0.18, topRightX: -0.18));
    const lens = DocumentGeometry(lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: -0.08));
    for (final (name, geometry, zoom) in [
      ('没有几何 ×1', DocumentGeometry.identity, 1.0),
      ('没有几何 ×8', DocumentGeometry.identity, 8.0),
      ('透视 ×1', persp, 1.0),
      ('镜头 ×1', lens, 1.0),
    ]) {
      vp.strokes.clear();
      await open(tester, geometry: geometry);
      c.read(zoomScaleProvider.notifier).set(zoom);
      await tester.pumpWidget(_host(c));
      await tester.pump();
      final at = <Offset>[const Offset(120, 60)];
      final g = await tester.startGesture(at.first, kind: PointerDeviceKind.touch);
      await tester.pump();
      for (var i = 0; i < 8; i++) {
        final d = Offset(17.0 + i, 11.0 - i);
        await g.moveBy(d);
        at.add(at.last + d);
        await tester.pump(const Duration(milliseconds: 8));
      }
      final live = vp.strokes.last;
      final pts = live.displays.last!;
      final w = live.displayWidths.last!;
      // The trace runs through the display coordinates of the sampler, which are the pointer
      // positions in the overlay. Here the overlay is at (0, 0) and the viewer is not zoomed.
      expect(pts.length, at.length, reason: name);
      for (var i = 0; i < at.length; i++) {
        expect((pts[i] - at[i]).distance, lessThan(1e-3), reason: '$name 第 $i 个点');
      }
      // The width is the diameter of the brush at pointer down. For the committed stroke, radius in
      // C × local scale at the first point = radius in output space, times the display width of an
      // output pixel.
      final stroke = live.updates.last;
      final chain = c.read(documentProvider).doc!.chain;
      final scale = chain.similarityAt(stroke.points[0])!.scale;
      final want = 2 * stroke.radius * scale * _size.width / chain.outputSize.width;
      expect(w, closeTo(want, 1e-6 * want), reason: name);
      // On screen, display coordinates × zoom = brush size (relative to the output width) × 2 ×
      // display width, whatever the zoom.
      expect(w * zoom, closeTo(2 * c.read(brushSettingsProvider).radius * _size.width, 1e-6), reason: name);
      await g.up();
      await tester.pump(const Duration(seconds: 1));
      c.read(zoomScaleProvider.notifier).set(1);
    }
  });

  testWithDir('⑩ 画笔指着恢复历史画面的局部调整：照常提前备、逐帧交给预览区，这一笔开得了实时会话，提交进它的画笔组件', (tester) async {
    const snap = NodeId('h_s');
    await open(
      tester,
      effect: const HistoryRestoreEffect(snap),
      snapshots: {
        snap: HistorySnapshot(
          label: 's',
          at: DateTime.utc(2026, 3, 1),
          fromRevision: 1,
          develop: const DevelopParams(exposure: -0.8),
        ),
      },
    );
    await tester.pumpWidget(_host(c));
    await tester.pump();
    expect(vp.armed, isNotNull);
    expect(vp.armed!.placement.local, _localId);
    expect(vp.armed!.traceOnly, isFalse);
    final before = c.read(documentProvider).doc!;
    expect(DocRenderExecutor.liveUnsupported(before, vp.armed!.placement.apply), isNull);

    final g = await begin(tester);
    final live = vp.strokes.single;
    expect(live.intent.traceOnly, isFalse);
    expect(live.intent.traceColor, isNull, reason: '没备好时的笔迹用蒙版的颜色，与参数局部调整的画笔相同');
    expect(live.updates, hasLength(9));
    await g.up();
    await tester.pump();
    final s = strokes().single;
    expect(vp.log.where((e) => e == 'commit'), hasLength(1));
    expect(identical(live.committed, s), isTrue);
    final doc = c.read(documentProvider).doc!;
    expect(doc.localById(_localId)!.effect, isA<HistoryRestoreEffect>());
    expect(DocGraphBuilder.build(doc).nodes.whereType<HistoryApplyNode>(), hasLength(1), reason: '有了这一笔，它生效了');
    await tester.pump(const Duration(seconds: 1));
  });

  for (final (name, effect, preset) in [
    ('局部画笔', null, false),
    ('恢复历史画面', const HistoryRestoreEffect(NodeId('h_s')), false),
    ('减淡（第一笔要新建局部调整）', null, true),
  ]) {
    testWithDir('⑪ $name 在手时改大小、硬度：不重新报给预览区（备好的会话留着），下一笔用备好的放法、新的大小', (tester) async {
      await open(
        tester,
        select: !preset,
        effect: effect,
        snapshots: {const NodeId('h_s'): HistorySnapshot(label: 's', at: DateTime.utc(2026, 3, 1), fromRevision: 1)},
      );
      await tester.pumpWidget(
        preset
            ? _host(
                c,
                overlay: LocalMaskOverlay(
                  imageDisplaySize: _size,
                  presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.dodge),
                  isPresetItem: (l) => isPresetLocal(l, PresetBrush.dodge),
                ),
              )
            : _host(c),
      );
      await tester.pump();
      expect(vp.armed, isNotNull);
      final arms = vp.arms, armed = vp.armed!;
      final brush = c.read(brushSettingsProvider.notifier);
      for (final (r, h) in [(0.031, 0.5), (0.06, 0.52), (0.2, 1.0), (0.005, 0.0)]) {
        brush
          ..setRadius(r)
          ..setHardness(h);
        await tester.pump();
        await tester.pump();
      }
      expect(vp.arms, arms, reason: '放法没有变');
      final g = await begin(tester);
      final live = vp.strokes.single;
      expect(live.intent.placement.local, armed.placement.local);
      expect(live.intent.mask?.local, armed.mask?.local);
      await g.up();
      await tester.pump();
      expect(live.committed!.radius, closeTo(0.005 * 800, 1e-6));
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWithDir('⑫ 预设画笔（减淡）画第一笔、撤销、再画一笔：用回同一个放法，文档里只有一项、里面只有第二笔', (tester) async {
    await open(tester, select: false);
    await tester.pumpWidget(
      _host(
        c,
        overlay: LocalMaskOverlay(
          imageDisplaySize: _size,
          presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.dodge),
          isPresetItem: (l) => isPresetLocal(l, PresetBrush.dodge),
        ),
      ),
    );
    await tester.pump();
    final docs = c.read(documentProvider.notifier);
    final before = c.read(documentProvider).doc!;
    final steps = c.read(documentProvider).history.length;
    final armed = vp.armed!;

    final g = await begin(tester);
    await g.up();
    await tester.pump();
    final first = vp.strokes.single.committed!;
    final created = c.read(documentProvider).doc!.locals.last.id;
    expect(created, armed.placement.local);
    docs.undo();
    await tester.pump();
    await tester.pump();
    expect(identical(c.read(documentProvider).doc, before), isTrue);
    expect(identical(vp.armed!.placement, armed.placement), isTrue, reason: '文档回到了备它时的那一份');
    expect(vp.armed!.mask?.local, created);

    final g2 = await begin(tester, pointer: 2, moves: 5, step: const Offset(0, 12));
    final live = vp.strokes.last;
    expect(identical(live.intent.placement, armed.placement), isTrue);
    await g2.up();
    await tester.pump();
    final doc = c.read(documentProvider).doc!;
    expect(identical(live.docAtCommit, before), isTrue);
    expect(live.rejected, isFalse);
    expect(doc.locals.map((l) => l.id), [...before.locals.map((l) => l.id), created]);
    expect(identical(strokes(created).single, live.committed), isTrue);
    expect(live.committed!.id, isNot(first.id));
    expect(c.read(selectedLocalIdProvider), created);
    expect(c.read(documentProvider).history.length, steps + 1, reason: '新建 + 这一笔是同一次编辑');
    await tester.pump(const Duration(seconds: 1));
  });

  test('⑨ 笔迹的画法：折线经过的点上是蒙版提示的颜色，离折线超过半个宽度的地方没有；擦除只描轮廓', () async {
    const w = 10.0;
    final pts = [const Offset(20, 30), const Offset(60, 30), const Offset(60, 70)];
    Future<ByteData> render(LiveTrace t) async {
      final rec = ui.PictureRecorder();
      LiveTracePainter([t]).paint(Canvas(rec), const Size(100, 100));
      final img = await rec.endRecording().toImage(100, 100);
      final bd = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      img.dispose();
      return bd;
    }

    int alphaAt(ByteData bd, double x, double y) => bd.getUint8((y.floor() * 100 + x.floor()) * 4 + 3);
    final paint = await render(LiveTrace(pts, w));
    for (final (x, y) in [(20.0, 30.0), (40.0, 30.0), (60.0, 50.0), (60.0, 70.0), (40.0, 33.5)]) {
      expect(alphaAt(paint, x, y), closeTo(kTraceColor.a * 255, 2), reason: '折线上 ($x, $y)');
    }
    for (final (x, y) in [(40.0, 37.0), (40.0, 23.0), (67.0, 50.0), (53.0, 50.0), (13.0, 30.0)]) {
      expect(alphaAt(paint, x, y), 0, reason: '离折线超过半个宽度 ($x, $y)');
    }
    // Erase: visible on the outline, empty inside.
    final erase = await render(LiveTrace(pts, w, erase: true));
    expect(alphaAt(erase, 40, 30), 0, reason: '擦除的笔中间是空的');
    expect(alphaAt(erase, 40, 25.5), greaterThan(0), reason: '擦除的笔描出轮廓');
  });
}
