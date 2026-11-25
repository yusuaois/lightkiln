// 两个 overlay 的画笔输入（阶段 7a）：真实控件、真实手势识别、真实 DocumentNotifier，合成指针事件。
//
// overlay 放在 InteractiveViewer 里面（预览区的结构：外层管平移 / 缩放，画笔工具激活时单指不平移）。判据：
//   ① 提交的笔画第一个点是落点、点数等于事件数（原来触摸要走过拖动阈值才开始，之前的点丢掉、接受时一下跳过去）；
//      每个点带事件自己的时间差；手指的压力写 1，手写笔写归一化的原始压力，压力映射是 none；
//   ② 画到一半（已经认定）第二根手指落下：不提交半笔，这一笔继续，抬起时是完整的一笔；外层不动；
//   ③ 还没认定时第二根手指落下：这一笔丢弃，外层拿到两根手指缩放，文档里没有笔画；
//   ④ 指针被系统取消：不提交；
//   ⑤ 画到一半控件被卸载：已经认定的一笔提交（画到卸载那一刻为止），没认定的不提交；
//   ⑥ 手写笔落下即画（不等阈值）；修饰工具的取样也走同一套（点一下取样、认定前第二指 → 不取样）。

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/retouch/retouch_overlay.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

/// overlay 的显示尺寸，与源图同比例：显示坐标 × 2 = C 坐标（没有几何）
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

const _down = Offset(100, 150);

/// 每次移动 5 px：触摸的拖动阈值是 36（没有设备设置时的默认值），第 8 次移动（路程 40）时认定
const _step = Offset(5, 0);

