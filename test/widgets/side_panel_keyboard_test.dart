// Typing in the side panel on a landscape phone: when the keyboard leaves too little height, the
// histogram block makes room first, and the field being edited stays above the keyboard.
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/develop_top_bar.dart';
import 'package:lightkiln/widgets/develop/histogram_panel.dart';
import 'package:lightkiln/widgets/develop/horizontal_adjustment_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/roboto.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  testWidgets('915×412, custom text of the watermark: nothing overflows at any keyboard height, and the whole field is above the keyboard; without the keyboard the histogram is back on the same page', (tester) async {
    if (!await loadRoboto(tester)) return;
    const window = Size(915, 412);
    final h = await DevelopHarness.pump(tester, size: window, textScale: 1);
    addTearDown(tester.view.resetViewInsets);
    h.c
        .read(watermarkConfigProvider.notifier)
        .set(
          const WatermarkConfig(enabled: true, showExif: true, exifMode: ExifMode.custom, customExifText: 'Shot on S5'),
        );
    h.c.read(developToolProvider.notifier).set(DevelopTool.watermark);
    await h.settle();

    final histogram = find.byType(LiveHistogramPanel);
    final panel = find.byType(HorizontalAdjustmentPanel);
    final field = find.descendant(of: panel, matching: find.byType(TextField));
    // Switches the histogram to its second page.
    await tester.tap(histogram);
    await tester.pump();
    expect(find.text('LUMA'), findsOneWidget);

    await tester.ensureVisible(field);
    await h.settle();
    await tester.tap(field);
    for (final keyboard in [0.0, 160.0, 200.0, 240.0, 300.0, 0.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard * tester.view.devicePixelRatio);
      await h.settle();
      await tester.pump(const Duration(seconds: 1));
      final reason = 'keyboard $keyboard';
      expect(tester.takeException(), isNull, reason: reason);
      final at = tester.getRect(field);
      expect(at.bottom, lessThanOrEqualTo(window.height - keyboard), reason: reason);
      expect(at.top, greaterThanOrEqualTo(tester.getRect(panel).top), reason: reason);
      expect(field.hitTestable(), findsOneWidget, reason: reason);
      // A panel 340 high has room for the histogram, but not one of 180 or less with the keyboard
      // up. The lowest one needs the room of the toolbar too.
      expect(histogram.hitTestable(), keyboard == 0 ? findsOneWidget : findsNothing, reason: reason);
      expect(find.byType(DevelopTopBar), keyboard < 240 ? findsOneWidget : findsNothing, reason: reason);
    }
    expect(find.text('LUMA').hitTestable(), findsOneWidget);
    await h.finish();
  });
}
