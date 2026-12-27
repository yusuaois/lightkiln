// Dragging with the right mouse button while Alt is held: sideways changes the brush size, up and
// down the hardness. The direction that first moves 8 logical pixels decides which. The ring stays
// where the button went down.
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/screens/keybinding_settings_screen.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/preview/brush_cursor.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

const _alt = LogicalKeyboardKey.altLeft;
const _local = NodeId('l_a');

LocalAdjustment _brushLocal() => LocalAdjustment(
  id: _local,
  components: const [BrushComponent(id: NodeId('c_a'))],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

/// The default platform in tests is Android.
const _desktop = TargetPlatformVariant({TargetPlatform.windows});

/// The cursor: its position on screen, the brush tip drawn, the length of one screen pixel on the
/// canvas, and whether it has a minus sign.
typedef _Cursor = ({Offset at, BrushTip? tip, double markScale, bool minus});

void main() {
  Future<DevelopHarness> open(
    WidgetTester tester,
    DevelopTool tool, {
    List<LocalAdjustment> locals = const [],
    NodeId? selected,
    Map<String, Object> prefs = const {},
  }) async {
    final h = await DevelopHarness.pump(tester, prefs: prefs);
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: locals));
    h.c.read(selectedLocalIdProvider.notifier).set(selected);
    h.c.read(developToolProvider.notifier).set(tool);
    await h.settle();
    return h;
  }

  Future<DevelopHarness> openLocal(WidgetTester tester, {Map<String, Object> prefs = const {}}) =>
      open(tester, DevelopTool.local, locals: [_brushLocal()], selected: _local, prefs: prefs);

  BrushSettings brush(DevelopHarness h) => h.c.read(brushSettingsProvider);
  BrushSettingsNotifier brushes(DevelopHarness h) => h.c.read(brushSettingsProvider.notifier);

  /// The cursor the overlay draws now, or null.
  _Cursor? cursor(DevelopHarness h) {
    for (final e in find.byType(CustomPaint).evaluate()) {
      final (at, tip, scale, minus) = switch ((e.widget as CustomPaint).painter) {
        LocalMaskOverlayPainter(:final cursor, :final tip, :final markScale, :final erases) => (
          cursor,
          tip,
          markScale,
          erases,
        ),
        RetouchOverlayPainter(:final cursor, :final tip, :final markScale) => (cursor, tip, markScale, false),
        _ => (null, null, 1.0, false),
      };
      if (at == null) continue;
      return (at: (e.renderObject! as RenderBox).localToGlobal(at), tip: tip, markScale: scale, minus: minus);
    }
    return null;
  }

  double ring(DevelopHarness h) {
    final c = cursor(h)!;
    return c.tip!.screenRadius(c.markScale);
  }

  /// Holds Alt and presses the right button at [at], by default the center of the preview area.
  /// [body] drags.
  Future<void> drag(
    DevelopHarness h,
    Future<void> Function(TestGesture g) body, {
    Offset? at,
    bool alt = true,
    int buttons = kSecondaryMouseButton,
  }) async {
    final p = at ?? h.rect.center;
    final g = await h.tester.createGesture(kind: PointerDeviceKind.mouse, buttons: buttons);
    await g.addPointer(location: p);
    await g.moveTo(p);
    await h.tester.pump();
    if (alt) await h.tester.sendKeyDownEvent(_alt);
    await g.down(p);
    await h.tester.pump();
    await body(g);
    if (alt && HardwareKeyboard.instance.isAltPressed) await h.tester.sendKeyUpEvent(_alt);
    await g.removePointer();
    await h.settle();
  }

  Future<void> move(DevelopHarness h, TestGesture g, Offset by, {int steps = 1}) async {
    for (var i = 0; i < steps; i++) {
      await g.moveBy(by / steps.toDouble());
      await h.tester.pump();
    }
  }

  void expectNoEdit(DevelopHarness h, DocumentState before) {
    final now = h.c.read(documentProvider);
    expect(now.doc, before.doc);
    expect((now.history.length, now.index), (before.history.length, before.index));
    expect(h.c.read(isUserDraggingSliderProvider), isFalse);
    expect(h.c.read(renderSchedulerProvider).interacting, isFalse);
  }

  for (final zoomed in [false, true]) {
    testWidgets('${zoomed ? 'zoomed in 3×' : 'fit'}: dragging right by 38 makes the ring 30 larger in radius on screen; dragging up or down by 48 changes the hardness by 20%', (tester) async {
      final h = await openLocal(tester);
      if (zoomed) {
        final viewer = tester.widget<InteractiveViewer>(find.byType(InteractiveViewer));
        final v = h.rect.size;
        viewer.transformationController!.value = Matrix4.identity()
          ..translateByDouble(-v.width, -v.height, 0, 1)
          ..scaleByDouble(3, 3, 1, 1);
        await h.settle();
        expect(h.zoom, closeTo(3, 1e-9));
      }
      final before = h.c.read(documentProvider), transform = h.transform.clone();
      brushes(h).setRadius(0.05);
      brushes(h).setHardness(0.5);
      await drag(h, (g) async {
        final r0 = ring(h), at = cursor(h)!.at;
        await move(h, g, const Offset(38, 0));
        expect(ring(h), closeTo(r0 + 30, 1e-6));
        expect(cursor(h)!.at, offsetMoreOrLessEquals(at), reason: 'the ring stays where the button went down');
        await move(h, g, const Offset(-60, 0), steps: 4);
        expect(ring(h), closeTo(r0 - 30, 1e-6), reason: 'left makes it smaller');
        expect(brush(h).hardness, 0.5);
        await g.up();
      });
      for (final (dy, want) in [(48.0, 0.7), (-48.0, 0.3)]) {
        brushes(h).setHardness(0.5);
        final r = brush(h).radius;
        await drag(h, (g) async {
          await move(h, g, Offset(0, dy), steps: 6);
          expect(brush(h).hardness, closeTo(want, 1e-9), reason: 'up is softer, down is harder');
          await g.up();
        });
        expect(brush(h).hardness, closeTo(want, 1e-9));
        expect(brush(h).radius, r);
      }
      expect(h.transform, transform, reason: 'the picture does not move');
      expectNoEdit(h, before);
      await h.finish();
    }, variant: _desktop);
  }

  testWidgets('the direction that moves 8 pixels first decides and does not change midway; the value does not jump at that moment; released before that, nothing changes', (tester) async {
    final h = await openLocal(tester);
    brushes(h).setRadius(0.05);
    brushes(h).setHardness(0.5);
    await drag(h, (g) async {
      await move(h, g, const Offset(7, 7));
      expect((brush(h).radius, brush(h).hardness), (0.05, 0.5));
      await g.up();
    });
    expect((brush(h).radius, brush(h).hardness), (0.05, 0.5));
    await drag(h, (g) async {
      await move(h, g, const Offset(5, 3));
      await move(h, g, const Offset(3, 2));
      expect((brush(h).radius, brush(h).hardness), (0.05, 0.5), reason: 'at the moment it reaches 8 pixels');
      await move(h, g, const Offset(2, 90), steps: 5);
      expect(brush(h).hardness, 0.5, reason: 'sideways came first');
      expect(brush(h).radius, greaterThan(0.05));
      await g.up();
    });
    brushes(h).setRadius(0.05);
    await drag(h, (g) async {
      await move(h, g, const Offset(6, -9));
      await move(h, g, const Offset(90, -20), steps: 5);
      expect(brush(h).radius, 0.05);
      expect(brush(h).hardness, closeTo(0.5 - 0.105, 1e-9));
      await g.up();
    });
    await h.finish();
  }, variant: _desktop);

  testWidgets('stops at both ends; goes on after Alt is released midway; the ring returns to the pointer after the right button is released', (tester) async {
    final h = await openLocal(tester);
    brushes(h).setRadius(0.05);
    await drag(h, (g) async {
      final at = cursor(h)!.at;
      await move(h, g, const Offset(20, 0));
      await tester.sendKeyUpEvent(_alt);
      final r = brush(h).radius;
      await move(h, g, const Offset(20, 0));
      expect(brush(h).radius, greaterThan(r));
      await move(h, g, const Offset(-400, 0));
      expect(brush(h).radius, kBrushRadiusMin);
      expect(cursor(h)!.at, offsetMoreOrLessEquals(at));
      await move(h, g, const Offset(400, 30));
      await g.up();
      await tester.pump();
      expect(cursor(h)!.at, offsetMoreOrLessEquals(at + const Offset(40, 30), epsilon: 1e-6));
    });
    await h.finish();
  }, variant: _desktop);

  testWidgets('left button pressed and right button released midway: stops there and does not paint', (tester) async {
    final h = await openLocal(tester);
    final before = h.c.read(documentProvider);
    brushes(h).setRadius(0.05);
    final p = h.rect.center;
    final mouse = TestPointer(1, PointerDeviceKind.mouse, null, kSecondaryMouseButton);
    await tester.sendEventToBinding(mouse.hover(p));
    await tester.sendKeyDownEvent(_alt);
    await tester.sendEventToBinding(mouse.down(p));
    await tester.sendEventToBinding(mouse.move(p + const Offset(30, 0)));
    await tester.sendEventToBinding(
      mouse.move(p + const Offset(40, 0), buttons: kSecondaryMouseButton | kPrimaryMouseButton),
    );
    final r = brush(h).radius;
    expect(r, greaterThan(0.05));
    await tester.sendEventToBinding(mouse.move(p + const Offset(40, 0), buttons: kPrimaryMouseButton));
    await tester.sendEventToBinding(mouse.move(p + const Offset(90, 0), buttons: kPrimaryMouseButton));
    await tester.pump();
    expect(brush(h).radius, r);
    await tester.sendEventToBinding(mouse.up());
    await tester.sendKeyUpEvent(_alt);
    await tester.sendEventToBinding(mouse.removePointer());
    await tester.pump();
    expectNoEdit(h, before);
    await h.finish();
  }, variant: _desktop);

  testWidgets('dragged out of the preview area, canceled, or the app is left: the value stays, and a normal left button paints afterwards', (tester) async {
    final h = await openLocal(tester);
    Future<void> paints() async {
      final n = h.c.read(documentProvider).history.length;
      final g = await tester.startGesture(h.rect.center - const Offset(40, 0), kind: PointerDeviceKind.mouse);
      await move(h, g, const Offset(80, 0), steps: 5);
      await g.up();
      await g.removePointer();
      await h.settle();
      expect(h.c.read(documentProvider).history.length, n + 1);
    }

    brushes(h).setRadius(0.05);
    final out = h.rect.centerRight + const Offset(60, 0);
    await drag(h, (g) async {
      final at = cursor(h)!.at;
      await g.moveTo(out);
      await tester.pump();
      expect(brush(h).radius, kBrushRadiusMax);
      expect(cursor(h)!.at, offsetMoreOrLessEquals(at), reason: 'the ring is still there while dragging outside');
      await g.moveTo(at + const Offset(28, 0));
      await tester.pump();
      await g.cancel();
      await tester.pump();
    });
    final kept = brush(h).radius;
    expect(kept, greaterThan(0.05));
    expect(kept, lessThan(kBrushRadiusMax));
    expect(cursor(h), isNull, reason: 'the pointer is gone');
    await paints();
    expect(brush(h).radius, kept);

    late double left;
    await drag(h, (g) async {
      await move(h, g, const Offset(-30, 0));
      left = brush(h).radius;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await move(h, g, const Offset(-10, 0));
      expect(brush(h).radius, left, reason: 'does not follow after the app was left');
      await g.up();
    });
    expect(brush(h).radius, left);
    await paints();
    await h.finish();
  }, variant: _desktop);

  testWidgets('released outside the preview area: the ring goes away', (tester) async {
    final h = await openLocal(tester);
    await drag(h, (g) async {
      await g.moveTo(h.rect.centerRight + const Offset(60, 0));
      await tester.pump();
      await g.up();
      await tester.pump();
      expect(cursor(h), isNull);
    });
    await h.finish();
  }, variant: _desktop);

  for (final tool in [DevelopTool.local, DevelopTool.dodgeBurn, DevelopTool.sponge, DevelopTool.historyRestore]) {
    testWidgets('${tool.name}: no minus sign in the ring during the drag; it comes back if Alt is still held at the release', (tester) async {
      final h = await open(
        tester,
        tool,
        locals: [if (tool == DevelopTool.local) _brushLocal()],
        selected: tool == DevelopTool.local ? _local : null,
      );
      final g = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await g.addPointer(location: h.rect.center);
      await g.moveTo(h.rect.center);
      await tester.sendKeyDownEvent(_alt);
      await tester.pump();
      expect(cursor(h)!.minus, isTrue);
      await g.down(h.rect.center);
      await tester.pump();
      expect(cursor(h)!.minus, isFalse, reason: 'just pressed');
      await move(h, g, const Offset(20, 0));
      expect(cursor(h)!.minus, isFalse);
      await g.up();
      await tester.pump();
      expect(cursor(h)!.minus, isTrue, reason: 'after the release');
      await tester.sendKeyUpEvent(_alt);
      await g.removePointer();
      await h.finish();
    }, variant: _desktop);
  }

  testWidgets('the right button without Alt, Alt + middle button, and Alt + right button with the space bar held do not change the size', (tester) async {
    final h = await openLocal(tester);
    final r = brush(h).radius;
    await drag(h, (g) async {
      await move(h, g, const Offset(40, 0));
      await g.up();
    }, alt: false);
    await drag(h, (g) async {
      await move(h, g, const Offset(40, 0));
      await g.up();
    }, buttons: kMiddleMouseButton);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await drag(h, (g) async {
      await move(h, g, const Offset(40, 0));
      await g.up();
    });
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    expect(brush(h).radius, r);
    await h.finish();
  }, variant: _desktop);

  testWidgets('pen mode on and zoomed in: the picture does not move', (tester) async {
    final h = await openLocal(tester, prefs: {'stylus_mode': true, 'stylus_mode_prompted': true});
    expect(h.c.read(stylusModeProvider).enabled, isTrue);
    final viewer = tester.widget<InteractiveViewer>(find.byType(InteractiveViewer));
    viewer.transformationController!.value = Matrix4.identity()
      ..translateByDouble(-h.rect.width, -h.rect.height, 0, 1)
      ..scaleByDouble(3, 3, 1, 1);
    await h.settle();
    final m = h.transform.clone(), r = brush(h).radius;
    await drag(h, (g) async {
      await move(h, g, const Offset(60, 20), steps: 6);
      await g.up();
    });
    expect(h.transform, m);
    expect(brush(h).radius, greaterThan(r));
    await drag(h, (g) async {
      await move(h, g, const Offset(60, 20), steps: 6);
      await g.up();
    }, alt: false);
    expect(h.transform, isNot(m), reason: 'the right button without Alt still pans');
    await h.finish();
  }, variant: _desktop);

  testWidgets('does nothing on Android', (tester) async {
    expect(defaultTargetPlatform, TargetPlatform.android);
    final h = await openLocal(tester);
    final r = brush(h).radius;
    await drag(h, (g) async {
      await move(h, g, const Offset(60, 0), steps: 3);
      await g.up();
    });
    expect(brush(h).radius, r);
    await h.finish();
  });

  testWidgets('each of the four retouch tools changes its own brush, also without a sample or source; changing the tool midway stops it', (tester) async {
    final h = await open(tester, DevelopTool.spotRemove);
    final before = h.c.read(documentProvider);
    RetouchBrush of(RetouchToolKind k) => h.c.read(retouchToolProvider).brushOf(k);
    for (final k in RetouchToolKind.values) {
      h.c.read(developToolProvider.notifier).set(k.tool);
      await h.settle();
      final others = {for (final o in RetouchToolKind.values) if (o != k) o: of(o).radius};
      final was = of(k);
      await drag(h, (g) async {
        await move(h, g, const Offset(38, 0));
        await g.up();
      });
      final width = tester.getSize(find.byType(RetouchOverlay)).width;
      expect(of(k).radius, closeTo(was.radius + 30 / width, 1e-9), reason: k.name);
      await drag(h, (g) async {
        await move(h, g, const Offset(0, -28));
        await g.up();
      });
      expect(of(k).hardness, closeTo(was.hardness - 0.1, 1e-9), reason: k.name);
      expect(h.c.read(retouchToolProvider).source, isNull, reason: 'not taken as a sample');
      for (final MapEntry(key: o, value: r) in others.entries) {
        expect(of(o).radius, r);
      }
    }
    final heal = of(RetouchToolKind.heal).radius;
    h.c.read(developToolProvider.notifier).set(DevelopTool.spotRemove);
    await h.settle();
    await drag(h, (g) async {
      await move(h, g, const Offset(-20, 0));
      h.c.read(developToolProvider.notifier).set(RetouchToolKind.heal.tool);
      await tester.pump();
      await move(h, g, const Offset(-20, 0));
      await g.up();
    });
    expect(of(RetouchToolKind.heal).radius, heal);
    expectNoEdit(h, before);
    await h.finish();
  }, variant: _desktop);

  testWidgets('brush group on the settings page: the note mentions the drag with the right button, but not on Android', (tester) async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(900, 4000);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(const ProviderScope(child: MaterialApp(home: KeybindingSettingsScreen())));
    await tester.pump();
    final hint = find.text('按住 Alt 并拖动鼠标右键：左右调整大小，上下调整硬度');
    expect(find.text('按住 Shift 调整硬度，按住 Alt 擦除'), findsOneWidget);
    expect(hint, defaultTargetPlatform == TargetPlatform.android ? findsNothing : findsOneWidget);
    if (defaultTargetPlatform != TargetPlatform.android) {
      expect(tester.getTopLeft(hint).dy, lessThan(tester.getTopLeft(find.text('画笔变小')).dy));
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.android}));
}