class _ViewerLog {
  int starts = 0;
  double scale = 1;
}

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_stroke_input_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  EditDocument doc() => c.read(documentProvider).doc!;

  /// overlay 在 InteractiveViewer 里（画笔工具激活时预览区单指不平移，双指缩放照常）。[show] 为 false 时把 overlay 拿掉
  Widget host(Widget overlay, _ViewerLog log, {ValueNotifier<bool>? show}) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: _size,
            child: InteractiveViewer(
              maxScale: 8,
              panEnabled: false,
              onInteractionStart: (_) => log.starts++,
              onInteractionUpdate: (d) {
                if (d.pointerCount >= 2) log.scale = d.scale;
              },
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

  /// 落下（时间戳 t0），再移动 [moves] 次，每次 [_step]、间隔 8 ms。不抬起
  Future<TestGesture> begin(
    WidgetTester tester, {
    int moves = 10,
    PointerDeviceKind kind = PointerDeviceKind.touch,
    int pointer = 1,
    Offset step = _step,
    int t0Ms = 1000,
  }) async {
    final g = await tester.createGesture(kind: kind, pointer: pointer);
    await g.down(_down, timeStamp: Duration(milliseconds: t0Ms));
    await tester.pump();
    for (var i = 1; i <= moves; i++) {
      await g.moveBy(step, timeStamp: Duration(milliseconds: t0Ms + 8 * i));
      await tester.pump(const Duration(milliseconds: 8));
    }
    return g;
  }

  /// 这一笔的点正好是「落点 + i × 步长」（C = 显示 × 2），一个不少、没有跳过开头
  void expectEveryEvent(Stroke s, int moves, {Offset step = _step}) {
    expect(s.points.length, moves + 1, reason: '点数 = 事件数（落下 + 每次移动）');
    for (var i = 0; i <= moves; i++) {
      expect(s.points.x(i), closeTo((_down.dx + step.dx * i) * 2, 1e-3), reason: '第 $i 个点');
      expect(s.points.y(i), closeTo((_down.dy + step.dy * i) * 2, 1e-3), reason: '第 $i 个点');
    }
    expect(s.points.dt[0], 0);
    expect(s.points.dt.sublist(1), everyElement(8), reason: 'dt 取事件自己的时间戳');
    expect(s.pressure, PressureMapping.none);
  }

  group('局部调整画笔', () {
    const localId = NodeId('l_brush');
    final base = EditDocument(
      source: _grid,
      locals: [
        LocalAdjustment(
          id: localId,
          components: const [BrushComponent(id: NodeId('c_brush'))],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
        ),
      ],
    );

    List<Stroke> strokes() => (doc().localById(localId)!.components.single as BrushComponent).strokes;

    Future<_ViewerLog> pumpOverlay(WidgetTester tester, {ValueNotifier<bool>? show}) async {
      await open(tester, base);
      c.read(selectedLocalIdProvider.notifier).set(localId);
      final log = _ViewerLog();
      await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size), log, show: show));
      return log;
    }

    testWidgets('① 手指：第一个点是落点，点数等于事件数，dt 来自时间戳，压力写 1', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester);
      // 涂抹中就有示意，从落点开始（不等阈值）
      final painter = tester.widget<CustomPaint>(find.byType(CustomPaint).last).painter! as LocalMaskOverlayPainter;
      expect(painter.painting, hasLength(11));
      expect(painter.painting!.first, _down);
      await g.up(timeStamp: const Duration(milliseconds: 1100));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 10);
      expect(strokes().single.points.pressure, everyElement(255));
      expect(strokes().single.radius, closeTo(0.03 * 800, 1e-6));
      expect(log.starts, 0, reason: '外层没有拿到这个指针');
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('① 没过拖动阈值就抬起：仍然是一笔，开头的点都在', (tester) async {
      await pumpOverlay(tester);
      // 3 次 × 5 px = 15 px，没到 36
      final g = await begin(tester, moves: 3);
      expect(strokes(), isEmpty);
      await g.up(timeStamp: const Duration(milliseconds: 1040));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 3);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('⑥ 手写笔：落下即画；点里是归一化的原始压力，压力映射 none', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 3);
      await g.down(_down, timeStamp: const Duration(milliseconds: 500));
      await tester.pump();
      // 一个移动事件都没有：笔已经在画（没有阈值），示意里是落点
      final painter = tester.widget<CustomPaint>(find.byType(CustomPaint).last).painter! as LocalMaskOverlayPainter;
      expect(painter.painting, [_down]);
      final pressures = [0.2, 0.35, 0.5, 0.75, 1.0];
      for (var i = 0; i < pressures.length; i++) {
        // TestGesture 不带压力：直接派发带压力的移动事件（同一个指针）
        final at = _down + _step * (i + 1).toDouble();
        await tester.sendEventToBinding(
          PointerMoveEvent(
            pointer: 3,
            kind: PointerDeviceKind.stylus,
            position: at,
            delta: _step,
            pressure: pressures[i],
            pressureMin: 0,
            pressureMax: 1,
            timeStamp: Duration(milliseconds: 500 + 4 * (i + 1)),
          ),
        );
        await tester.pump(const Duration(milliseconds: 4));
      }
      await tester.sendEventToBinding(
        PointerUpEvent(
          pointer: 3,
          kind: PointerDeviceKind.stylus,
          position: _down + _step * 5.0,
          timeStamp: const Duration(milliseconds: 530),
        ),
      );
      await tester.pump();
      final s = strokes().single;
      expect(s.points.length, 6);
      expect(s.points[0], Vec2(_down.dx * 2, _down.dy * 2));
      // 落下那一个事件 TestGesture 给的压力是 1（范围 [1, 1]：没有压力的设备）→ 255；之后是原始压力
      expect(s.points.pressure, [255, 51, 89, 128, 191, 255]);
      expect(s.points.dt, [0, 4, 4, 4, 4, 4]);
      expect(s.pressure, PressureMapping.none, reason: '7f 才有压力的选项');
      expect(log.starts, 0);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('② 认定之后第二根手指落下：不提交半笔，这一笔继续，抬起时是完整的一笔', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester, moves: 10); // 路程 50 > 36：认定
      final g2 = await tester.startGesture(const Offset(300, 200), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      expect(strokes(), isEmpty, reason: '第二根手指落下不提交半笔（原来的行为）');
      await g2.moveBy(const Offset(30, 10));
      await tester.pump();
      // 第一根手指接着画 5 次
      for (var i = 11; i <= 15; i++) {
        await g.moveBy(_step, timeStamp: Duration(milliseconds: 1000 + 8 * i));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g2.up();
      await tester.pump();
      expect(strokes(), isEmpty);
      await g.up(timeStamp: const Duration(milliseconds: 1200));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 15);
      expect(log.starts, 0, reason: '画着的时候别的手指不平移 / 缩放画面');
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('③ 认定之前第二根手指落下：这一笔丢弃，交给缩放，文档里没有笔画', (tester) async {
      final log = await pumpOverlay(tester);
      final before = c.read(documentProvider).history.length;
      final g = await begin(tester, moves: 2); // 路程 10 < 36：待定
      final painter = tester.widget<CustomPaint>(find.byType(CustomPaint).last).painter! as LocalMaskOverlayPainter;
      expect(painter.painting, hasLength(3), reason: '待定的一小段照常显示');
      final g2 = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      final after = tester.widget<CustomPaint>(find.byType(CustomPaint).last).painter! as LocalMaskOverlayPainter;
      expect(after.painting, isNull, reason: '放弃时示意撤掉');
      expect(after.liveCoverage, isNull);
      for (var i = 0; i < 15; i++) {
        await g.moveBy(const Offset(-4, 0));
        await g2.moveBy(const Offset(4, 0));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g.up();
      await g2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(strokes(), isEmpty, reason: '双指缩放不留笔画');
      expect(c.read(documentProvider).history.length, before);
      expect(log.starts, 1);
      expect(log.scale, greaterThan(1.3));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('④ 指针被取消：不提交', (tester) async {
      await pumpOverlay(tester);
      final g = await begin(tester, moves: 10);
      await g.cancel();
      await tester.pump();
      expect(strokes(), isEmpty);
      final painter = tester.widget<CustomPaint>(find.byType(CustomPaint).last).painter! as LocalMaskOverlayPainter;
      expect(painter.painting, isNull);
      // 之后的一笔照常
      final h = await begin(tester, moves: 10, pointer: 5, t0Ms: 3000);
      await h.up(timeStamp: const Duration(milliseconds: 3100));
      await tester.pump();
      expect(strokes(), hasLength(1));
      expectEveryEvent(strokes().single, 10);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('⑤ 画到一半 overlay 被卸载：认定了的一笔提交（到卸载那一刻为止）', (tester) async {
      final show = ValueNotifier(true);
      await pumpOverlay(tester, show: show);
      final before = c.read(documentProvider).history.length;
      final g = await begin(tester, moves: 10);
      expect(strokes(), isEmpty);
      // 另一根手指切了工具：overlay 没了，手指还没抬
      show.value = false;
      await tester.pump();
      await tester.pump();
      expect(strokes(), hasLength(1), reason: '不丢已经画的东西');
      expectEveryEvent(strokes().single, 10);
      expect(c.read(documentProvider).history.length, before + 1);
      expect(c.read(documentProvider).inTransaction, isFalse);
      // 之后手指的移动、抬起没有去处，不再产生笔画
      await g.moveBy(_step);
      await g.up();
      await tester.pump();
      expect(strokes(), hasLength(1));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('⑤ 还没认定时 overlay 被卸载：不提交', (tester) async {
      final show = ValueNotifier(true);
      await pumpOverlay(tester, show: show);
      final g = await begin(tester, moves: 2);
      show.value = false;
      await tester.pump();
      await tester.pump();
      expect(strokes(), isEmpty);
      await g.up();
      await tester.pump(const Duration(seconds: 1));
      expect(strokes(), isEmpty);
    });
  });

  group('仿制', () {
    Future<_ViewerLog> pumpOverlay(WidgetTester tester, {ValueNotifier<bool>? show, bool withSource = true}) async {
      await open(tester, const EditDocument(source: _grid));
      if (withSource) c.read(retouchToolProvider.notifier).setSource(const Vec2(600, 120));
      final log = _ViewerLog();
      await tester.pumpWidget(
        host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone), log, show: show),
      );
      return log;
    }

    RetouchOverlayPainter painterOf(WidgetTester tester) =>
        tester.widget<CustomPaint>(find.byType(CustomPaint).last).painter! as RetouchOverlayPainter;

    testWidgets('① 第一个点是落点，点数等于事件数，dt 来自时间戳；偏移 = 源点 − 落点', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester);
      expect(painterOf(tester).stroke, hasLength(11));
      expect(painterOf(tester).stroke!.first, _down);
      await g.up(timeStamp: const Duration(milliseconds: 1100));
      await tester.pump();
      final s = doc().retouchStrokes.single;
      expect(s.toolId, 'clone');
      expectEveryEvent(s.stroke, 10);
      expect((s.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300));
      expect(log.starts, 0);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('① 点一下：一笔，一个点（落点）', (tester) async {
      await pumpOverlay(tester);
      final g = await tester.createGesture(kind: PointerDeviceKind.touch);
      await g.down(_down);
      await tester.pump(const Duration(milliseconds: 30));
      await g.up();
      await tester.pump();
      final s = doc().retouchStrokes.single;
      expect(s.stroke.points.length, 1);
      expect(s.stroke.points[0], Vec2(_down.dx * 2, _down.dy * 2));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('② 认定之后第二根手指落下：这一笔继续；③ 认定之前：丢弃、缩放', (tester) async {
      final log = await pumpOverlay(tester);
      final g = await begin(tester, moves: 10);
      final g2 = await tester.startGesture(const Offset(300, 200), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      expect(doc().retouchStrokes, isEmpty, reason: '不提交半笔');
      for (var i = 11; i <= 14; i++) {
        await g.moveBy(_step, timeStamp: Duration(milliseconds: 1000 + 8 * i));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await g2.up();
      await g.up(timeStamp: const Duration(milliseconds: 1200));
      await tester.pump();
      expectEveryEvent(doc().retouchStrokes.single.stroke, 14);
      expect(log.starts, 0);
      await tester.pump(const Duration(seconds: 1));

      final h = await begin(tester, moves: 2, pointer: 5, t0Ms: 5000);
      expect(painterOf(tester).stroke, hasLength(3));
      final h2 = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.touch, pointer: 6);
      await tester.pump();
      expect(painterOf(tester).stroke, isNull);
      for (var i = 0; i < 15; i++) {
        await h.moveBy(const Offset(-4, 0));
        await h2.moveBy(const Offset(4, 0));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await h.up();
      await h2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(doc().retouchStrokes, hasLength(1), reason: '双指缩放不留笔画');
      expect(log.starts, 1);
      expect(log.scale, greaterThan(1.3));
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('④ 指针被取消：不提交；⑤ 画到一半被卸载：认定了的提交', (tester) async {
      final show = ValueNotifier(true);
      await pumpOverlay(tester, show: show);
      final g = await begin(tester, moves: 10);
      await g.cancel();
      await tester.pump();
      expect(doc().retouchStrokes, isEmpty);
      expect(painterOf(tester).stroke, isNull);

      final h = await begin(tester, moves: 10, pointer: 5, t0Ms: 3000);
      show.value = false;
      await tester.pump();
      await tester.pump();
      final s = doc().retouchStrokes.single;
      expectEveryEvent(s.stroke, 10);
      expect((s.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300));
      await h.up();
      await tester.pump(const Duration(seconds: 1));
      expect(doc().retouchStrokes, hasLength(1));
    });

    testWidgets('⑥ 取样也走同一套：点一下取在抬起处；认定之前第二根手指 → 不取样', (tester) async {
      final log = await pumpOverlay(tester, withSource: false);
      // 没有源点：这一下是取样。先落下、动一点（没过阈值），第二根手指落下 → 放弃
      final g = await begin(tester, moves: 2);
      final g2 = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.touch, pointer: 2);
      await tester.pump();
      await g.up();
      await g2.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.read(retouchToolProvider).source, isNull, reason: '捏合开头的那一下不取样');
      expect(doc().retouchStrokes, isEmpty);
      expect(log.starts, greaterThanOrEqualTo(0));

      // 点一下：取样
      final t = await tester.createGesture(kind: PointerDeviceKind.touch, pointer: 7);
      await t.down(const Offset(300, 60));
      await tester.pump(const Duration(milliseconds: 30));
      await t.up();
      await tester.pump();
      expect(c.read(retouchToolProvider).source, const Vec2(600, 120));
      expect(doc().retouchStrokes, isEmpty);
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
