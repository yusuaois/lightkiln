// Cropping in the vertical layout: the panel below shrinks to its lowest to leave room for the
// photo, and returns to its previous height afterwards.
import 'package:e4pix/core/models/crop_ratio.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/histogram_panel.dart';
import 'package:e4pix/widgets/develop/vertical_adjustment_panel.dart';
import 'package:e4pix/widgets/preview/crop_overlay.dart';
import 'package:e4pix/widgets/preview/crop_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/roboto.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  final panel = find.ancestor(of: find.byType(VerticalAdjustmentPanel), matching: find.byType(AnimatedContainer)).first;

  testWidgets('412×915, portrait crop: the photo is higher than the whole preview area was before; after dragging the panel, leaving still returns to the previous height', (tester) async {
    final h = await DevelopHarness.pump(tester, size: const Size(412, 915), source: const SourceInfo(4000, 6000));
    Future<void> drag(double dy) async {
      await tester.dragFrom(tester.getTopLeft(panel) + const Offset(200, 5), Offset(0, dy));
      await h.settle();
    }

    Future<void> crop() async {
      await tester.tap(find.byTooltip('裁剪'));
      await h.settle();
    }

    await drag(60);
    final (before, preview) = (tester.getSize(panel).height, h.rect.height);
    expect(before, lessThan(400));

    for (final leave in [
      () => tester.tap(find.text('取消')),
      () => tester.tap(find.text('应用')),
      () async => h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider).last),
    ]) {
      await crop();
      expect(tester.getSize(panel).height, 160);
      expect(tester.getSize(find.byType(CropOverlay)).height, greaterThan(preview));
      await drag(-100);
      expect(tester.getSize(panel).height, closeTo(260, 20));
      await leave();
      await h.settle();
      expect(h.c.read(cropEditModeProvider), isFalse);
      expect(tester.getSize(panel).height, before);
      expect(h.rect.height, preview);
    }
    await h.finish();
  });

  for (final size in const [Size(360, 640), Size(400, 520), Size(320, 568)]) {
    for (final textScale in [1.0, 1.3]) {
      testWidgets('${size.width.round()}×${size.height.round()}, font scale $textScale: the photo is half as wide as the window, and the whole ratio row reacts to taps', (tester) async {
        if (!await loadRoboto(tester)) return;
        final h = await DevelopHarness.pump(tester, size: size, textScale: textScale);
        await tester.tap(find.byTooltip('裁剪'));
        await h.settle();
        expect(tester.getSize(find.byType(CropOverlay)).width, greaterThanOrEqualTo(size.width / 2));
        final histogram = tester.getRect(find.byType(LiveHistogramPanel));
        expect(histogram.overlaps(tester.getRect(find.byType(CropPanel))), isFalse);
        for (final (label, ratio) in [('原始', CropRatio.original), ('自由', CropRatio.free)]) {
          await tester.tap(find.text(label));
          await tester.pump();
          expect(h.c.read(cropAspectProvider).ratio, ratio);
        }
        await h.finish();
      });
    }
  }
}
