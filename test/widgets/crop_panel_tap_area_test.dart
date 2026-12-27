// Crop panel with Reset, Cancel and Apply in the same row as the ratios: the area that reacts to
// taps is as high as the row.
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/crop_ratio.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/roboto.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  for (final size in [const Size(412, 915), const Size(915, 412), const Size(360, 780)]) {
    testWidgets('${size.width.round()}×${size.height.round()}: taps above and below the text count too', (tester) async {
      final h = await DevelopHarness.pump(tester, size: size);

      Future<void> open() async {
        await tester.tap(find.byTooltip('裁剪'));
        await h.settle();
        await tester.tap(find.text('1:1'));
        await tester.pump();
        expect(h.c.read(cropAspectProvider), const CropAspect(CropRatio.r1x1));
      }

      Future<void> tapBeside(String label, Offset by) async {
        await tester.tapAt(tester.getCenter(find.text(label)) + by);
        await tester.pump();
      }

      await open();
      final high = tester
          .getSize(find.ancestor(of: find.text('自由'), matching: find.byType(SingleChildScrollView)))
          .height;
      await tapBeside('重置', Offset(0, 2 - high / 2));
      expect(h.c.read(cropDraftProvider), CropParams.identity);
      expect(h.c.read(cropAspectProvider), CropAspect.free);
      await tapBeside('取消', Offset(0, high / 2 - 2));
      expect(h.c.read(cropEditModeProvider), isFalse);

      await open();
      final draft = h.c.read(cropDraftProvider);
      await tapBeside('应用', Offset(0, 2 - high / 2));
      expect(h.c.read(cropEditModeProvider), isFalse);
      expect(h.c.read(documentProvider).doc!.geometry.cropParams, draft);
      await h.finish();
    });
  }

  testWidgets('320×568, the three buttons in a row of their own: it is 40 high and reacts to taps everywhere', (tester) async {
    if (!await loadRoboto(tester)) return;
    final h = await DevelopHarness.pump(tester, size: const Size(320, 568), textScale: 1);
    await tester.tap(find.byTooltip('裁剪'));
    await h.settle();
    await tester.tap(find.text('1:1'));
    await tester.pump();
    final reset = tester.getRect(find.text('重置'));
    expect(reset.top, greaterThan(tester.getRect(find.text('1:1')).bottom));
    await tester.tapAt(reset.center - const Offset(0, 18));
    await tester.pump();
    expect(h.c.read(cropAspectProvider), CropAspect.free);
    await tester.tapAt(tester.getCenter(find.text('取消')) + const Offset(0, 18));
    await tester.pump();
    expect(h.c.read(cropEditModeProvider), isFalse);
    await h.finish();
  });
}
