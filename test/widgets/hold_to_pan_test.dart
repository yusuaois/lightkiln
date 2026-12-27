// Dragging with the space bar held, or with the middle or right mouse button, pans the picture, and
// nothing on the picture takes it.
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

const _space = LogicalKeyboardKey.space;
const _delta = Offset(-120, 64);

void main() {
  Future<void> key(WidgetTester tester, LogicalKeyboardKey k, [LogicalKeyboardKey? held]) async {
    if (held != null) await tester.sendKeyDownEvent(held);
    await tester.sendKeyDownEvent(k);
    await tester.sendKeyUpEvent(k);
    if (held != null) await tester.sendKeyUpEvent(held);
    await tester.pump();
  }

  /// The develop screen at 1:1 with [tool] selected.
  Future<DevelopHarness> start(WidgetTester tester, DevelopTool tool, {List<MaskComponent> components = const []}) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(developToolProvider.notifier).set(tool);
    if (components.isNotEmpty) {
      h.c.read(documentProvider.notifier).apply(
        (d) => d.copyWith(
          locals: [
            LocalAdjustment(
              id: const NodeId('l'),
              components: components,
              effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
            ),
          ],
        ),
      );
      h.c.read(selectedLocalIdProvider.notifier).set(const NodeId('l'));
      h.c.read(selectedComponentIdProvider.notifier).set(components.first.id);
    }
    await h.settle();
    await key(tester, LogicalKeyboardKey.digit1, LogicalKeyboardKey.controlLeft);
    await h.settle();
    return h;
  }

  Offset at(DevelopHarness h) => Offset(h.transform.getTranslation().x, h.transform.getTranslation().y);
  EditDocument doc(DevelopHarness h) => h.c.read(documentProvider).doc!;

  /// Drags slowly by [by] and stops before the release, so there is no fling. [midway] runs in the
  /// middle of the drag.
  Future<void> drag(
    DevelopHarness h,
    Offset from, {
    Offset by = _delta,
    PointerDeviceKind kind = PointerDeviceKind.mouse,
    int buttons = kPrimaryButton,
    Future<void> Function()? midway,
  }) async {
    final g = await h.tester.startGesture(from, kind: kind, buttons: buttons);
    await h.tester.pump(const Duration(milliseconds: 16));
    for (var i = 1; i <= 8; i++) {
      await g.moveBy(by / 8, timeStamp: Duration(milliseconds: 16 * i));
      await h.tester.pump(const Duration(milliseconds: 16));
      if (i == 4) await midway?.call();
    }
    await h.tester.pump(const Duration(milliseconds: 200));
    await g.up(timeStamp: const Duration(milliseconds: 600));
    await h.settle();
  }

  const brush = BrushComponent(id: NodeId('c'));
  // It starts in the center of the picture, so at 1:1 the handle is in the center of the preview
  // area.
  const gradient = LinearGradientComponent(id: NodeId('c'), start: Vec2(3000, 2000), end: Vec2(3300, 2000));

  for (final (name, tool, components, picker) in [
    ('local brush', DevelopTool.local, <MaskComponent>[brush], false),
    ('clone', DevelopTool.spotRemove, <MaskComponent>[], false),
    ('gradient handle', DevelopTool.local, <MaskComponent>[gradient], false),
    ('color picker', DevelopTool.light, <MaskComponent>[], true),
    ('history restore', DevelopTool.historyRestore, <MaskComponent>[], false),
  ]) {
    testWidgets('dragging and clicking with the space bar held: $name does not take it, and the picture follows', (tester) async {
      final h = await start(tester, tool, components: components);
      if (picker) {
        h.c.read(colorPickerModeProvider.notifier).set(true);
        await h.settle();
      }
      if (tool == DevelopTool.spotRemove) {
        // Take a sample first, so that a pointer down afterwards paints.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.tapAt(h.rect.center + const Offset(80, 80), kind: PointerDeviceKind.mouse);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await h.settle();
      }
      final before = doc(h), t = at(h);
      expect(await tester.sendKeyDownEvent(_space), isTrue);
      await tester.pump();
      await drag(h, h.rect.center);
      expect((at(h) - t - _delta).distance, lessThan(1), reason: 'moves as far as the mouse');
      await tester.tapAt(h.rect.center, kind: PointerDeviceKind.mouse);
      await h.settle();
      await tester.sendKeyUpEvent(_space);
      await h.settle();
      expect(identical(doc(h), before), isTrue, reason: 'document unchanged');
      expect(h.c.read(pickedColorProvider), isNull);
      expect(h.c.read(previewPanHoldProvider), isFalse);

      // For comparison: without the space bar, the same drag does not move the picture, and they
      // take it.
      if (picker) return;
      final t2 = at(h);
      await drag(h, h.rect.center + (components.contains(gradient) ? at(h) - t : Offset.zero));
      expect(at(h), t2);
      if (tool != DevelopTool.historyRestore) expect(identical(doc(h), before), isFalse, reason: 'paints without the space bar');
      await h.finish();
    });
  }

  testWidgets('space bar held: a tap at fit does not enter full screen, a double tap while zoomed in does not reset, and a double tap in full screen does not leave it', (tester) async {
    final h = await start(tester, DevelopTool.light);
    Future<void> twice() async {
      await tester.tapAt(h.rect.center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(h.rect.center, kind: PointerDeviceKind.mouse);
      await h.settle();
    }

    final zoomed = h.zoom;
    await tester.sendKeyDownEvent(_space);
    await tester.pump();
    await twice();
    expect(h.zoom, zoomed);
    await key(tester, LogicalKeyboardKey.digit0, LogicalKeyboardKey.controlLeft);
    await twice();
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    await twice();
    expect(h.c.read(fullscreenPreviewProvider), isTrue);
    await tester.sendKeyUpEvent(_space);
    await tester.pump();
    await twice();
    expect(h.c.read(fullscreenPreviewProvider), isFalse, reason: 'as usual after the release');
  });

  testWidgets('space bar pressed during a stroke: the stroke ends as usual, equal point by point to one without it, and the picture does not move', (tester) async {
    final h = await start(tester, DevelopTool.local, components: [brush]);
    List<double> points() => [
      for (final s in (doc(h).locals.single.components.single as BrushComponent).strokes)
        for (var i = 0; i < s.points.length; i++) ...[s.points[i].x, s.points[i].y],
    ];
    final t = at(h);
    await drag(h, h.rect.center);
    final plain = points();
    expect(plain.length, greaterThan(4));
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(points(), isEmpty);
    await drag(h, h.rect.center, midway: () => tester.sendKeyDownEvent(_space));
    expect(h.c.read(previewPanHoldProvider), isTrue);
    expect(points(), plain);
    expect(at(h), t);
    await tester.sendKeyUpEvent(_space);
    await h.finish();
  });

  testWidgets('space bar released during the drag: it stays a pan until the button is released', (tester) async {
    final h = await start(tester, DevelopTool.local, components: [brush]);
    final before = doc(h), t = at(h);
    await tester.sendKeyDownEvent(_space);
    await tester.pump();
    await drag(h, h.rect.center, midway: () => tester.sendKeyUpEvent(_space));
    expect((at(h) - t - _delta).distance, lessThan(1));
    expect(identical(doc(h), before), isTrue);
    // The next pointer down paints again.
    await drag(h, h.rect.center);
    expect(identical(doc(h), before), isFalse);
    await h.finish();
  });

  for (final (name, tool, components) in [
    ('brush in hand', DevelopTool.local, <MaskComponent>[brush]),
    ('gradient handle', DevelopTool.local, <MaskComponent>[gradient]),
    ('no tool', DevelopTool.light, <MaskComponent>[]),
  ]) {
    testWidgets('dragging with the middle or right button pans: $name', (tester) async {
      final h = await start(tester, tool, components: components);
      final before = doc(h);
      for (final (buttons, by) in [(kMiddleMouseButton, _delta), (kSecondaryMouseButton, -_delta)]) {
        final t = at(h);
        await drag(h, h.rect.center, by: by, buttons: buttons);
        expect((at(h) - t - by).distance, lessThan(1));
      }
      expect(identical(doc(h), before), isTrue);
    });
  }

  testWidgets('Alt pressed during a drag with the right button: keeps panning; with Alt held first, the right button changes the brush size and the picture does not move', (tester) async {
    final h = await start(tester, DevelopTool.local, components: [brush]);
    double radius() => h.c.read(brushSettingsProvider).radius;
    final before = doc(h), t = at(h), r = radius();
    await drag(
      h,
      h.rect.center,
      buttons: kSecondaryMouseButton,
      midway: () => tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft),
    );
    expect((at(h) - t - _delta).distance, lessThan(1));
    expect(radius(), r);

    final t2 = at(h);
    await drag(h, h.rect.center, buttons: kSecondaryMouseButton);
    expect(at(h), t2);
    expect(radius(), lessThan(r));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    expect(identical(doc(h), before), isTrue);
    await h.finish();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  /// Swipes with two fingers on the trackpad by [_delta].
  Future<void> swipe(DevelopHarness h, {bool end = true}) async {
    final g = await h.tester.createGesture(kind: PointerDeviceKind.trackpad);
    final from = h.rect.center;
    await g.panZoomStart(from);
    await h.tester.pump(const Duration(milliseconds: 16));
    for (var i = 1; i <= 8; i++) {
      await g.panZoomUpdate(from, pan: _delta * (i / 8), timeStamp: Duration(milliseconds: 16 * i));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    await h.tester.pump(const Duration(milliseconds: 200));
    await g.panZoomEnd(timeStamp: const Duration(milliseconds: 600));
    await h.settle();
  }

  for (final (name, tool) in [('local brush', DevelopTool.local), ('clone', DevelopTool.spotRemove)]) {
    testWidgets('two-finger swipe on the trackpad with $name in hand: the picture follows and nothing is painted; the cursor does not change, and painting works afterwards', (tester) async {
      final h = await start(tester, tool, components: [if (tool == DevelopTool.local) brush]);
      if (tool == DevelopTool.spotRemove) h.c.read(retouchToolProvider.notifier).setSource(const Vec2(1000, 1000));
      await h.settle();
      final before = doc(h), t = at(h);
      await swipe(h);
      expect(at(h) - t, offsetMoreOrLessEquals(_delta, epsilon: 1));
      expect(doc(h), before);
      final t2 = at(h);
      await drag(h, h.rect.center);
      expect(at(h), t2, reason: 'the left button still paints');
      expect(doc(h), isNot(before));
      await h.finish();
    });
  }

  testWidgets('two-finger swipe on the trackpad during a stroke: the picture does not move, and the stroke ends as usual', (tester) async {
    final h = await start(tester, DevelopTool.local, components: const [brush]);
    final t = at(h);
    await drag(h, h.rect.center, midway: () => swipe(h));
    expect(at(h), t);
    expect((doc(h).locals.single.components.single as BrushComponent).strokes.single.points.length, 9);
    // The app is left in the middle of the swipe: nothing remains although no end arrives.
    final g = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await g.panZoomStart(h.rect.center);
    await tester.pump();
    InteractiveViewer viewer() => tester.widget<InteractiveViewer>(find.byType(InteractiveViewer));
    expect(viewer().panEnabled, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(viewer().panEnabled, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await g.panZoomEnd();
    await h.finish();
  });

  testWidgets('the two side buttons of a pen, which use the same bits as the right and middle button, do not count as these', (tester) async {
    final h = await start(tester, DevelopTool.local, components: [brush]);
    final t = at(h);
    for (final button in [kPrimaryStylusButton, kSecondaryStylusButton]) {
      await drag(h, h.rect.center, kind: PointerDeviceKind.stylus, buttons: kStylusContact | button);
      await drag(h, h.rect.center, kind: PointerDeviceKind.stylus, buttons: button);
    }
    expect(at(h), t);
    await h.finish();
  });

  testWidgets('the space bar does not start a pan while Ctrl or ⌘ is held; with the space bar held and then Ctrl pressed, releasing the space bar still ends it', (tester) async {
    final h = await start(tester, DevelopTool.local, components: const [brush]);
    for (final held in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft]) {
      await tester.sendKeyDownEvent(held);
      await tester.sendKeyDownEvent(_space);
      expect(h.c.read(previewPanHoldProvider), isFalse, reason: held.debugName);
      await tester.sendKeyUpEvent(_space);
      await tester.sendKeyUpEvent(held);
    }
    await tester.sendKeyDownEvent(_space);
    expect(h.c.read(previewPanHoldProvider), isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyRepeatEvent(_space);
    expect(h.c.read(previewPanHoldProvider), isTrue);
    await tester.sendKeyUpEvent(_space);
    expect(h.c.read(previewPanHoldProvider), isFalse);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await h.finish();
  });

  testWidgets('Alt + space bar (window menu, neither release arrives): does not pan, and the next stroke paints; pressing Alt again erases as usual', (tester) async {
    final h = await start(tester, DevelopTool.local, components: const [brush]);
    List<Stroke> strokes() => (doc(h).locals.single.components.single as BrushComponent).strokes;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();
    expect(h.c.read(altHeldProvider), isTrue);
    await tester.sendKeyDownEvent(_space);
    await tester.pump();
    expect(h.c.read(previewPanHoldProvider), isFalse);
    expect(h.c.read(altHeldProvider), isFalse);
    final t = at(h);
    await drag(h, h.rect.center);
    expect(at(h), t, reason: 'the picture does not move');
    expect(strokes().single.mode, StrokeMode.paint);
    // The engine sends the missing release before the next press of Alt.
    await tester.sendKeyUpEvent(_space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();
    await drag(h, h.rect.center);
    expect([for (final s in strokes()) s.mode], [StrokeMode.paint, StrokeMode.erase]);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await h.finish();
  });

  testWidgets('holding the space bar does not press the focused button', (tester) async {
    final h = await start(tester, DevelopTool.light);
    Focus.of(tester.element(find.byIcon(Icons.fullscreen))).requestFocus();
    await tester.pump();
    await tester.sendKeyDownEvent(_space);
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyRepeatEvent(_space);
    }
    await tester.sendKeyUpEvent(_space);
    await h.settle();
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
  });

  testWidgets('space bar held while the window is switched away, or released after entering full screen: lets go, and a drag in progress no longer counts as a pan', (tester) async {
    final h = await start(tester, DevelopTool.local, components: [brush]);
    await tester.sendKeyDownEvent(_space);
    await tester.pump();
    final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(h.c.read(previewPanHoldProvider), isFalse);
    expect(tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).panEnabled, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await g.up();
    await tester.sendKeyUpEvent(_space);
    await h.settle();

    await tester.sendKeyDownEvent(_space);
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    expect(h.c.read(previewPanHoldProvider), isTrue);
    await tester.sendKeyUpEvent(_space);
    expect(h.c.read(previewPanHoldProvider), isFalse);
    await h.settle();
  });

  testWidgets('cursor: a four-way arrow on Windows and a hand on other platforms', (tester) async {
    final h = await start(tester, DevelopTool.local, components: [brush]);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, pointer: 1);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: h.rect.center);
    await tester.pump();
    MouseCursor? cursor() => RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1);
    expect(cursor(), SystemMouseCursors.basic);
    await tester.sendKeyDownEvent(_space);
    await tester.pump();
    await tester.pump();
    expect(cursor(), defaultTargetPlatform == TargetPlatform.windows ? SystemMouseCursors.move : SystemMouseCursors.grab);
    await tester.sendKeyUpEvent(_space);
    await tester.pump();
    await tester.pump();
    expect(cursor(), SystemMouseCursors.basic);
    await h.settle();
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.linux}));
}
