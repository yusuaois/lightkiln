// The crop frame can be grabbed from both sides of its lines, also where they lie on the edge of
// the photo, and a small frame can still be moved.
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  testWidgets('the sides of the photo stay clear of the back gesture of the system', (tester) async {
    const width = 412.0, back = 40.0;
    tester.view.systemGestureInsets = FakeViewPadding(
      left: back * tester.view.devicePixelRatio,
      right: back * tester.view.devicePixelRatio,
    );
    addTearDown(tester.view.resetSystemGestureInsets);
    final h = await DevelopHarness.pump(tester, source: const SourceInfo(6000, 4000), size: const Size(width, 915));
    await tester.tap(find.byTooltip('裁剪'));
    await h.settle();
    final photo = tester.getRect(cropPhoto);
    expect(photo.left, greaterThan(back + 8));
    expect(photo.right, lessThan(width - back - 8));
    await h.finish();
  });

  for (final size in const [Size(1400, 900), Size(412, 915), Size(915, 412)]) {
    testWidgets('${size.width.round()}×${size.height.round()}: every side and corner reacts inside and outside the photo', (tester) async {
      final h = await DevelopHarness.pump(tester, source: const SourceInfo(6000, 4000), size: size);
      await tester.tap(find.byTooltip('裁剪'));
      await h.settle();
      final photo = tester.getRect(cropPhoto);
      final draft = h.c.read(cropDraftProvider.notifier);
      Future<CropParams> drag(Offset from, Offset by) async {
        final g = await tester.startGesture(from);
        await g.moveBy(by);
        await g.up();
        await h.settle();
        return h.c.read(cropDraftProvider);
      }

      for (final (sx, sy) in const [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]) {
        for (final outside in const [-10.0, 0.0, 10.0]) {
          draft.reset(CropParams.identity);
          await tester.pump();
          // Away from the middle of the side, where the rotation knob may be.
          double at(int side, double from, double length) =>
              side == 0 ? from + length / 4 : from + length * (side + 1) / 2 + side * outside;
          final now = await drag(
            Offset(at(sx, photo.left, photo.width), at(sy, photo.top, photo.height)),
            Offset(-40.0 * sx, -40.0 * sy),
          );
          final why = '($sx, $sy) $outside';
          expect(now.width, closeTo(1 - 40 * sx.abs() / photo.width, 1e-9), reason: why);
          expect(now.height, closeTo(1 - 40 * sy.abs() / photo.height, 1e-9), reason: why);
        }
      }

      const small = CropParams(x: 0.4, y: 0.4, width: 0.1, height: 0.1);
      draft.reset(small);
      await tester.pump();
      final moved = await drag(
        photo.topLeft + Offset(photo.width * 0.45, photo.height * 0.45),
        Offset(photo.width * 0.2, photo.height * 0.1),
      );
      expect(moved.x, closeTo(0.6, 1e-9));
      expect(moved.y, closeTo(0.5, 1e-9));
      expect((moved.width, moved.height), (small.width, small.height));
      await h.finish();
    });
  }
}
