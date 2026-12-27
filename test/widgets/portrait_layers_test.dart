// Portrait: the curve overlay covers the whole preview area and gives way when something else that
// uses the area opens. The back button closes the topmost one first, one at a time.
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  Future<DevelopHarness> portrait(WidgetTester tester) => DevelopHarness.pump(tester, size: const Size(420, 900));

  void openCurve(DevelopHarness h) => h.c.read(activeOverlayProvider.notifier).open(const CurveActiveOverlay());

  /// Which of the five are open now.
  Set<String> open(DevelopHarness h) => {
    if (h.c.read(cropEditModeProvider)) 'crop',
    if (h.c.read(activeOverlayProvider) is CurveActiveOverlay) 'curve',
    if (h.c.read(colorPickerModeProvider)) 'color picker',
    if (h.c.read(compareViewModeProvider) == CompareViewMode.split) 'side-by-side comparison',
    if (h.c.read(exportSelectionNotifierProvider).multiSelectMode) 'multi-select',
  };

  final turnOn = <String, void Function(DevelopHarness h)>{
    'crop': (h) => h.c.read(cropEditModeProvider.notifier).set(true),
    'curve': openCurve,
    'color picker': (h) => h.c.read(colorPickerModeProvider.notifier).set(true),
    'side-by-side comparison': (h) => h.c.read(compareViewModeProvider.notifier).toggleSplit(),
    'multi-select': (h) => h.c.read(exportSelectionNotifierProvider.notifier).toggleMode(),
  };

  for (final name in ['crop', 'color picker', 'side-by-side comparison']) {
    testWidgets('$name opened with the curve overlay open: the overlay closes', (tester) async {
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

  testWidgets('long press to see the original: the overlay stays', (tester) async {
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
    testWidgets('back button with $name open: closes it and does not ask whether to exit', (tester) async {
      final h = await portrait(tester);
      turnOn[name]!(h);
      await h.settle();
      expect(open(h), {name});
      await back(tester, h);
      expect(open(h), isEmpty);
      expect(find.text('exitConfirmTitle'), findsNothing);
    });
  }

  testWidgets('back button with several open: closes one at a time and asks whether to exit only when none is left', (tester) async {
    final h = await portrait(tester);
    for (final name in ['multi-select', 'side-by-side comparison', 'color picker', 'crop']) {
      turnOn[name]!(h);
    }
    await h.settle();
    await back(tester, h);
    expect(open(h), {'color picker', 'side-by-side comparison', 'multi-select'});
    openCurve(h);
    await h.settle();
    await back(tester, h);
    expect(open(h), {'color picker', 'side-by-side comparison', 'multi-select'});
    await back(tester, h);
    expect(open(h), {'side-by-side comparison', 'multi-select'});
    await back(tester, h);
    expect(open(h), {'multi-select'});
    await back(tester, h);
    expect(open(h), isEmpty);
    expect(find.text('exitConfirmTitle'), findsNothing);
    await back(tester, h);
    expect(find.text('exitConfirmTitle'), findsOneWidget);
  });

  testWidgets('back button: a curve overlay hidden by turning to landscape does not count', (tester) async {
    final h = await DevelopHarness.pump(tester);
    openCurve(h);
    await h.settle();
    expect(find.byType(CurveOverlay), findsNothing);
    await back(tester, h);
    expect(find.text('exitConfirmTitle'), findsOneWidget);
  });
}
