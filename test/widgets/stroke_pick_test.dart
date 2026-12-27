// Picking a painted stroke on the photo: a click while stroke picking is on, or Ctrl + click. The
// selected stroke has an outline. Uses the real develop screen and real gesture recognition. The
// preview area is a fake that records the pointer downs it gets.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/sections/local/stroke_outline.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';
import '../helpers/translations.dart';

const _a = NodeId('l_a');
const _brush = NodeId('c_brush'), _brush2 = NodeId('c_brush2'), _lum = NodeId('c_lum');
const _s1 = NodeId('s_1'), _s2 = NodeId('s_2'), _s3 = NodeId('s_3');

class _Viewport extends FakeViewport {
  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

Stroke _stroke(NodeId id, Vec2 from, Vec2 to, {double radius = 100}) =>
    Stroke(id: id, points: StrokePoints.fromVecs([from, to]), radius: radius, hardness: 0.5, opacity: 0.8);

/// The photo is 6000 × 4000. The first stroke lies across the top, the second across the middle,
/// and the third, in another component, runs vertically through both.
LocalAdjustment _local() => LocalAdjustment(
  id: _a,
  components: [
    BrushComponent(
      id: _brush,
      strokes: [
        _stroke(_s1, const Vec2(1000, 1000), const Vec2(5000, 1000)),
        _stroke(_s2, const Vec2(1000, 2000), const Vec2(5000, 2000)),
      ],
    ),
    BrushComponent(id: _brush2, strokes: [_stroke(_s3, const Vec2(3000, 500), const Vec2(3000, 3500))]),
    const LuminanceRangeComponent(id: _lum, op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
  ],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

/// On the first stroke, on the second, where the second and the third cross, and where there is
/// none.
const _on1 = Vec2(1600, 1000), _on2 = Vec2(1600, 2000), _cross = Vec2(3000, 2000), _empty = Vec2(1600, 3200);

void main() {
  setUp(() => loadTranslations('zh-CN'));

  Future<DevelopHarness> open(
    WidgetTester tester, {
    LocalAdjustment? local,
    DevelopTool tool = DevelopTool.local,
    bool picking = true,
  }) async {
    final h = await DevelopHarness.pump(tester, viewport: _Viewport.new);
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: [local ?? _local()]));
    h.c.read(developToolProvider.notifier).set(tool);
    h.c.read(selectedLocalIdProvider.notifier).set(_a);
    await h.settle();
    if (picking) {
      h.c.read(strokeSelectionProvider.notifier).togglePicking();
      await h.settle();
      expect(h.c.read(strokeSelectionProvider).picking, _a);
    }
    return h;
  }

  FakeViewport viewport(DevelopHarness h) => FakeViewport.of(h.c);
  int starts(DevelopHarness h) => viewport(h).log.where((e) => e == 'start').length;
  DocumentState st(DevelopHarness h) => h.c.read(documentProvider);
  int painted(DevelopHarness h) => [
    for (final l in st(h).doc!.locals) ...l.components.whereType<BrushComponent>(),
  ].fold(0, (n, b) => n + b.strokes.length);
  NodeId? selected(DevelopHarness h) => h.c.read(strokeSelectionProvider).stroke?.id;
  bool picking(DevelopHarness h) => h.c.read(strokeSelectionProvider).picking != null;

  /// The position on screen of a point on the photo (in 6000 × 4000 coordinates).
  Offset on(DevelopHarness h, Vec2 p) {
    final box = h.tester.renderObject<RenderBox>(find.byType(LocalMaskOverlay));
    return box.localToGlobal(Offset(p.x / h.source.width * box.size.width, p.y / h.source.height * box.size.height));
  }

  /// How many pixels of the photo one logical pixel on screen covers.
  double perPixel(DevelopHarness h) => 1000 / (on(h, const Vec2(1000, 0)) - on(h, Vec2.zero)).distance;

  LocalMaskOverlayPainter painter(WidgetTester tester) => tester
      .widgetList<CustomPaint>(find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)))
      .map((p) => p.painter)
      .whereType<LocalMaskOverlayPainter>()
      .single;
  Finder outlines() =>
      find.byWidgetPredicate((w) => w is CustomPaint && w.painter is StrokeOutlinePainter, skipOffstage: false);
  StrokeOutlinePainter outline(WidgetTester tester) =>
      tester.widget<CustomPaint>(outlines()).painter! as StrokeOutlinePainter;

  /// Presses and drags ([steps] times by [step]) without releasing.
  Future<TestGesture> press(
    DevelopHarness h,
    Offset at, {
    PointerDeviceKind kind = PointerDeviceKind.mouse,
    int pointer = 1,
    int steps = 0,
    Offset step = const Offset(12, 0),
  }) async {
    final g = await h.tester.createGesture(kind: kind, pointer: pointer);
    await g.down(at);
    await h.tester.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < steps; i++) {
      await g.moveBy(step);
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    return g;
  }

  Future<void> lift(DevelopHarness h, TestGesture g, [PointerDeviceKind kind = PointerDeviceKind.mouse]) async {
    await g.up();
    if (kind == PointerDeviceKind.mouse) await g.removePointer();
    await h.settle();
  }

  Future<void> click(
    DevelopHarness h,
    Offset at, {
    PointerDeviceKind kind = PointerDeviceKind.mouse,
    int pointer = 1,
  }) async => lift(h, await press(h, at, kind: kind, pointer: pointer), kind);

  group('「选择笔画」开着', () {
    testWidgets('点一笔就选中它，没有画；点空处取消选中，开关还开着；十字，手里没有画笔', (tester) async {
      final h = await open(tester);
      final history = st(h).history.length;
      expect(viewport(h).armed, isNull, reason: '开着时不备画笔的会话');
      expect(h.c.read(activeBrushProvider).current, isNull);
      expect(outlines(), findsNothing);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, pointer: 9);
      await mouse.addPointer(location: on(h, _empty));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(on(h, _on1));
      await tester.pump();
      expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
      expect(painter(tester).cursor, isNotNull);
      await mouse.down(on(h, _on1));
      await tester.pump(const Duration(milliseconds: 30));
      expect(selected(h), isNull, reason: '抬起才算');
      await mouse.up();
      await h.settle();
      expect(selected(h), _s1);
      expect(h.c.read(selectedComponentIdProvider), _brush);
      expect(outline(tester).stroke.id, _s1);
      expect(painter(tester).cursor, isNotNull, reason: '鼠标还在那里');

      await click(h, on(h, _on2));
      expect(selected(h), _s2);
      expect(outline(tester).stroke.id, _s2);
      await click(h, on(h, const Vec2(3000, 3000)));
      expect(selected(h), _s3);
      expect(h.c.read(selectedComponentIdProvider), _brush2);

      await click(h, on(h, _empty));
      expect(selected(h), isNull);
      expect(outlines(), findsNothing);
      expect(picking(h), isTrue);
      expect((painted(h), starts(h), st(h).history.length), (3, 0, history));
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
    });

    testWidgets('又点同一处：换下面的那一笔，到底了回到最上面的；换个地方点是那里最上面的', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _cross));
      expect(selected(h), _s3, reason: '后面的组件在上面');
      await click(h, on(h, _cross) + const Offset(2, 1));
      expect(selected(h), _s2);
      await click(h, on(h, _cross));
      expect(selected(h), _s3);
      // A bit farther away, still on both strokes: starts from the topmost again.
      await click(h, on(h, _cross) + const Offset(6, 0));
      expect(selected(h), _s3);
      expect(starts(h), 0);
    });

    testWidgets('离笔边多近算点中：鼠标 4 个屏幕像素，手指 12 个；放大之后一样', (tester) async {
      final h = await open(tester);
      for (final zoomed in [false, true]) {
        if (zoomed) {
          h.c.read(previewZoomTargetProvider).run(PreviewZoomCommand.zoomIn);
          h.c.read(previewZoomTargetProvider).run(PreviewZoomCommand.zoomIn);
          await h.settle();
          expect(h.zoom, greaterThan(1.3));
        }
        // The lower edge of the second stroke.
        Offset below(double px) => on(h, const Vec2(2400, 2100)) + Offset(0, px);
        expect(perPixel(h), lessThan(12));
        Future<NodeId?> hit(double px, PointerDeviceKind kind) async {
          await click(h, on(h, const Vec2(2400, 2700)));
          expect(selected(h), isNull);
          await click(h, below(px), kind: kind);
          return selected(h);
        }

        expect(await hit(3, PointerDeviceKind.mouse), _s2, reason: '放大 $zoomed');
        expect(await hit(6, PointerDeviceKind.mouse), isNull, reason: '放大 $zoomed');
        expect(await hit(3, PointerDeviceKind.stylus), _s2, reason: '放大 $zoomed');
        expect(await hit(6, PointerDeviceKind.stylus), isNull, reason: '放大 $zoomed');
        expect(await hit(11, PointerDeviceKind.touch), _s2, reason: '放大 $zoomed');
        expect(await hit(14, PointerDeviceKind.touch), isNull, reason: '放大 $zoomed');
      }
    });

    testWidgets('按下之后抖了几个像素照样选中按下的地方那一笔；拖远了、系统取消了都不选，选中的不变', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _on2));
      for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
        // Pressed just inside the lower edge of the first stroke and released outside it.
        await lift(h, await press(h, on(h, const Vec2(1600, 1090)), kind: kind, steps: 2, step: const Offset(2, 8)), kind);
        expect(selected(h), _s1, reason: kind.name);
        await lift(h, await press(h, on(h, _on2), kind: kind, steps: 3), kind);
        expect(selected(h), _s1, reason: '${kind.name}：拖远了');
        final g = await press(h, on(h, _on2), kind: kind);
        await g.cancel();
        if (kind == PointerDeviceKind.mouse) await g.removePointer();
        await tester.pump(const Duration(milliseconds: 400));
        await h.settle();
        expect(selected(h), _s1, reason: '${kind.name}：取消了');
        await click(h, on(h, _on2), kind: kind);
        expect(selected(h), _s2, reason: kind.name);
      }
      expect((painted(h), starts(h)), (3, 0));
    });

    testWidgets('刚按下就落第二根手指：让给缩放，不选', (tester) async {
      final h = await open(tester);
      final a = await press(h, on(h, _on1), kind: PointerDeviceKind.touch);
      final b = await press(h, on(h, _on2), kind: PointerDeviceKind.touch, pointer: 2);
      for (var i = 0; i < 6; i++) {
        await a.moveBy(const Offset(-10, 0));
        await b.moveBy(const Offset(10, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await a.up();
      await b.up();
      await h.settle();
      expect(selected(h), isNull);
      expect(picking(h), isTrue);
      expect(h.zoom, greaterThan(1));
      expect(painter(tester).cursor, isNull);
    });

    testWidgets('按着的时候应用切走：不选；回来之后点一下照常', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      final h = await open(tester);
      final g = await press(h, on(h, _on1), kind: PointerDeviceKind.touch);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(selected(h), isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await g.up();
      await h.settle();
      expect(selected(h), isNull);
      expect(picking(h), isTrue);
      await click(h, on(h, _on1), kind: PointerDeviceKind.touch, pointer: 5);
      expect(selected(h), _s1);
    });

    testWidgets('按着的时候选中的局部调整换成没有了：什么都不选；选回来之后第一次按下是正常的一笔', (tester) async {
      final h = await open(tester);
      final g = await press(h, on(h, _on1));
      h.c.read(selectedLocalIdProvider.notifier).set(null);
      await h.settle();
      await lift(h, g);
      expect((selected(h), picking(h)), (null, false));
      h.c.read(selectedLocalIdProvider.notifier).set(_a);
      await h.settle();
      await lift(h, await press(h, on(h, _empty), steps: 6));
      expect((painted(h), starts(h)), (4, 1));
      expect(viewport(h).strokes.single.committed, isNotNull);
      expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing);
      await h.finish();
    });

    testWidgets('放大时快点两下：不复位缩放，不进全屏', (tester) async {
      final h = await open(tester);
      h.c.read(previewZoomTargetProvider).run(PreviewZoomCommand.zoomIn);
      await h.settle();
      final zoom = h.zoom;
      for (var i = 0; i < 2; i++) {
        final g = await press(h, on(h, _cross), kind: PointerDeviceKind.touch, pointer: 2 + i);
        await g.up();
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(selected(h), _s2, reason: '每一下都马上算');
      await h.settle();
      expect(h.zoom, zoom);
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
    });

    testWidgets('触控笔模式：手指不选，也不进全屏；笔选', (tester) async {
      final h = await open(tester);
      await h.c.read(stylusModeProvider.notifier).set(true);
      await h.settle();
      await click(h, on(h, _on1), kind: PointerDeviceKind.touch);
      expect(selected(h), isNull);
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
      await click(h, on(h, _on1), kind: PointerDeviceKind.stylus, pointer: 4);
      expect(selected(h), _s1);
    });

    testWidgets('一笔还在画的时候开了「选择笔画」：这一笔照常画完，之后才是十字', (tester) async {
      final h = await open(tester, picking: false);
      final g = await press(h, on(h, _empty), steps: 4);
      h.c.read(strokeSelectionProvider.notifier).togglePicking();
      await tester.pump();
      expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing);
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 16));
      await g.up();
      await h.settle();
      expect((painted(h), starts(h)), (4, 1));
      expect(picking(h), isTrue);
      expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
      await g.removePointer();
      await h.finish();
    });
  });

  group('按住 Ctrl 点一下', () {
    testWidgets('不用开「选择笔画」：点一下选中，拖动不画；光标不变，手里还是画笔', (tester) async {
      final h = await open(tester, picking: false);
      final arms = viewport(h).arms;
      for (final (i, key) in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft].indexed) {
        await tester.sendKeyDownEvent(key);
        final g = await press(h, on(h, i == 0 ? _on1 : _on2));
        expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing);
        await lift(h, g);
        expect(selected(h), i == 0 ? _s1 : _s2);
        await lift(h, await press(h, on(h, _empty), steps: 5));
        expect(selected(h), i == 0 ? _s1 : _s2, reason: '拖动不画，也不取消选中');
        await tester.sendKeyUpEvent(key);
      }
      expect(picking(h), isFalse);
      expect((painted(h), starts(h)), (3, 0));
      expect(viewport(h).armed, isNotNull);
      expect(h.c.read(activeBrushProvider).current, isNotNull);
      expect(viewport(h).arms - arms, lessThanOrEqualTo(1), reason: '换了要画进去的组件才重新备');
      // A pen works too.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1), kind: PointerDeviceKind.stylus, pointer: 6);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(selected(h), _s1);
      expect(starts(h), 0);
    });

    testWidgets('选中的组件不是画笔：画得上的地方照样能选，选中的组件跟着换', (tester) async {
      final h = await open(tester, picking: false);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      await h.settle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect((selected(h), h.c.read(selectedComponentIdProvider)), (_s1, _brush));
      expect((painted(h), starts(h)), (3, 0));
    });

    testWidgets('手指、Ctrl + Alt、按下之后才按 Ctrl：照常画', (tester) async {
      final h = await open(tester, picking: false);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await lift(h, await press(h, on(h, _empty), steps: 5, kind: PointerDeviceKind.touch), PointerDeviceKind.touch);
      expect((painted(h), starts(h)), (4, 1), reason: '手指');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altRight);
      await lift(h, await press(h, on(h, _empty), steps: 5));
      expect((painted(h), starts(h)), (5, 2), reason: 'Ctrl + Alt');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

      final g = await press(h, on(h, _empty), steps: 3);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await g.moveBy(const Offset(12, 0));
      await lift(h, g);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect((painted(h), starts(h)), (6, 3), reason: '按下之后才按 Ctrl');
      expect(selected(h), isNull);
      await h.finish();
    });

    testWidgets('恢复历史画面页上没有源：按着 Ctrl 点不提示「没有源」', (tester) async {
      final h = await open(tester, picking: false, tool: DevelopTool.historyRestore);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1));
      expect(h.c.read(brushHudProvider), isNull);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1));
      expect(h.c.read(brushHudProvider)?.kind, BrushHudKind.noSource);
      await h.finish();
    });

    testWidgets('取样开着时照旧是取样', (tester) async {
      final h = await open(tester, picking: false);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      h.c.read(componentSampleProvider.notifier).toggle(_a, _lum);
      await h.settle();
      expect(h.c.read(componentSampleProvider), isNotNull);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(viewport(h).samples, hasLength(1));
      expect(selected(h), isNull);
    });
  });

  testWidgets('选中「上一笔」之后接着画：照常画下去，画笔的设置不变，选中的取消了；双指缩放不取消', (tester) async {
    final h = await open(tester, picking: false);
    h.c.read(selectedComponentIdProvider.notifier).set(_brush);
    h.c.read(strokeSelectionProvider.notifier).selectPrevious();
    await h.settle();
    expect(selected(h), _s2);
    final brush = h.c.read(brushSettingsProvider);

    final a = await press(h, on(h, _empty), kind: PointerDeviceKind.touch);
    final b = await press(h, on(h, _on1), kind: PointerDeviceKind.touch, pointer: 2);
    await b.moveBy(const Offset(20, 0));
    await a.up();
    await b.up();
    await h.settle();
    expect(selected(h), _s2);
    expect(painted(h), 3);

    await lift(h, await press(h, on(h, _empty), steps: 6));
    expect(painted(h), 4);
    expect(selected(h), isNull);
    expect(outlines(), findsNothing);
    expect(h.c.read(brushSettingsProvider), brush);
    await h.finish();
  });

  group('轮廓', () {
    testWidgets('拖大小时下一帧就变，不等节流；光标移动时不重画；放大之后跟着缩放', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _on1));
      expect(outline(tester).stroke.radius, 100);
      h.c.read(isUserDraggingSliderProvider.notifier).set(true);
      for (final r in [120.0, 150.0]) {
        LocalAdjustmentActions.reading(h.c.read).editStroke(_a, _brush, _s1, (s) => s.copyWith(radius: r));
        await tester.pump();
        expect(outline(tester).stroke.radius, r);
      }
      h.c.read(isUserDraggingSliderProvider.notifier).set(false);
      await h.settle();

      final layer =
          tester.renderObject(find.ancestor(of: outlines(), matching: find.byType(RepaintBoundary)).first)
              as RenderRepaintBoundary;
      expect(layer.child, same(tester.renderObject(outlines())), reason: '轮廓自己一层，光标不在里面');
      layer.debugResetMetrics();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, pointer: 9);
      await mouse.addPointer(location: on(h, _empty));
      for (var i = 0; i < 5; i++) {
        await mouse.moveBy(const Offset(7, 3));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(layer.debugSymmetricPaintCount, 0);
      await mouse.removePointer();

      expect(outline(tester).markScale, closeTo(1 / h.zoom, 1e-9));
      h.c.read(previewZoomTargetProvider).run(PreviewZoomCommand.zoomIn);
      await h.settle();
      expect(h.zoom, greaterThan(1));
      expect(outline(tester).markScale, closeTo(1 / h.zoom, 1e-9));
    });

    testWidgets('按住对比原图时没有轮廓，松开又有', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _on1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.backslash);
      await h.settle();
      expect(outlines(), findsNothing);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.backslash);
      await h.settle();
      expect((outlines().evaluate().length, selected(h)), (1, _s1));
    });

    testWidgets('撤销掉这一笔、换到别的页面：轮廓没有了', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _on1));
      expect(outlines(), findsOneWidget);
      LocalAdjustmentActions.reading(h.c.read).deleteStroke(_a, _brush, _s1);
      await h.settle();
      expect(outlines(), findsNothing);
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(outlines(), findsNothing, reason: '回来的不又选中');
      await click(h, on(h, _on1));
      expect(outlines(), findsOneWidget);
      h.c.read(developToolProvider.notifier).set(DevelopTool.light);
      await h.settle();
      expect(outlines(), findsNothing);
    });
  });
}
