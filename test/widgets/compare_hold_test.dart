// The compare button of the bar above the picture in the horizontal and vertical layouts. A long
// press shows the original, and however it ends, the state from before the press comes back.
import 'package:e4pix/state/providers.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  void both(String name, Future<void> Function(WidgetTester tester, DevelopHarness h) body) {
    for (final (layout, size) in const [('横的', Size(1400, 900)), ('竖的', Size(360, 780))]) {
      testWidgets('$layout：$name', (tester) async => body(tester, await DevelopHarness.pump(tester, size: size)));
    }
  }

  CompareViewMode mode(DevelopHarness h) => h.c.read(compareViewModeProvider);

  Future<TestGesture> hold(WidgetTester tester, DevelopHarness h, [IconData icon = Icons.compare]) async {
    final press = await tester.startGesture(tester.getCenter(find.byIcon(icon)));
    await tester.pump(kLongPressTimeout + kPressTimeout);
    expect(mode(h), CompareViewMode.hold, reason: '按着看原图');
    return press;
  }

  /// The button still works afterwards: a tap opens the side-by-side comparison, and another closes
  /// it.
  Future<void> stillWorks(WidgetTester tester, DevelopHarness h) async {
    await tester.tap(find.byIcon(Icons.compare));
    await h.settle();
    expect(mode(h), CompareViewMode.split);
    await tester.tap(find.byIcon(Icons.vertical_split));
    await h.settle();
    expect(mode(h), CompareViewMode.off);
  }

  both('松手：回到按之前', (tester, h) async {
    final press = await hold(tester, h);
    await press.up();
    await h.settle();
    expect(mode(h), CompareViewMode.off);
    await stillWorks(tester, h);
  });

  both('左右对比开着时长按再松手：还是左右对比', (tester, h) async {
    await tester.tap(find.byIcon(Icons.compare));
    await h.settle();
    final press = await hold(tester, h, Icons.vertical_split);
    await press.up();
    await h.settle();
    expect(mode(h), CompareViewMode.split);
  });

  both('手势被系统取消：同样', (tester, h) async {
    final press = await hold(tester, h);
    await press.cancel();
    await h.settle();
    expect(mode(h), CompareViewMode.off);
    await stillWorks(tester, h);
  });

  both('按着时进了全屏，按钮没有了：同样', (tester, h) async {
    final press = await hold(tester, h);
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    expect(find.byIcon(Icons.compare), findsNothing);
    expect(mode(h), CompareViewMode.off, reason: '全屏里看到的是调过的画面');
    await press.up();
    h.c.read(fullscreenPreviewProvider.notifier).set(false);
    await h.settle();
    await stillWorks(tester, h);
  });

  both('按着时切走窗口：同样', (tester, h) async {
    final press = await hold(tester, h);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(mode(h), CompareViewMode.off);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await press.up();
    await h.settle();
    expect(mode(h), CompareViewMode.off);
    await stillWorks(tester, h);
  });

  both('没有按着时按钮没有了：开着的左右对比留着', (tester, h) async {
    await tester.tap(find.byIcon(Icons.compare));
    await h.settle();
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    h.c.read(fullscreenPreviewProvider.notifier).set(false);
    await h.settle();
    expect(mode(h), CompareViewMode.split);
  });
}
