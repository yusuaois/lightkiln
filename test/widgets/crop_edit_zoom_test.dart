// While the crop is edited, the picture stays at fit: neither the crop frame nor the photo can be
// zoomed.
import 'dart:math' as math;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/crop_overlay.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  testWidgets('裁剪编辑：在照片外面的黑边上滚滚轮、双指捏合，还是适应窗口', (tester) async {
    // A portrait photo has black bars on the left and right.
    final h = await DevelopHarness.pump(tester, source: const SourceInfo(3000, 4500));
    h.c.read(cropEditModeProvider.notifier).set(true);
    await h.settle();
    final crop = tester.getRect(find.byType(CropOverlay));
    final at = Offset(crop.left - 40, crop.center.dy);
    expect(h.rect.contains(at), isTrue, reason: '照片左边有黑边');

    final mouse = TestPointer(7, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.hover(at));
    await tester.sendEventToBinding(mouse.scroll(Offset(0, -200 * math.log(3))));
    await tester.pump();
    expect(h.transform, Matrix4.identity(), reason: '滚轮');

    final f1 = await tester.startGesture(at, pointer: 11);
    final f2 = await tester.startGesture(at + const Offset(0, 60), pointer: 12);
    for (var i = 0; i < 6; i++) {
      await f1.moveBy(const Offset(0, -15));
      await f2.moveBy(const Offset(0, 15));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await f1.up();
    await f2.up();
    await h.settle();
    expect(h.transform, Matrix4.identity(), reason: '双指');
    expect(h.c.read(zoomScaleProvider), 1.0);
  });
}
