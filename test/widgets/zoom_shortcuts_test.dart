// Zoom shortcuts: Ctrl + 0 / 1 / = / − and Z. They work in full screen too. Also covers when they
// do nothing.
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/preview_zoom.dart';
import 'package:lightkiln/core/keybindings/app_action.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/screens/keybinding_settings_screen.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';

void main() {
  final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
  const ctrl = LogicalKeyboardKey.controlLeft;

  PreviewFrame frame(DevelopHarness h) => PreviewFrame(
    viewport: h.rect.size,
    display: h.c.read(hiResDisplaySizeProvider)!,
    output: Size(h.source.width.toDouble(), h.source.height.toDouble()),
    dpr: dpr,
  );
  double percent(DevelopHarness h) => frame(h).ratioOf(h.zoom)! * 100;
  bool aligned(DevelopHarness h) {
    final o = frame(h).originOnScreen(h.transform, h.rect.topLeft);
    return (o - Offset(o.dx.roundToDouble(), o.dy.roundToDouble())).distance < 1e-6;
  }

  /// The output pixel seen at [p] (global coordinates) in the preview area.
  Offset seen(DevelopHarness h, Offset p) {
    final f = frame(h), s = h.zoom, t = h.transform.getTranslation(), l = p - h.rect.topLeft;
    return Offset(
      ((l.dx - t.x) / s - (f.viewport.width - f.display.width) / 2) / f.display.width * f.output!.width,
      ((l.dy - t.y) / s - (f.viewport.height - f.display.height) / 2) / f.display.height * f.output!.height,
    );
  }

  Future<void> press(DevelopHarness h, LogicalKeyboardKey k, {List<LogicalKeyboardKey> held = const []}) async {
    for (final m in held) {
      await h.tester.sendKeyDownEvent(m);
    }
    // The separate + key of a German keyboard.
    final physical = k == LogicalKeyboardKey.add ? PhysicalKeyboardKey.bracketRight : null;
    await h.tester.sendKeyDownEvent(k, physicalKey: physical);
    await h.tester.sendKeyUpEvent(k, physicalKey: physical);
    for (final m in held.reversed) {
      await h.tester.sendKeyUpEvent(m);
    }
    await h.tester.pump();
  }

  /// The dodge brush is in hand.
  void brush(DevelopHarness h) => h.c.read(developToolProvider.notifier).set(DevelopTool.dodgeBurn);

  testWidgets('brush in hand: Ctrl + 1 is 100%, aligned to physical pixels, with the center unchanged; Ctrl + 0 is fit; Z toggles between them', (tester) async {
    final h = await DevelopHarness.pump(tester);
    brush(h);
    await h.settle();
    final at = seen(h, h.rect.center);
    await press(h, LogicalKeyboardKey.digit1, held: [ctrl]);
    expect(percent(h), closeTo(100, 1e-6));
    expect((seen(h, h.rect.center) - at).distance, lessThan(1.5));
    expect(aligned(h), isTrue);
    expect(h.c.read(viewportTransformProvider), h.transform);
    expect(h.c.read(activeShotProvider)?.rating, 0, reason: 'not a rating');
    await press(h, LogicalKeyboardKey.digit0, held: [ctrl]);
    expect(h.transform, Matrix4.identity());
    await press(h, LogicalKeyboardKey.keyZ);
    expect(percent(h), closeTo(100, 1e-6));
    await press(h, LogicalKeyboardKey.keyZ);
    expect(h.transform, Matrix4.identity());
    await h.settle();
  });

  testWidgets('Z zooms around the pointer, or around the center when the pointer is not over the preview', (tester) async {
    final h = await DevelopHarness.pump(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    final p = h.rect.topLeft + Offset(h.rect.width * 0.8, h.rect.height * 0.35);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(p);
    await tester.pump();
    var at = seen(h, p);
    await press(h, LogicalKeyboardKey.keyZ);
    expect(percent(h), closeTo(100, 1e-6));
    expect((seen(h, p) - at).distance, lessThan(1.5));
    await press(h, LogicalKeyboardKey.keyZ);
    // Moves outside the preview area.
    await mouse.moveTo(Offset(h.rect.right + 5, h.rect.center.dy));
    await tester.pump();
    at = seen(h, h.rect.center);
    await press(h, LogicalKeyboardKey.keyZ);
    expect((seen(h, h.rect.center) - at).distance, lessThan(1.5));
    await h.settle();
  });

  /// Where the picture is on screen now (global coordinates).
  Rect picture(DevelopHarness h) {
    final f = frame(h);
    return (f.originOnScreen(h.transform, h.rect.topLeft) / dpr) & (f.display * h.zoom);
  }

  // Within one physical pixel, since it is rounded to physical pixels.
  final Matcher still = lessThan(1 / dpr + 1e-6);

  for (final (name, source, at) in [
    ('portrait photo, left', const SourceInfo(3000, 9000), (Rect v, Rect p) => Offset((v.left + p.left) / 2, v.center.dy - 90)),
    ('portrait photo, right', const SourceInfo(3000, 9000), (Rect v, Rect p) => Offset((v.right + p.right) / 2, v.center.dy)),
    ('landscape photo, top', const SourceInfo(9000, 2000), (Rect v, Rect p) => Offset(v.center.dx + 70, (v.top + p.top) / 2)),
    ('landscape photo, bottom', const SourceInfo(9000, 2000), (Rect v, Rect p) => Offset(v.center.dx, (v.bottom + p.bottom) / 2)),
  ]) {
    testWidgets('Z with the pointer on the black bar outside the photo: the nearest edge stays in place ($name)', (tester) async {
      final h = await DevelopHarness.pump(tester, source: source);
      final before = picture(h), pointer = at(h.rect, before);
      expect(before.contains(pointer), isFalse);
      expect(h.rect.contains(pointer), isTrue);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(pointer);
      await tester.pump();
      final on = Offset(pointer.dx.clamp(before.left, before.right), pointer.dy.clamp(before.top, before.bottom));
      final point = seen(h, on);
      await press(h, LogicalKeyboardKey.keyZ);
      expect(percent(h), closeTo(100, 1e-6));
      expect(aligned(h), isTrue);
      expect((seen(h, on) - point).distance, lessThan(1.5), reason: 'does not move along the edge either');
      final after = picture(h);
      if (pointer.dx < before.left) expect((after.left - before.left).abs(), still);
      if (pointer.dx > before.right) expect((after.right - before.right).abs(), still);
      if (pointer.dy < before.top) expect((after.top - before.top).abs(), still);
      if (pointer.dy > before.bottom) expect((after.bottom - before.bottom).abs(), still);
      await h.settle();
    });
  }

  testWidgets('zoomed in and dragged so that a black bar is in the center: zooming one step in or out keeps the edge of the photo that faces the center in place', (tester) async {
    final h = await DevelopHarness.pump(tester, source: const SourceInfo(3000, 9000));
    await press(h, LogicalKeyboardKey.digit1, held: [ctrl]);
    // Drags the left edge of the photo to a little right of the center. The first small part only
    // makes it a drag.
    final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    await g.moveBy(const Offset(40, 0));
    await tester.pump();
    final by = h.rect.center.dx + 60 - picture(h).left;
    for (var i = 1; i <= 10; i++) {
      await g.moveBy(Offset(by / 10, 0), timeStamp: Duration(milliseconds: 100 * i));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(milliseconds: 300));
    await g.up(timeStamp: const Duration(milliseconds: 1500));
    await h.settle();
    final left = picture(h).left;
    expect(left, greaterThan(h.rect.center.dx + 20));
    expect(left, lessThan(h.rect.right - 20));
    await press(h, LogicalKeyboardKey.equal, held: [ctrl]);
    expect(percent(h), closeTo(150, 1e-6));
    expect((picture(h).left - left).abs(), still);
    await press(h, LogicalKeyboardKey.minus, held: [ctrl]);
    expect(percent(h), closeTo(100, 1e-6));
    expect((picture(h).left - left).abs(), still);
    await h.settle();
  });

  testWidgets('step by step: all kinds of plus and minus keys, the numeric keypad, with Shift, ⌘; not with Alt held too', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await press(h, LogicalKeyboardKey.numpad1, held: [ctrl]);
    expect(percent(h), closeTo(100, 1e-6));
    const shift = LogicalKeyboardKey.shiftLeft, meta = LogicalKeyboardKey.metaLeft, alt = LogicalKeyboardKey.altRight;
    for (final (key, held, want) in [
      (LogicalKeyboardKey.equal, [ctrl], 150),
      (LogicalKeyboardKey.equal, [ctrl, shift], 200),
      (LogicalKeyboardKey.add, [ctrl], 300),
      (LogicalKeyboardKey.numpadAdd, [meta], 400),
      (LogicalKeyboardKey.minus, [ctrl], 300),
      (LogicalKeyboardKey.numpadSubtract, [ctrl], 200),
      (LogicalKeyboardKey.equal, [ctrl, alt], 200),
      (LogicalKeyboardKey.digit0, [ctrl, alt], 200),
      (LogicalKeyboardKey.equal, <LogicalKeyboardKey>[], 200),
    ]) {
      await press(h, key, held: held);
      expect(percent(h), closeTo(want, 1e-6), reason: '${key.debugName} + ${held.map((k) => k.debugName)}');
    }
    // Down to fit at the smallest and 800% at the largest.
    for (var i = 0; i < 12; i++) {
      await press(h, LogicalKeyboardKey.minus, held: [ctrl]);
    }
    expect(h.transform, Matrix4.identity());
    for (var i = 0; i < 15; i++) {
      await press(h, LogicalKeyboardKey.equal, held: [ctrl]);
    }
    expect(percent(h), closeTo(800, 1e-6));
    await press(h, LogicalKeyboardKey.numpad0, held: [ctrl]);
    expect(h.transform, Matrix4.identity());
    await h.settle();
  });

  testWidgets('small image: Ctrl + 1 does nothing, and Z toggles between fit and 2×', (tester) async {
    final h = await DevelopHarness.pump(tester, source: const SourceInfo(800, 600));
    await press(h, LogicalKeyboardKey.digit1, held: [ctrl]);
    expect(h.transform, Matrix4.identity());
    await press(h, LogicalKeyboardKey.keyZ);
    expect(h.zoom, closeTo(2, 1e-9));
    await press(h, LogicalKeyboardKey.keyZ);
    expect(h.transform, Matrix4.identity());
    await h.settle();
  });

  testWidgets('held key: counts once; with Ctrl + Z where Ctrl is released first, the repeated Z does not toggle the zoom', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
    final once = h.transform.clone();
    expect(percent(h), closeTo(100, 1e-6));
    for (var i = 0; i < 3; i++) {
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyZ), isTrue, reason: 'repeats count as handled');
      expect(h.transform, once);
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);

    await tester.sendKeyDownEvent(ctrl);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(ctrl);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
    expect(h.transform, once);
    await h.settle();
  });

  testWidgets('during a stroke: these keys do not move the picture, only after the release', (tester) async {
    final h = await DevelopHarness.pump(tester);
    brush(h);
    await h.settle();
    final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    await g.moveBy(const Offset(20, 5));
    await tester.pump();
    expect(h.c.read(renderSchedulerProvider).interacting, isTrue, reason: 'painting');
    await press(h, LogicalKeyboardKey.digit1, held: [ctrl]);
    await press(h, LogicalKeyboardKey.keyZ);
    await press(h, LogicalKeyboardKey.equal, held: [ctrl]);
    expect(h.transform, Matrix4.identity());
    await g.up();
    await h.settle();
    await press(h, LogicalKeyboardKey.keyZ);
    expect(percent(h), closeTo(100, 1e-6));
    await h.settle();
  });

  testWidgets('picture still moving after the release: Ctrl + 1 stops at 100% with the center unchanged, and dragging works as usual afterwards', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await press(h, LogicalKeyboardKey.equal, held: [ctrl]);
    for (var i = 0; i < 5; i++) {
      await press(h, LogicalKeyboardKey.equal, held: [ctrl]);
    }
    Future<TestGesture> fling() async {
      final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
      for (var i = 1; i <= 6; i++) {
        await g.moveBy(const Offset(-23, -11), timeStamp: Duration(milliseconds: 16 * i));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up(timeStamp: const Duration(milliseconds: 100));
      return g;
    }

    await fling();
    await tester.pump(const Duration(milliseconds: 16));
    final a = h.transform.clone();
    await tester.pump(const Duration(milliseconds: 32));
    expect(h.transform, isNot(a), reason: 'moving');
    final at = seen(h, h.rect.center);
    await press(h, LogicalKeyboardKey.digit1, held: [ctrl]);
    final m = h.transform.clone();
    expect(percent(h), closeTo(100, 1e-6));
    expect((seen(h, h.rect.center) - at).distance, lessThan(1.5));
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(h.transform, m, reason: 'frame $i');
    }
    await fling();
    await h.settle();
    expect(h.transform, isNot(m));

    // Back to fit while it is moving.
    await fling();
    await tester.pump(const Duration(milliseconds: 48));
    await press(h, LogicalKeyboardKey.digit0, held: [ctrl]);
    await h.settle();
    expect(h.transform, Matrix4.identity());
  });

  testWidgets('not handled while cropping or in the watermark preview', (tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(cropEditModeProvider.notifier).set(true);
    await h.settle();
    Future<bool> ctrl1() async {
      await tester.sendKeyDownEvent(ctrl);
      final handled = await tester.sendKeyDownEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyUpEvent(ctrl);
      return handled;
    }

    expect(await ctrl1(), isFalse);
    expect(await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ), isFalse);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
    expect(h.transform, Matrix4.identity());
    h.c.read(cropEditModeProvider.notifier).set(false);
    await h.settle();
    expect(await ctrl1(), isTrue);
    h.c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig(enabled: true));
    h.c.read(developToolProvider.notifier).set(DevelopTool.watermark);
    await h.settle();
    expect(await ctrl1(), isFalse);
    h.c.read(developToolProvider.notifier).set(DevelopTool.light);
    await h.settle();
    expect(await ctrl1(), isTrue, reason: 'the watermark is on, but this is not the watermark page');
    await h.settle();
  });

  testWidgets('full screen: zoom keys work as usual, the full screen key leaves it, and other keys are not used', (tester) async {
    final h = await DevelopHarness.pump(tester);
    await press(h, LogicalKeyboardKey.f11);
    await h.settle();
    expect(h.c.read(fullscreenPreviewProvider), isTrue);
    await press(h, LogicalKeyboardKey.digit1, held: [ctrl]);
    expect(percent(h), closeTo(100, 1e-6));
    await press(h, LogicalKeyboardKey.equal, held: [ctrl]);
    expect(percent(h), closeTo(150, 1e-6));
    await press(h, LogicalKeyboardKey.keyZ);
    expect(h.transform, Matrix4.identity());
    await press(h, LogicalKeyboardKey.digit3);
    await press(h, LogicalKeyboardKey.keyR);
    await press(h, LogicalKeyboardKey.arrowDown);
    expect(h.c.read(activeShotProvider)?.rating, 0);
    expect(h.c.read(cropEditModeProvider), isFalse);
    expect(h.c.read(activeShotPathProvider), h.a);
    await press(h, LogicalKeyboardKey.f11);
    await h.settle();
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
    await press(h, LogicalKeyboardKey.keyZ);
    expect(percent(h), closeTo(100, 1e-6), reason: 'uses the preview that is attached now');
    await h.settle();
  });

  group('key bindings', () {
    Future<Map<AppAction, LogicalKeyboardKey?>> load(Map<String, Object> prefs) async {
      SharedPreferences.setMockInitialValues(prefs);
      final c = ProviderContainer();
      addTearDown(c.dispose);
      c.listen(keybindingServiceProvider, (_, _) {});
      await pumpEventQueue();
      return c.read(keybindingServiceProvider).bindings;
    }

    test('"crop = Z" stored earlier: the new action is empty and the crop keeps its key; without a stored Z it uses the default', () async {
      final z = LogicalKeyboardKey.keyZ.keyId, l = LogicalKeyboardKey.keyL.keyId;
      final b = await load({'keybindings_v1': '{"enterCrop": $z, "flagPick": null, "rate0": $l}'});
      expect(b[AppAction.enterCrop], LogicalKeyboardKey.keyZ);
      expect(b.containsKey(AppAction.zoomToggle), isTrue);
      expect(b[AppAction.zoomToggle], isNull);
      expect(b[AppAction.flagPick], isNull, reason: 'a cleared binding stays empty');
      expect(b[AppAction.rate0], LogicalKeyboardKey.keyL);
      expect(b[AppAction.toggleMaskOverlay], LogicalKeyboardKey.keyO);
      expect(b[AppAction.rate1], LogicalKeyboardKey.digit1);
    });

    test('something else stored: the new action is Z', () async {
      final b = await load({'keybindings_v1': '{"enterCrop": ${LogicalKeyboardKey.keyC.keyId}}'});
      expect(b[AppAction.zoomToggle], LogicalKeyboardKey.keyZ);
    });

    testWidgets('every action has a row on the settings page', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(900, 4000);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(const ProviderScope(child: MaterialApp(home: KeybindingSettingsScreen())));
      await tester.pump();
      for (final a in AppAction.values) {
        expect(find.text(a.labelKey), findsOneWidget, reason: a.name);
      }
    });
  });
}
