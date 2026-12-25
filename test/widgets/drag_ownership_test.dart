// 一次拖动只属于一张照片、只在一个事务里：拖着滑块、拖着曲线上的点时换了照片、撤销了，剩下的拖动不写到别处，
// 也不各记一条历史。真的控件、真的手势、真的 DocumentNotifier
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/rgb_curves.dart';
import 'package:e4pix/core/models/tone_curve.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/light/curve_gesture_utils.dart';
import 'package:e4pix/widgets/develop/sections/light/curve_overlay.dart';
import 'package:e4pix/widgets/develop/sections/light/curve_section.dart';
import 'package:e4pix/widgets/develop/tracked_slider.dart';

import '../helpers/develop_harness.dart';

const _grid = SourceInfo(600, 400);

/// 4 个点，第 3 个在 (0.6, 0.6)
const _four = ToneCurve([Offset2(0, 0), Offset2(0.3, 0.3), Offset2(0.6, 0.6), Offset2(1, 1)]);

void main() {
  late Directory dir;
  late ProviderContainer c;

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_drag_ownership_');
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

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  DocumentState st() => c.read(documentProvider);
  RgbCurves curves() => st().doc!.develop.curves;
  bool interacting() => c.read(renderSchedulerProvider).interacting;
  EditDocument docOf(String path) => c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document!;
  void select(String path) => c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
  EditDocument Function(EditDocument) setCurves(RgbCurves v) =>
      (d) => d.copyWith(develop: d.develop.copyWith(curves: v));

  /// 导入两张，停在 a 上；b 改过一次，两张都留着历史
  Future<(String, String)> open(WidgetTester tester) async {
    final a = p.join(dir.path, 'a.jpg'), b = p.join(dir.path, 'b.jpg');
    await tester.runAsync(() async {
      await c.read(preserveHistoryProvider.notifier).set(true);
      File(a).writeAsBytesSync([0, 1, 2, 3]);
      File(b).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    });
    select(b);
    docs().apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: -0.5)));
    select(a);
    return (a, b);
  }

  Future<void> show(WidgetTester tester, Widget child) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: Center(child: SizedBox(width: 400, height: 400, child: child)),
        ),
      ),
    ),
  );

  testWidgets('滑块：按住、换照片、接着移、抬起：新照片不变，前一张一条', (tester) async {
    final (a, b) = await open(tester);
    final docB = docOf(b);
    await show(
      tester,
      Consumer(
        builder: (_, ref, _) => TrackedSlider(
          value: ref.watch(documentProvider.select((s) => s.doc!.develop.exposure)),
          min: -1,
          onChanged: (v) => docs().edit((d) => d.copyWith(develop: d.develop.copyWith(exposure: v))),
        ),
      ),
    );
    final g = await tester.startGesture(tester.getCenter(find.byType(Slider)), kind: PointerDeviceKind.mouse);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(15, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    final last = st().doc!.develop.exposure;
    expect(last, greaterThan(0));
    select(b);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(15, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pump();
    expect(identical(st().doc, docB), isTrue);
    expect(st().history, hasLength(2));
    expect(docOf(a).develop.exposure, last);
    select(a);
    expect(st().history, hasLength(2));
    await tester.pump(const Duration(milliseconds: 100));
  });

  for (final (name, overlay) in const [('面板', false), ('浮层', true)]) {
    group('曲线（$name）', () {
      /// 摆出来，返回曲线网格在屏幕上的位置
      Future<Rect> pumpCurve(WidgetTester tester) async {
        final Widget child;
        if (overlay) {
          c.listen(activeOverlayProvider, (_, _) {});
          c.read(activeOverlayProvider.notifier).open(const CurveActiveOverlay());
          child = Consumer(
            builder: (_, ref, _) =>
                ref.watch(activeOverlayProvider) is CurveActiveOverlay ? const CurveOverlay() : const SizedBox.shrink(),
          );
        } else {
          child = const CurveSection();
        }
        await show(tester, child);
        final canvas = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CurvePainter);
        final box = tester.getRect(canvas);
        // 浮层的画布四周各大出 6，面板的只在高度上多 12
        return overlay ? box.deflate(6) : Rect.fromLTWH(box.left, box.top, box.width, box.height - 12);
      }

      /// 在曲线的 ([x], [y]) 处按下、拖一小段，直到识别成拖动
      Future<TestGesture> press(WidgetTester tester, Rect grid, double x, double y) async {
        final g = await tester.startGesture(
          grid.topLeft + toScreen(Offset2(x, y), grid.size),
          kind: PointerDeviceKind.mouse,
        );
        await g.moveBy(const Offset(0, -3));
        await tester.pump(const Duration(milliseconds: 40));
        return g;
      }

      Future<void> move(WidgetTester tester, TestGesture g, {int times = 4}) async {
        for (var i = 0; i < times; i++) {
          await g.moveBy(const Offset(0, -4));
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      /// 抬起，等节流器的定时器走完，收起来
      Future<void> release(WidgetTester tester, TestGesture g) async {
        await g.up();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(interacting(), isFalse);
        expect(st().inTransaction, isFalse);
        await show(tester, const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      }

      testWidgets('拖着换照片：新照片不变，前一张一条', (tester) async {
        final (a, b) = await open(tester);
        final docB = docOf(b);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        expect(interacting(), isTrue);
        final last = curves();
        expect(last, isNot(const RgbCurves(master: _four)));
        // 节流器里还等着一下
        await g.moveBy(const Offset(0, -4));
        select(b);
        await tester.pump(const Duration(milliseconds: 40));
        await move(tester, g);
        await release(tester, g);
        expect(identical(st().doc, docB), isTrue);
        expect(st().history, hasLength(2));
        select(a);
        expect(curves(), last);
        expect(st().history, hasLength(3), reason: '打开、摆好 4 个点、这一次');
      });

      testWidgets('拖着撤销、接着拖：历史不再增加，曲线停在撤销之后的样子', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        docs().undo();
        expect(curves(), const RgbCurves(master: _four));
        final history = st().history.length;
        await tester.pump();
        await move(tester, g);
        // 再退一步：只剩首尾两个点
        docs().undo();
        expect(curves(), RgbCurves.identity);
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(curves(), RgbCurves.identity);
        expect(st().history, hasLength(history));
      });

      testWidgets('拖着第 3 个点时一下退到只有两个点：不抛错', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        docs().jumpTo(0);
        final history = st().history.length;
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(curves(), RgbCurves.identity);
        expect(st().history, hasLength(history));
      });

      testWidgets('拖着第 3 个点时换到没调过曲线的照片：不抛错，那张不变', (tester) async {
        final (_, b) = await open(tester);
        final docB = docOf(b);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g, times: 2);
        select(b);
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(identical(st().doc, docB), isTrue);
        expect(st().history, hasLength(2));
      });

      testWidgets('拖着换通道：新通道不变，旧通道一条', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four, red: _four)));
        final grid = await pumpCurve(tester);
        final history = st().history.length;
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        if (overlay) {
          c.read(activeOverlayProvider.notifier).setChannel(1);
        } else {
          await tester.tap(find.text('R'), pointer: 9);
        }
        await tester.pump();
        await move(tester, g);
        await release(tester, g);
        expect(curves().master, isNot(_four));
        expect(curves().red, _four);
        expect(st().history, hasLength(history + 1));
      });

      testWidgets('没点中点拖一下：不进事务，不算正在交互', (tester) async {
        await open(tester);
        final grid = await pumpCurve(tester);
        final g = await press(tester, grid, 0.5, 0.9);
        await move(tester, g);
        expect(st().inTransaction, isFalse);
        expect(interacting(), isFalse);
        final history = st().history.length;
        await release(tester, g);
        expect(st().history, hasLength(history));
      });

      testWidgets('拖到一半卸载：提交一次，不再算正在交互', (tester) async {
        await open(tester);
        docs().apply(setCurves(const RgbCurves(master: _four)));
        final grid = await pumpCurve(tester);
        final history = st().history.length;
        final g = await press(tester, grid, 0.6, 0.6);
        await move(tester, g);
        expect(interacting(), isTrue);
        if (overlay) {
          c.read(activeOverlayProvider.notifier).close();
        } else {
          await show(tester, const SizedBox.shrink());
        }
        await tester.pump();
        await tester.pump();
        expect(interacting(), isFalse);
        expect(st().inTransaction, isFalse);
        expect(st().history, hasLength(history + 1));
        await release(tester, g);
        expect(st().history, hasLength(history + 1));
      });
    });
  }

  group('正在拖的时候，键不做事', () {
    const ctrl = LogicalKeyboardKey.controlLeft;

    Future<bool> key(WidgetTester tester, LogicalKeyboardKey k, {bool withCtrl = false}) async {
      if (withCtrl) await tester.sendKeyDownEvent(ctrl);
      final handled = await tester.sendKeyDownEvent(k);
      await tester.sendKeyUpEvent(k);
      if (withCtrl) await tester.sendKeyUpEvent(ctrl);
      await tester.pump();
      return handled;
    }

    /// 撤销、缩放、换照片的键都算处理了，什么都没有变
    Future<void> expectIgnored(DevelopHarness h) async {
      final before = h.c.read(documentProvider), zoom = h.transform.clone();
      expect(await key(h.tester, LogicalKeyboardKey.keyZ, withCtrl: true), isTrue);
      await key(h.tester, LogicalKeyboardKey.digit1, withCtrl: true);
      expect(h.transform, zoom);
      expect(await key(h.tester, LogicalKeyboardKey.arrowDown), isTrue);
      expect(await key(h.tester, LogicalKeyboardKey.arrowUp), isTrue);
      expect(h.c.read(activeShotPathProvider), h.a);
      final now = h.c.read(documentProvider);
      expect((now.path, now.index, now.inTransaction), (before.path, before.index, before.inTransaction));
    }

    /// 松手之后都恢复
    Future<void> expectWorking(DevelopHarness h) async {
      final index = h.c.read(documentProvider).index;
      await key(h.tester, LogicalKeyboardKey.keyZ, withCtrl: true);
      expect(h.c.read(documentProvider).index, index - 1);
      final zoom = h.transform.clone();
      await key(h.tester, LogicalKeyboardKey.digit1, withCtrl: true);
      expect(h.transform, isNot(zoom));
      await key(h.tester, LogicalKeyboardKey.arrowDown);
      expect(h.c.read(activeShotPathProvider), h.b);
    }

    testWidgets('拖曲线：GPU 的积压上限和不拖时一样', (tester) async {
      final h = await DevelopHarness.pump(tester);
      h.c.read(documentProvider.notifier).apply(setCurves(const RgbCurves(master: _four)));
      await tester.tap(find.byIcon(Icons.show_chart));
      await h.settle();
      final canvas = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CurvePainter);
      final box = tester.getRect(canvas);
      final grid = Rect.fromLTWH(box.left, box.top, box.width, box.height - 12);
      final backlog = GpuPacer.backlogMs;
      final g = await tester.startGesture(
        grid.topLeft + toScreen(const Offset2(0.6, 0.6), grid.size),
        kind: PointerDeviceKind.mouse,
      );
      for (var i = 0; i < 4; i++) {
        await g.moveBy(const Offset(0, -4));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(GpuPacer.backlogMs, backlog);
      await expectIgnored(h);
      await g.up();
      await tester.pump(const Duration(milliseconds: 100));
      expect(GpuPacer.backlogMs, backlog);
      await expectWorking(h);
      await h.finish();
      // 面板卸载时把直方图放回来，要一拍
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets('拖滑块', (tester) async {
      final h = await DevelopHarness.pump(tester);
      final g = await tester.startGesture(tester.getCenter(find.byType(Slider).first), kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 4; i++) {
        await g.moveBy(const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await expectIgnored(h);
      await g.up();
      await tester.pump(const Duration(milliseconds: 100));
      await expectWorking(h);
      await h.finish();
    });
  });
}
