// 局部画笔的大小：范围 0.001–0.30（显示 0.1–30），滑块是对数的（小的一端分得细），默认 0.015。
//
// ① 映射：两端正好是最小 / 最大、单调、往返（值 → 位置 → 值）、中点；显示的写法（< 10 带一位小数）；
// ② 真实的滑块（`BrushStrokeSettings`，局部画笔和减淡 / 加深 / 海绵共用）：拖到两端得到 0.001 / 0.30，显示 0.1 / 30；
//    默认值显示 1.5；
// ③ 别的滑块（硬度）还是线性的。
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_controls.dart';
import 'package:e4pix/widgets/develop/sections/local/local_section.dart';

void main() {
  group('① 映射', () {
    test('两端正好是最小 / 最大；范围之外落在两端', () {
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

    test('单调增，而且是对数的：位置每走一步，半径乘上同一个倍数；中点是 0.1 和 30 的几何平均（1.7）', () {
      var prev = brushRadiusFromSlider(0);
      for (var i = 1; i <= 1000; i++) {
        final v = brushRadiusFromSlider(i / 1000);
        expect(v, greaterThan(prev), reason: '位置 ${i / 1000}');
        if (i < 1000) expect(v / prev, closeTo(math.pow(300, 1 / 1000), 1e-9), reason: '位置 ${i / 1000}');
        prev = v;
      }
      expect(brushRadiusFromSlider(0.5), closeTo(math.sqrt(0.001 * 0.30), 1e-12));
      expect(formatBrushSize(brushRadiusFromSlider(0.5)), '1.7');
    });

    test('往返：值 → 位置 → 值、位置 → 值 → 位置', () {
      for (final v in [0.001, 0.0011, 0.002, 0.005, 0.01, kBrushRadiusDefault, 0.03, 0.075, 0.1, 0.2, 0.2999, 0.30]) {
        expect(brushRadiusFromSlider(brushRadiusToSlider(v)), closeTo(v, v * 1e-12), reason: '半径 $v');
      }
      for (var i = 0; i <= 200; i++) {
        final t = i / 200;
        expect(brushRadiusToSlider(brushRadiusFromSlider(t)), closeTo(t, 1e-12), reason: '位置 $t');
      }
    });

    test('显示：半径 × 100，小于 10 带一位小数，10 以上取整', () {
      expect(formatBrushSize(0.001), '0.1');
      expect(formatBrushSize(0.0015), '0.1'); // 0.15 → 一位小数（浮点的 0.15 略小于 0.15）
      expect(formatBrushSize(0.005), '0.5');
      expect(formatBrushSize(kBrushRadiusDefault), '1.5');
      expect(formatBrushSize(0.03), '3.0');
      expect(formatBrushSize(0.0994), '9.9');
      expect(formatBrushSize(0.0996), '10', reason: '9.96 进到 10：不显示成 10.0');
      expect(formatBrushSize(0.1), '10');
      expect(formatBrushSize(0.1234), '12');
      expect(formatBrushSize(0.30), '30');
    });

    test('默认值 0.015（显示 1.5）', () {
      expect(kBrushRadiusDefault, 0.015);
      expect(const BrushSettings().radius, kBrushRadiusDefault);
      expect(BrushSettings.neutral.radius, kBrushRadiusDefault);
    });
  });

  group('② 真实的滑块', () {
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

    // 第一个 MiniSlider 是「大小」，第二个是「硬度」
    Finder sliderOf(int i) => find.descendant(of: find.byType(MiniSlider).at(i), matching: find.byType(Slider));
    String shownOf(WidgetTester tester, int i) {
      final texts = tester.widgetList<Text>(find.descendant(of: find.byType(MiniSlider).at(i), matching: find.byType(Text)));
      return texts.last.data!;
    }

    double radius() => c.read(brushSettingsProvider).radius;

    testWidgets('默认显示 1.5；拖到最左是 0.001（显示 0.1），拖到最右是 0.30（显示 30）', (tester) async {
      await pump(tester);
      expect(radius(), kBrushRadiusDefault);
      expect(shownOf(tester, 0), '1.5');
      final rect = tester.getRect(sliderOf(0));

      // 从滑块现在的位置拖到最左（拖过头：落在端点上）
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

    testWidgets('滑块的位置是半径的对数：前一半是 0.1–1.7', (tester) async {
      await pump(tester);
      final rect = tester.getRect(sliderOf(0));
      // 点在轨道上：滑块跳到那里。轨道两头各留出滑块的半径，所以只看「中点 ≈ 1.7」和单调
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
        // 等距的位置 → 等比的半径（同样宽的一段轨道：同一个倍数）
        if (i >= 2) expect(seen[i] / seen[i - 1], closeTo(seen[i - 1] / seen[i - 2], 0.02));
      }
      expect(seen[2] / seen[1], greaterThan(2), reason: '0.15 个轨道宽 ≈ 300^0.15 = 2.35 倍（轨道比控件略短，倍数更大）');
      // 外面把半径设成范围之外的值：滑块停在端点，不报错
      c.read(brushSettingsProvider.notifier).setRadius(0.5);
      await tester.pump();
      expect(tester.widget<Slider>(sliderOf(0)).value, 1);
      c.read(brushSettingsProvider.notifier).setRadius(0.0002);
      await tester.pump();
      expect(tester.widget<Slider>(sliderOf(0)).value, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('③ 硬度的滑块仍是线性的：点在中点得到 0.5', (tester) async {
      await pump(tester);
      final rect = tester.getRect(sliderOf(1));
      await tester.tapAt(rect.center);
      await tester.pump();
      expect(c.read(brushSettingsProvider).hardness, closeTo(0.5, 0.01));
      expect(shownOf(tester, 1), '50');
    });
  });
}
