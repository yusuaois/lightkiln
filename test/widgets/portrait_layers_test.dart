// Portrait: the curve overlay covers the whole preview area and gives way when something else that
// uses the area opens. The back button closes the topmost one first, one at a time.
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/light/curve_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  Future<DevelopHarness> portrait(WidgetTester tester) => DevelopHarness.pump(tester, size: const Size(420, 900));

  void openCurve(DevelopHarness h) => h.c.read(activeOverlayProvider.notifier).open(const CurveActiveOverlay());

  /// Which of the five are open now.
  Set<String> open(DevelopHarness h) => {
    if (h.c.read(cropEditModeProvider)) '裁剪',
    if (h.c.read(activeOverlayProvider) is CurveActiveOverlay) '曲线',
    if (h.c.read(colorPickerModeProvider)) '取色',
    if (h.c.read(compareViewModeProvider) == CompareViewMode.split) '左右对比',
    if (h.c.read(exportSelectionNotifierProvider).multiSelectMode) '多选',
  };

  final turnOn = <String, void Function(DevelopHarness h)>{
    '裁剪': (h) => h.c.read(cropEditModeProvider.notifier).set(true),
    '曲线': openCurve,
    '取色': (h) => h.c.read(colorPickerModeProvider.notifier).set(true),
    '左右对比': (h) => h.c.read(compareViewModeProvider.notifier).toggleSplit(),
    '多选': (h) => h.c.read(exportSelectionNotifierProvider.notifier).toggleMode(),
  };

  for (final name in ['裁剪', '取色', '左右对比']) {
    testWidgets('开着曲线浮层，再开$name：浮层关掉', (tester) async {
      final h = await portrait(tester);
      openCurve(h);
      await h.settle();
      expect(find.byType(CurveOverlay), findsOneWidget);
      turnOn[name]!(h);
      await h.settle();
      expect(open(h), {name});
      expect(find.byType(CurveOverlay), findsNothing);
    });
  }

  testWidgets('长按看原图：浮层留着', (tester) async {
    final h = await portrait(tester);
    openCurve(h);
    await h.settle();
    h.c.read(compareViewModeProvider.notifier).startHold();
    await h.settle();
    expect(find.byType(CurveOverlay), findsOneWidget);
    h.c.read(compareViewModeProvider.notifier).endHold();
    await h.settle();
  });

  Future<void> back(WidgetTester tester, DevelopHarness h) async {
    await tester.binding.handlePopRoute();
    await h.settle();
  }

  for (final name in turnOn.keys) {
    testWidgets('返回键：开着$name，收起它，不问退不退出', (tester) async {
      final h = await portrait(tester);
      turnOn[name]!(h);
      await h.settle();
      expect(open(h), {name});
      await back(tester, h);
      expect(open(h), isEmpty);
      expect(find.text('exitConfirmTitle'), findsNothing);
    });
  }

  testWidgets('返回键：开着好几样，一次收一样，都没有了才问退不退出', (tester) async {
    final h = await portrait(tester);
    for (final name in ['多选', '左右对比', '取色', '裁剪']) {
      turnOn[name]!(h);
    }
    await h.settle();
    await back(tester, h);
    expect(open(h), {'取色', '左右对比', '多选'});
    openCurve(h);
    await h.settle();
    await back(tester, h);
    expect(open(h), {'取色', '左右对比', '多选'});
    await back(tester, h);
    expect(open(h), {'左右对比', '多选'});
    await back(tester, h);
    expect(open(h), {'多选'});
    await back(tester, h);
    expect(open(h), isEmpty);
    expect(find.text('exitConfirmTitle'), findsNothing);
    await back(tester, h);
    expect(find.text('exitConfirmTitle'), findsOneWidget);
  });

  testWidgets('返回键：转成横屏后看不见的曲线浮层不算', (tester) async {
    final h = await DevelopHarness.pump(tester);
    openCurve(h);
    await h.settle();
    expect(find.byType(CurveOverlay), findsNothing);
    await back(tester, h);
    expect(find.text('exitConfirmTitle'), findsOneWidget);
  });
}
