// 触摸时快速落笔：手指落下后 100 ms 内就开始移动（S8 报告 B1）
//
// 点按识别器的 onTapDown 要等 100 ms 按压超时才触发；触摸在这之前移动超过拖动阈值时，
// 拖动识别器先赢，onTapDown 永远不触发。以前局部画笔的 onPanStart 用 onTapDown 设置的
// 光标位置（`_cursorScreen!`），空值断言失败、整笔丢失。
//
// 真实控件、真实手势识别：WidgetTester 合成触摸事件（落下后不等就移动），三类画笔
// overlay 各测一遍：局部调整画笔（LocalMaskOverlay）、效果类（减淡加深）、仿制类（仿制）。
// 判据：笔画提交了，并且从手指落下的位置开始；落下后停 150 ms 再移动，结果与立即移动相同。

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/brushes/clone_stamp/clone_stamp_overlay.dart';
import 'package:e4pix/brushes/clone_stamp/clone_stamp_state.dart';
import 'package:e4pix/brushes/dodge_burn/dodge_burn_model.dart';
import 'package:e4pix/brushes/dodge_burn/dodge_burn_overlay.dart';
import 'package:e4pix/brushes/dodge_burn/dodge_burn_state.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/local_adjustment.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

const _size = Size(400, 300);

/// 落点（overlay 坐标）。归一化后是 (0.25, 0.5)
const _down = Offset(100, 150);

/// 每次移动 12 px，共 10 次：触摸的拖动阈值是 36 px（kPanSlop），第 3 次移动时拖动胜出
const _step = Offset(12, 0);
const _moves = 10;

Future<ui.Image> _image(int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    Uint8List(w * h * 4)..fillRange(0, w * h * 4, 128),
    w,
    h,
    ui.PixelFormat.rgba8888,
    c.complete,
  );
  return c.future;
}

/// 合成一笔触摸：落下，[holdMs] 毫秒后开始移动，抬起
Future<void> _touchStroke(
  WidgetTester tester,
  Offset origin, {
  int holdMs = 0,
}) async {
  final g = await tester.startGesture(
    origin + _down,
    kind: PointerDeviceKind.touch,
  );
  if (holdMs > 0) await tester.pump(Duration(milliseconds: holdMs));
  for (var i = 0; i < _moves; i++) {
    await g.moveBy(_step);
    await tester.pump(const Duration(milliseconds: 8));
  }
  await g.up();
  await tester.pump();
}

/// 每个用例最后跑完防抖（历史记录、缩略图）的定时器
void _brushTest(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      await body(tester);
      await tester.pump(const Duration(seconds: 2));
    });

Future<void> _tap(WidgetTester tester, Offset at) async {
  final g = await tester.startGesture(at, kind: PointerDeviceKind.touch);
  await g.up();
  await tester.pump();
}

Future<void> _drag(WidgetTester tester, Offset from, Offset by) async {
  final g = await tester.startGesture(from, kind: PointerDeviceKind.touch);
  await tester.pump(const Duration(milliseconds: 150));
  for (var i = 0; i < 6; i++) {
    await g.moveBy(by / 6);
    await tester.pump(const Duration(milliseconds: 8));
  }
  await g.up();
  await tester.pump();
}

Widget _host(ProviderContainer c, Widget overlay) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox.fromSize(size: _size, child: overlay),
      ),
    ),
  ),
);

