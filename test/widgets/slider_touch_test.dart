// On a touchscreen, sliders react only to a sideways drag. Pressing one and then scrolling the
// panel, or tapping the track, changes no value and adds no history. On a desktop, a click on the
// track still jumps there. Uses the real theme and real gesture recognition.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/shared.dart';
import 'package:e4pix/widgets/develop/tracked_slider.dart';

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

  testWidgets('触屏：按着停一下再往上滚，面板滚了，数值没动', variant: _touch, (tester) async {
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

  testWidgets('触屏：点一下、按久一点再放开，都不动。0–1 和滑块的范围来回换算差在末位的数也一样', variant: _touch, (tester) async {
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

  testWidgets('触屏：从哪里横着拖都行，数值从现在的地方跟着手指走', variant: _touch, (tester) async {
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
      expect((log.first, log.last), (true, false), reason: '先算开始拖，再报数值');
      expect(log.whereType<bool>(), [true, false]);
    }
  });

  testWidgets('触屏：拖出去再拖回原来的数，照样报', variant: _touch, (tester) async {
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

  testWidgets('电脑：点轨道就跳到那里，算一次拖动', variant: _desktop, (tester) async {
    await show(tester, 0);
    await tester.tapAt(far(tester), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(value, closeTo(3.75, 0.2));
    expect(log.whereType<bool>(), [true, false]);
    expect(log.first, isTrue);
  });

  testWidgets('电脑：方向键照样动', variant: _desktop, (tester) async {
    await show(tester, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(value, greaterThan(0));
    expect(log.whereType<bool>(), [true, false]);
  });

  testWidgets('整个开发页：手指在曝光上停一下再滚，文档和历史都不变', (tester) async {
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
    expect(tester.getRect(tile).top, lessThan(track.top - 30), reason: '面板滚了');
    expect(h.c.read(documentProvider).doc, same(before.doc));
    expect(h.c.read(documentProvider).canUndo, before.canUndo);
    await h.finish();
  });
}
