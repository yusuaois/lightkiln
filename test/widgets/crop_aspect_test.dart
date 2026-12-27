// Choosing an aspect ratio in the crop changes only the frame and keeps rotation, flips and
// straightening. The frame really has that ratio in the picture.
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  for (final before in const [
    CropParams(orientation: 1, straighten: 3, flipH: true, x: 0.1, width: 0.5),
    CropParams(orientation: 3, flipV: true),
    CropParams(orientation: 2, straighten: -10),
    CropParams.identity,
  ]) {
    testWidgets('rotated ${before.orientation * 90}°, straightened ${before.straighten}°', (tester) async {
      // The same aspect ratio as the image in the harness (8 × 6).
      const source = SourceInfo(800, 600);
      final h = await DevelopHarness.pump(tester, source: source);
      h.c.read(cropDraftProvider.notifier).reset(before);
      h.c.read(cropEditModeProvider.notifier).set(true);
      await h.settle();
      for (final (label, aspect) in const [('1:1', 1.0), ('3:2', 1.5), ('16:9', 16 / 9)]) {
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
        await tester.pump();
        final after = h.c.read(cropDraftProvider);
        expect(
          (after.orientation, after.straighten, after.flipH, after.flipV),
          (before.orientation, before.straighten, before.flipH, before.flipV),
          reason: label,
        );
        expect(after.outAspectFor(800, 600), closeTo(aspect, 0.01), reason: label);
        expect(after.width == 1 || after.height == 1, isTrue, reason: 'the frame is as large as possible');
        expect((after.x + after.width / 2, after.y + after.height / 2), (0.5, 0.5), reason: 'the frame is centered');
      }
      await h.settle();
    });
  }
}
