// Picking a painted stroke on the photo: a click while stroke picking is on, or Ctrl + click. The
// selected stroke has an outline. Uses the real develop screen and real gesture recognition. The
// preview area is a fake that records the pointer downs it gets.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/develop/sections/local/stroke_outline.dart';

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

  group('stroke picking on', () {
    testWidgets('a click on a stroke selects it without painting; a click on an empty spot deselects and picking stays on; the cursor is a cross, and there is no brush in hand', (tester) async {
      final h = await open(tester);
      final history = st(h).history.length;
      expect(viewport(h).armed, isNull, reason: 'no brush session is prepared while it is on');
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
      expect(selected(h), isNull, reason: 'counts only on release');
      await mouse.up();
      await h.settle();
      expect(selected(h), _s1);
      expect(h.c.read(selectedComponentIdProvider), _brush);
      expect(outline(tester).stroke.id, _s1);
      expect(painter(tester).cursor, isNotNull, reason: 'the mouse is still there');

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

    testWidgets('another click at the same place: takes the stroke below, and returns to the topmost after the last; a click elsewhere takes the topmost there', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _cross));
      expect(selected(h), _s3, reason: 'later components are on top');
      await click(h, on(h, _cross) + const Offset(2, 1));
      expect(selected(h), _s2);
      await click(h, on(h, _cross));
      expect(selected(h), _s3);
      // A bit farther away, still on both strokes: starts from the topmost again.
      await click(h, on(h, _cross) + const Offset(6, 0));
      expect(selected(h), _s3);
      expect(starts(h), 0);
    });

    testWidgets('distance from the edge that still counts: 4 screen pixels for the mouse and 12 for a finger, the same when zoomed in', (tester) async {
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

        expect(await hit(3, PointerDeviceKind.mouse), _s2, reason: 'zoomed in $zoomed');
        expect(await hit(6, PointerDeviceKind.mouse), isNull, reason: 'zoomed in $zoomed');
        expect(await hit(3, PointerDeviceKind.stylus), _s2, reason: 'zoomed in $zoomed');
        expect(await hit(6, PointerDeviceKind.stylus), isNull, reason: 'zoomed in $zoomed');
        expect(await hit(11, PointerDeviceKind.touch), _s2, reason: 'zoomed in $zoomed');
        expect(await hit(14, PointerDeviceKind.touch), isNull, reason: 'zoomed in $zoomed');
      }
    });

    testWidgets('a few pixels of jitter after the press still select the stroke at the press; dragging far or a cancel by the system selects nothing and keeps the selection', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _on2));
      for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
        // Pressed just inside the lower edge of the first stroke and released outside it.
        await lift(h, await press(h, on(h, const Vec2(1600, 1090)), kind: kind, steps: 2, step: const Offset(2, 8)), kind);
        expect(selected(h), _s1, reason: kind.name);
        await lift(h, await press(h, on(h, _on2), kind: kind, steps: 3), kind);
        expect(selected(h), _s1, reason: '${kind.name}: dragged far');
        final g = await press(h, on(h, _on2), kind: kind);
        await g.cancel();
        if (kind == PointerDeviceKind.mouse) await g.removePointer();
        await tester.pump(const Duration(milliseconds: 400));
        await h.settle();
        expect(selected(h), _s1, reason: '${kind.name}: canceled');
        await click(h, on(h, _on2), kind: kind);
        expect(selected(h), _s2, reason: kind.name);
      }
      expect((painted(h), starts(h)), (3, 0));
    });

    testWidgets('second finger right after the first: gives way to the zoom and selects nothing', (tester) async {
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

    testWidgets('app left while pressed: selects nothing; a click after coming back works as usual', (tester) async {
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

    testWidgets('local adjustment deselected while pressed: selects nothing; the first press after it is selected again is a normal stroke', (tester) async {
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

    testWidgets('two quick clicks while zoomed in: neither reset the zoom nor enter full screen', (tester) async {
      final h = await open(tester);
      h.c.read(previewZoomTargetProvider).run(PreviewZoomCommand.zoomIn);
      await h.settle();
      final zoom = h.zoom;
      for (var i = 0; i < 2; i++) {
        final g = await press(h, on(h, _cross), kind: PointerDeviceKind.touch, pointer: 2 + i);
        await g.up();
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(selected(h), _s2, reason: 'each click counts at once');
      await h.settle();
      expect(h.zoom, zoom);
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
    });

    testWidgets('pen mode: a finger neither selects nor enters full screen; a pen selects', (tester) async {
      final h = await open(tester);
      await h.c.read(stylusModeProvider.notifier).set(true);
      await h.settle();
      await click(h, on(h, _on1), kind: PointerDeviceKind.touch);
      expect(selected(h), isNull);
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
      await click(h, on(h, _on1), kind: PointerDeviceKind.stylus, pointer: 4);
      expect(selected(h), _s1);
    });

    testWidgets('stroke picking switched on during a stroke: the stroke ends as usual, and the cross comes after it', (tester) async {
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

  group('Ctrl + click', () {
    testWidgets('works without stroke picking: a click selects and a drag does not paint; the cursor does not change, and the brush is still in hand', (tester) async {
      final h = await open(tester, picking: false);
      final arms = viewport(h).arms;
      for (final (i, key) in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft].indexed) {
        await tester.sendKeyDownEvent(key);
        final g = await press(h, on(h, i == 0 ? _on1 : _on2));
        expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing);
        await lift(h, g);
        expect(selected(h), i == 0 ? _s1 : _s2);
        await lift(h, await press(h, on(h, _empty), steps: 5));
        expect(selected(h), i == 0 ? _s1 : _s2, reason: 'a drag neither paints nor deselects');
        await tester.sendKeyUpEvent(key);
      }
      expect(picking(h), isFalse);
      expect((painted(h), starts(h)), (3, 0));
      expect(viewport(h).armed, isNotNull);
      expect(h.c.read(activeBrushProvider).current, isNotNull);
      expect(viewport(h).arms - arms, lessThanOrEqualTo(1), reason: 'prepares again only when the component to paint into changes');
      // A pen works too.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1), kind: PointerDeviceKind.stylus, pointer: 6);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(selected(h), _s1);
      expect(starts(h), 0);
    });

    testWidgets('selected component is not a brush: strokes can still be picked where painting works, and the selected component follows', (tester) async {
      final h = await open(tester, picking: false);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      await h.settle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect((selected(h), h.c.read(selectedComponentIdProvider)), (_s1, _brush));
      expect((painted(h), starts(h)), (3, 0));
    });

    testWidgets('finger, Ctrl + Alt, or Ctrl pressed only after the pointer down: paints as usual', (tester) async {
      final h = await open(tester, picking: false);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await lift(h, await press(h, on(h, _empty), steps: 5, kind: PointerDeviceKind.touch), PointerDeviceKind.touch);
      expect((painted(h), starts(h)), (4, 1), reason: 'finger');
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
      expect((painted(h), starts(h)), (6, 3), reason: 'Ctrl pressed only after the pointer down');
      expect(selected(h), isNull);
      await h.finish();
    });

    testWidgets('history restore page without a source: Ctrl + click does not report that there is no source', (tester) async {
      final h = await open(tester, picking: false, tool: DevelopTool.historyRestore);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1));
      expect(h.c.read(brushHudProvider), isNull);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await click(h, on(h, _on1));
      expect(h.c.read(brushHudProvider)?.kind, BrushHudKind.noSource);
      await h.finish();
    });

    testWidgets('still samples while sampling is on', (tester) async {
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

  testWidgets('painting on after the previous stroke was selected: paints as usual, the brush settings do not change, and the stroke is deselected; a pinch zoom does not deselect', (tester) async {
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

  group('outline', () {
    testWidgets('changes in the next frame while the size is dragged, without waiting for the throttle; does not repaint when the cursor moves; follows the zoom', (tester) async {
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
      expect(layer.child, same(tester.renderObject(outlines())), reason: 'the outline has its own layer without the cursor');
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

    testWidgets('no outline while holding to compare with the original, and there again after the release', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _on1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.backslash);
      await h.settle();
      expect(outlines(), findsNothing);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.backslash);
      await h.settle();
      expect((outlines().evaluate().length, selected(h)), (1, _s1));
    });

    testWidgets('undoing the stroke or going to another page removes the outline', (tester) async {
      final h = await open(tester);
      await click(h, on(h, _on1));
      expect(outlines(), findsOneWidget);
      LocalAdjustmentActions.reading(h.c.read).deleteStroke(_a, _brush, _s1);
      await h.settle();
      expect(outlines(), findsNothing);
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(outlines(), findsNothing, reason: 'a stroke that comes back is not selected again');
      await click(h, on(h, _on1));
      expect(outlines(), findsOneWidget);
      h.c.read(developToolProvider.notifier).set(DevelopTool.light);
      await h.settle();
      expect(outlines(), findsNothing);
    });
  });
}
