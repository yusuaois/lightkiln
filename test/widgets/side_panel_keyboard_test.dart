// 手机横屏在侧边面板里打字：键盘升起来、高度不够时先不摆直方图那一块，正在填的那一格露在键盘上面
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/histogram_panel.dart';
import 'package:e4pix/widgets/develop/horizontal_adjustment_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/roboto.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  testWidgets('915×412 填水印的自定义文字：键盘多高都不超出，输入框整个在键盘上面；键盘收起直方图回来，还在原来那一页', (tester) async {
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
    // 直方图换到第二页
    await tester.tap(histogram);
    await tester.pump();
    expect(find.text('LUMA'), findsOneWidget);

    await tester.ensureVisible(field);
    await h.settle();
    await tester.tap(field);
    for (final keyboard in [0.0, 160.0, 200.0, 240.0, 0.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard * tester.view.devicePixelRatio);
      await h.settle();
      await tester.pump(const Duration(seconds: 1));
      final reason = '键盘 $keyboard';
      expect(tester.takeException(), isNull, reason: reason);
      final at = tester.getRect(field);
      expect(at.bottom, lessThanOrEqualTo(window.height - keyboard), reason: reason);
      expect(at.top, greaterThanOrEqualTo(tester.getRect(panel).top), reason: reason);
      expect(field.hitTestable(), findsOneWidget, reason: reason);
      // 340 高的面板放得下直方图；开着键盘剩 180 以下，不摆
      expect(histogram.hitTestable(), keyboard == 0 ? findsOneWidget : findsNothing, reason: reason);
    }
    expect(find.text('LUMA').hitTestable(), findsOneWidget);
    await h.finish();
  });
}
