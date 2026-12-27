// Size of the local brush: 0.001 to 0.30, shown as 0.1 to 30, default 0.015. The slider is
// logarithmic, so small sizes get more travel. Tested on the mapping and on the real slider
// (`BrushStrokeSettings`, shared by the local brush and dodge, burn and sponge). The hardness
// slider stays linear.
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';

void main() {
  group('mapping', () {
    test('the ends are exactly the minimum and maximum, and values outside the range go to the ends', () {
      expect(kBrushRadiusMin, 0.001);
      expect(kBrushRadiusMax, 0.30);
      expect(brushRadiusFromSlider(0), kBrushRadiusMin);
      expect(brushRadiusFromSlider(1), kBrushRadiusMax);
      expect(brushRadiusFromSlider(-0.5), kBrushRadiusMin);
      expect(brushRadiusFromSlider(1.5), kBrushRadiusMax);
      expect(brushRadiusFromSlider(double.nan), kBrushRadiusMin);
      expect(brushRadiusToSlider(kBrushRadiusMin), 0);
      expect(brushRadiusToSlider(kBrushRadiusMax), 1);
      expect(brushRadiusToSlider(0), 0);
      expect(brushRadiusToSlider(-1), 0);
      expect(brushRadiusToSlider(5), 1);
      expect(brushRadiusToSlider(double.nan), 0);
    });

    test('increasing and logarithmic: equal steps multiply the radius by the same factor, and the middle is the geometric mean of 0.1 and 30 (1.7)', () {
      var prev = brushRadiusFromSlider(0);
      for (var i = 1; i <= 1000; i++) {
        final v = brushRadiusFromSlider(i / 1000);
        expect(v, greaterThan(prev), reason: 'position ${i / 1000}');
        if (i < 1000) expect(v / prev, closeTo(math.pow(300, 1 / 1000), 1e-9), reason: 'position ${i / 1000}');
        prev = v;
      }
      expect(brushRadiusFromSlider(0.5), closeTo(math.sqrt(0.001 * 0.30), 1e-12));
      expect(formatBrushSize(brushRadiusFromSlider(0.5)), '1.7');
    });

    test('round trips: value → position → value, position → value → position', () {
      for (final v in [0.001, 0.0011, 0.002, 0.005, 0.01, kBrushRadiusDefault, 0.03, 0.075, 0.1, 0.2, 0.2999, 0.30]) {
        expect(brushRadiusFromSlider(brushRadiusToSlider(v)), closeTo(v, v * 1e-12), reason: 'radius $v');
      }
      for (var i = 0; i <= 200; i++) {
        final t = i / 200;
        expect(brushRadiusToSlider(brushRadiusFromSlider(t)), closeTo(t, 1e-12), reason: 'position $t');
      }
    });

    test('display: radius × 100, one decimal under 10, whole numbers from 10', () {
      expect(formatBrushSize(0.001), '0.1');
      expect(formatBrushSize(0.0015), '0.1'); // 0.15 with one decimal. The nearest double is slightly below 0.15.
      expect(formatBrushSize(0.005), '0.5');
      expect(formatBrushSize(kBrushRadiusDefault), '1.5');
      expect(formatBrushSize(0.03), '3.0');
      expect(formatBrushSize(0.0994), '9.9');
      expect(formatBrushSize(0.0996), '10', reason: '9.96 rounds up to 10, not 10.0');
      expect(formatBrushSize(0.1), '10');
      expect(formatBrushSize(0.1234), '12');
      expect(formatBrushSize(0.30), '30');
    });

    test('the default is 0.015, shown as 1.5', () {
      expect(kBrushRadiusDefault, 0.015);
      expect(const BrushSettings().radius, kBrushRadiusDefault);
      expect(BrushSettings.neutral.radius, kBrushRadiusDefault);
    });
  });

  group('real slider', () {
    late ProviderContainer c;
    setUp(() {
      c = ProviderContainer();
      addTearDown(c.dispose);
    });

    Future<void> pump(WidgetTester tester) => tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: Scaffold(body: SizedBox(width: 360, child: BrushStrokeSettings())),
        ),
      ),
    );

    // The first MiniSlider is the size, the second the hardness.
    Finder sliderOf(int i) => find.descendant(of: find.byType(MiniSlider).at(i), matching: find.byType(Slider));
    String shownOf(WidgetTester tester, int i) {
      final texts = tester.widgetList<Text>(find.descendant(of: find.byType(MiniSlider).at(i), matching: find.byType(Text)));
      return texts.last.data!;
    }

    double radius() => c.read(brushSettingsProvider).radius;

    testWidgets('shows 1.5 by default, 0.1 (0.001) at the left end and 30 (0.30) at the right end', (tester) async {
      await pump(tester);
      expect(radius(), kBrushRadiusDefault);
      expect(shownOf(tester, 0), '1.5');
      final rect = tester.getRect(sliderOf(0));

      // Drag from the thumb past the left end, which stops at the end.
      final thumb = Offset(rect.left + rect.width * brushRadiusToSlider(radius()), rect.center.dy);
      var g = await tester.startGesture(thumb);
      await tester.pump();
      await g.moveTo(Offset(rect.left - 80, rect.center.dy));
      await tester.pump();
      expect(c.read(isUserDraggingSliderProvider), isTrue);
      await g.up();
      await tester.pump();
      expect(radius(), kBrushRadiusMin);
      expect(shownOf(tester, 0), '0.1');
      expect(tester.widget<Slider>(sliderOf(0)).value, 0);
      expect(c.read(isUserDraggingSliderProvider), isFalse);

      g = await tester.startGesture(Offset(rect.left + 24, rect.center.dy));
      await tester.pump();
      await g.moveTo(Offset(rect.right + 80, rect.center.dy));
      await tester.pump();
      await g.up();
      await tester.pump();
      expect(radius(), kBrushRadiusMax);
      expect(shownOf(tester, 0), '30');
      expect(tester.widget<Slider>(sliderOf(0)).value, 1);
    });

    testWidgets('the position is the logarithm of the radius: the first half covers 0.1 to 1.7', (tester) async {
      await pump(tester);
      final rect = tester.getRect(sliderOf(0));
      // A tap on the track moves the thumb there. The track is inset by the thumb radius at both
      // ends, so only the middle (about 1.7) and the order are checked.
      await tester.tapAt(rect.center);
      await tester.pump();
      expect(radius() * 100, closeTo(1.73, 0.08));
      final seen = <double>[];
      for (final f in [0.2, 0.35, 0.5, 0.65, 0.8]) {
        await tester.tapAt(Offset(rect.left + rect.width * f, rect.center.dy));
        await tester.pump();
        seen.add(radius());
      }
      for (var i = 1; i < seen.length; i++) {
        expect(seen[i], greaterThan(seen[i - 1]));
        // Equal steps along the track multiply the radius by the same factor.
        if (i >= 2) expect(seen[i] / seen[i - 1], closeTo(seen[i - 1] / seen[i - 2], 0.02));
      }
      expect(seen[2] / seen[1], greaterThan(2), reason: '0.15 of the track is about 300^0.15 = 2.35 times (a little more, since the track is shorter than the control)');
      // A radius outside the range, set from elsewhere, leaves the thumb at the end without an
      // error.
      c.read(brushSettingsProvider.notifier).setRadius(0.5);
      await tester.pump();
      expect(tester.widget<Slider>(sliderOf(0)).value, 1);
      c.read(brushSettingsProvider.notifier).setRadius(0.0002);
      await tester.pump();
      expect(tester.widget<Slider>(sliderOf(0)).value, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the hardness slider stays linear: a tap in the middle gives 0.5', (tester) async {
      await pump(tester);
      final rect = tester.getRect(sliderOf(1));
      await tester.tapAt(rect.center);
      await tester.pump();
      expect(c.read(brushSettingsProvider).hardness, closeTo(0.5, 0.01));
      expect(shownOf(tester, 1), '50');
    });
  });
}
