// On a touchscreen, sliders react only to a sideways drag. Pressing one and then scrolling the
// panel, or tapping the track, changes no value and adds no history. On a desktop, a click on the
// track still jumps there. Uses the real theme and real gesture recognition.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';
import 'package:lightkiln/widgets/develop/tracked_slider.dart';

import '../helpers/develop_harness.dart';

const _touch = TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS});
const _desktop = TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.linux, TargetPlatform.macOS});

void main() {
  late ProviderContainer c;
  late double value;

  /// The reported values and every change of the flag, in order.
  late List<Object> log;

  /// A slider in a panel that scrolls vertically, −5 to 5, with a track 400 wide.
  Future<void> show(WidgetTester tester, double start) async {
    value = start;
    log = [];
    c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(isUserDraggingSliderProvider, (_, v) => log.add(v));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          home: Scaffold(
            body: ListView(
              children: [
                const SizedBox(height: 200),
                Align(
                  alignment: Alignment.centerLeft,
                  child: SizedBox(
                    width: 424,
                    child: StatefulBuilder(
                      builder: (context, setState) => DevelopSliderTile(
                        label: 'x',
                        value: value,
                        min: -5,
                        max: 5,
                        onChanged: (v) {
                          log.add(v);
                          setState(() => value = v);
                        },
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 2000),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder slider() => find.byType(TrackedSlider);
  double scrolled(WidgetTester tester) => tester.state<ScrollableState>(find.byType(Scrollable).first).position.pixels;

  /// A point on the track far from the thumb.
  Offset far(WidgetTester tester) => tester.getCenter(slider()) + const Offset(150, 0);

  testWidgets('touch: pressing, waiting and then scrolling up scrolls the panel without changing the value', variant: _touch, (tester) async {
    await show(tester, 0.35);
    final g = await tester.startGesture(far(tester));
    await tester.pump(const Duration(milliseconds: 600));
    for (var i = 0; i < 8; i++) {
      await g.moveBy(const Offset(0, -15));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();
    expect(scrolled(tester), greaterThan(50));
    expect(log, isEmpty);
  });

  testWidgets('touch: a tap or a longer press changes nothing, also for a value whose last digit differs after a conversion between 0–1 and the slider range', variant: _touch, (tester) async {
    for (final start in [0.0, 0.1, 0.35, -1.7, 4.9, 1 / 3]) {
      await show(tester, start);
      await tester.tapAt(far(tester));
      await tester.pumpAndSettle();
      final g = await tester.startGesture(tester.getCenter(slider()));
      await tester.pump(const Duration(milliseconds: 600));
      await g.up();
      await tester.pumpAndSettle();
      expect(log, isEmpty, reason: '$start');
      expect(value, start);
    }
  });

  testWidgets('touch: a sideways drag may start anywhere, and the value follows the finger from where it is', variant: _touch, (tester) async {
    for (final wait in const [Duration.zero, Duration(milliseconds: 600)]) {
      await show(tester, 1);
      final g = await tester.startGesture(far(tester));
      await tester.pump(wait);
      await g.moveBy(const Offset(-kTouchSlop - 1, 0));
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await g.moveBy(const Offset(-8, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(c.read(isUserDraggingSliderProvider), isTrue);
      await g.up();
      await tester.pumpAndSettle();
      // 80 pixels ÷ 400 pixels of track × 10 = 2. The part before the drag is recognized adds at
      // most 0.5.
      expect(value, inInclusiveRange(-1.55, -0.95), reason: '$wait');
      expect((log.first, log.last), (true, false), reason: 'the drag starts first, and then the values are reported');
      expect(log.whereType<bool>(), [true, false]);
    }
  });

  testWidgets('touch: dragging away and back to the original value is still reported', variant: _touch, (tester) async {
    await show(tester, 0);
    final g = await tester.startGesture(tester.getCenter(slider()));
    await g.moveBy(const Offset(kTouchSlop + 1, 0));
    await tester.pump();
    await g.moveBy(const Offset(40, 0));
    await tester.pump();
    final out = value;
    expect(out, greaterThan(0.9));
    await g.moveBy(Offset(-out / 10 * 400, 0));
    await tester.pump();
    await g.up();
    await tester.pumpAndSettle();
    expect(value, closeTo(0, 0.05));
  });

  testWidgets('desktop: a click on the track jumps there and counts as a drag', variant: _desktop, (tester) async {
    await show(tester, 0);
    await tester.tapAt(far(tester), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(value, closeTo(3.75, 0.2));
    expect(log.whereType<bool>(), [true, false]);
    expect(log.first, isTrue);
  });

  testWidgets('desktop: the arrow keys work as before', variant: _desktop, (tester) async {
    await show(tester, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(value, greaterThan(0));
    expect(log.whereType<bool>(), [true, false]);
  });

  testWidgets('whole develop screen: a finger waits on the exposure and then scrolls, and neither document nor history changes', (tester) async {
    final h = await DevelopHarness.pump(tester, size: const Size(1400, 420));
    final tile = find.byWidgetPredicate((w) => w is DevelopSliderTile && w.label == 'exposure');
    final track = tester.getRect(find.descendant(of: tile, matching: find.byType(TrackedSlider)));
    final before = h.c.read(documentProvider);
    final g = await tester.startGesture(track.centerRight - const Offset(40, 0));
    await tester.pump(const Duration(milliseconds: 600));
    for (var i = 0; i < 8; i++) {
      await g.moveBy(const Offset(0, -12));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await h.settle();
    expect(tester.getRect(tile).top, lessThan(track.top - 30), reason: 'the panel scrolled');
    expect(h.c.read(documentProvider).doc, same(before.doc));
    expect(h.c.read(documentProvider).canUndo, before.canUndo);
    await h.finish();
  });
}