void main() {
  late ProviderContainer c;

  // 容器不 dispose：ThumbnailRenderer 的 onDispose 读 state，Riverpod 3 在销毁时会报错
  // （app 的根容器不销毁，所以不影响 app）
  setUp(() {
    c = ProviderContainer();
    c.listen(currentParamsNotifierProvider, (_, _) {});
  });

  AdjustmentParams params() => c.read(currentParamsNotifierProvider);
  void setParams(AdjustmentParams p) =>
      c.read(currentParamsNotifierProvider.notifier).update(p);

  group('局部调整画笔', () {
    const id = 'l_brush';
    const gradientId = 'l_linear';

    Future<Offset> pumpOverlay(WidgetTester tester) async {
      setParams(
        params().copyWith(
          locals: const [
            LocalAdjustment(id: id, name: 'brush', mask: BrushMask()),
            LocalAdjustment(
              id: gradientId,
              name: 'linear',
              mask: LinearGradientMask(
                startX: 0.5,
                startY: 0.1,
                endX: 0.5,
                endY: 0.9,
              ),
            ),
          ],
        ),
      );
      c.read(selectedLocalIdProvider.notifier).set(id);
      await tester.pumpWidget(
        _host(c, const LocalMaskOverlay(imageDisplaySize: _size)),
      );
      return tester.getTopLeft(find.byType(LocalMaskOverlay));
    }

    List<BrushStroke> strokes() =>
        (params().locals.firstWhere((l) => l.id == id).mask as BrushMask)
            .strokes;

    void expectStroke(BrushStroke s) {
      expect(s.points.first.dx, closeTo(0.25, 1e-9), reason: '从落点开始');
      expect(s.points.first.dy, closeTo(0.5, 1e-9));
      final end = (_down + _step * _moves.toDouble()).dx / _size.width;
      expect(s.points.last.dx, closeTo(end, 1e-9), reason: '到抬起的位置结束');
    }

    _brushTest('落下后立即移动：笔画提交，从落点开始', (tester) async {
      final origin = await pumpOverlay(tester);
      await _touchStroke(tester, origin);
      expect(tester.takeException(), isNull);
      expect(strokes(), hasLength(1));
      expectStroke(strokes().single);
    });

    _brushTest('落下后停 150 ms 再移动：结果相同', (tester) async {
      final origin = await pumpOverlay(tester);
      await _touchStroke(tester, origin, holdMs: 150);
      expect(tester.takeException(), isNull);
      expect(strokes(), hasLength(1));
      expectStroke(strokes().single);
    });

    _brushTest('点一下：一个点的笔画', (tester) async {
      final origin = await pumpOverlay(tester);
      await _tap(tester, origin + _down);
      expect(strokes(), hasLength(1));
      expect(strokes().single.points, [const Offset(0.25, 0.5)]);
    });

    _brushTest('画过一笔之后，选中线性渐变还能拖它的端点', (tester) async {
      final origin = await pumpOverlay(tester);
      await _touchStroke(tester, origin, holdMs: 150);
      expect(strokes(), hasLength(1));

      c.read(selectedLocalIdProvider.notifier).set(gradientId);
      await tester.pump();
      // 起点在 (0.5, 0.1) → overlay 坐标 (200, 30)，向右拖 40 px
      await _drag(tester, origin + const Offset(200, 30), const Offset(40, 0));
      final m =
          params().locals.firstWhere((l) => l.id == gradientId).mask
              as LinearGradientMask;
      expect(m.startX, closeTo(240 / _size.width, 1e-9));
      expect(m.endX, 0.5);
      expect(strokes(), hasLength(1), reason: '不能再往画笔里加笔画');
    });
  });

  group('效果类画笔（减淡加深）', () {
    late ui.Image source;

    Future<Offset> pumpOverlay(WidgetTester tester) async {
      source = (await tester.runAsync(() => _image(400, 300)))!;
      addTearDown(source.dispose);
      c
          .read(dodgeBurnStateProvider.notifier)
          .setBrushMode(DodgeBurnBrushMode.active);
      await tester.pumpWidget(
        _host(
          c,
          DodgeBurnOverlay(
            imageDisplaySize: _size,
            geometry: AdjustmentParams.neutral.geometryChain(400, 300),
            sourceImage: source,
          ),
        ),
      );
      return tester.getTopLeft(find.byType(DodgeBurnOverlay));
    }

    List<DodgeBurnMark> marks() =>
        params().brushMarks['dodge_burn']?.cast<DodgeBurnMark>() ?? const [];

    _brushTest('落下后立即移动：笔画提交，从落点开始', (tester) async {
      final origin = await pumpOverlay(tester);
      await _touchStroke(tester, origin);
      expect(tester.takeException(), isNull);
      expect(marks(), isNotEmpty);
      expect(marks().first.target.dx, closeTo(0.25, 1e-9), reason: '从落点开始');
      expect(marks().first.target.dy, closeTo(0.5, 1e-9));
      expect(marks().map((m) => m.createdAt).toSet(), hasLength(1));
    });

    _brushTest('落下后停 150 ms 再移动：结果相同（不在落点多一个点）', (tester) async {
      final origin = await pumpOverlay(tester);
      await _touchStroke(tester, origin);
      final fast = [for (final m in marks()) m.target];
      setParams(params().copyWith(brushMarks: const {}));

      await _touchStroke(tester, origin, holdMs: 150);
      expect([for (final m in marks()) m.target], fast);
      expect(marks().map((m) => m.createdAt).toSet(), hasLength(1));
    });

    _brushTest('点一下：一个点', (tester) async {
      final origin = await pumpOverlay(tester);
      await _tap(tester, origin + _down);
      expect(marks(), hasLength(1));
      expect(marks().single.target, const Offset(0.25, 0.5));
    });
  });

  group('仿制类画笔（仿制）', () {
    Future<Offset> pumpOverlay(WidgetTester tester) async {
      c
          .read(spotRemoveStateProvider.notifier)
          .setCloneSource(const Offset(0.1, 0.1));
      await tester.pumpWidget(
        _host(
          c,
          SpotRemoveOverlay(
            imageDisplaySize: _size,
            geometry: AdjustmentParams.neutral.geometryChain(400, 300),
          ),
        ),
      );
      return tester.getTopLeft(find.byType(SpotRemoveOverlay));
    }

    List<SpotMark> marks() =>
        params().brushMarks['spot_removal']?.cast<SpotMark>() ?? const [];

    _brushTest('落下后立即移动：笔画提交，从落点开始', (tester) async {
      final origin = await pumpOverlay(tester);
      await _touchStroke(tester, origin);
      expect(tester.takeException(), isNull);
      expect(marks(), isNotEmpty);
      expect(marks().first.target.dx, closeTo(0.25, 1e-9), reason: '从落点开始');
      expect(marks().first.target.dy, closeTo(0.5, 1e-9));
      expect(marks().first.source, const Offset(0.1, 0.1));
    });

    _brushTest('落下后停 150 ms 再移动：结果相同', (tester) async {
      final origin = await pumpOverlay(tester);
      await _touchStroke(tester, origin);
      final fast = [for (final m in marks()) m.target];
      setParams(params().copyWith(brushMarks: const {}));
      c
          .read(spotRemoveStateProvider.notifier)
          .setCloneSource(const Offset(0.1, 0.1));
      await tester.pump();

      await _touchStroke(tester, origin, holdMs: 150);
      expect([for (final m in marks()) m.target], fast);
    });

    for (final holdMs in [0, 150]) {
      _brushTest('取样模式下拖动（落下后停 $holdMs ms）：在落点取样，不画', (tester) async {
        final origin = await pumpOverlay(tester);
        c.read(spotRemoveStateProvider.notifier).toggleSamplingButton();
        await tester.pump();
        await _touchStroke(tester, origin, holdMs: holdMs);
        expect(
          c.read(spotRemoveStateProvider).cloneSource,
          const Offset(0.25, 0.5),
        );
        expect(c.read(spotRemoveStateProvider).samplingButtonOn, isFalse);
        expect(marks(), isEmpty);
      });
    }

    _brushTest('取样模式下点一下：取样；再点一下：放一个点', (tester) async {
      final origin = await pumpOverlay(tester);
      c.read(spotRemoveStateProvider.notifier).toggleSamplingButton();
      await tester.pump();
      await _tap(tester, origin + _down);
      expect(
        c.read(spotRemoveStateProvider).cloneSource,
        const Offset(0.25, 0.5),
      );
      expect(marks(), isEmpty);

      await _tap(tester, origin + const Offset(300, 150));
      expect(marks(), hasLength(1));
      expect(marks().single.target, const Offset(0.75, 0.5));
      expect(marks().single.source, const Offset(0.25, 0.5));
    });
  });
}
