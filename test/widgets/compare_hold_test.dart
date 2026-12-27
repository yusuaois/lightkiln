// The compare button of the bar above the picture in the horizontal and vertical layouts. A long
// press shows the original, and however it ends, the state from before the press comes back.
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/histogram_panel.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

void main() {
  void both(String name, Future<void> Function(WidgetTester tester, DevelopHarness h) body) {
    for (final (layout, size) in const [('horizontal', Size(1400, 900)), ('vertical', Size(360, 780))]) {
      testWidgets('$layout: $name', (tester) async => body(tester, await DevelopHarness.pump(tester, size: size)));
    }
  }

  CompareViewMode mode(DevelopHarness h) => h.c.read(compareViewModeProvider);

  Future<TestGesture> hold(WidgetTester tester, DevelopHarness h, [IconData icon = Icons.compare]) async {
    final press = await tester.startGesture(tester.getCenter(find.byIcon(icon)));
    await tester.pump(kLongPressTimeout + kPressTimeout);
    expect(mode(h), CompareViewMode.hold, reason: 'shows the original while pressed');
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

  both('released: back to the state before the press', (tester, h) async {
    final press = await hold(tester, h);
    await press.up();
    await h.settle();
    expect(mode(h), CompareViewMode.off);
    await stillWorks(tester, h);
  });

  both('long press and release with the side-by-side comparison open: it stays open', (tester, h) async {
    await tester.tap(find.byIcon(Icons.compare));
    await h.settle();
    final press = await hold(tester, h, Icons.vertical_split);
    await press.up();
    await h.settle();
    expect(mode(h), CompareViewMode.split);
  });

  both('side-by-side comparison: its labels are translated and clear of the histogram', (tester, h) async {
    loadTranslations('zh-CN');
    await tester.tap(find.byIcon(Icons.compare));
    await h.settle();
    final histogram = tester.getRect(find.byType(LiveHistogramPanel));
    for (final label in ['原片', '编辑后']) {
      expect(tester.getRect(find.text(label)).overlaps(histogram), isFalse, reason: label);
    }
  });

  both('gesture canceled by the system: the same', (tester, h) async {
    final press = await hold(tester, h);
    await press.cancel();
    await h.settle();
    expect(mode(h), CompareViewMode.off);
    await stillWorks(tester, h);
  });

  both('entered full screen while pressed, so the button is gone: the same', (tester, h) async {
    final press = await hold(tester, h);
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    expect(find.byIcon(Icons.compare), findsNothing);
    expect(mode(h), CompareViewMode.off, reason: 'full screen shows the edited picture');
    await press.up();
    h.c.read(fullscreenPreviewProvider.notifier).set(false);
    await h.settle();
    await stillWorks(tester, h);
  });

  both('window switched away while pressed: the same', (tester, h) async {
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

  both('button gone without being pressed: an open side-by-side comparison stays', (tester, h) async {
    await tester.tap(find.byIcon(Icons.compare));
    await h.settle();
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    h.c.read(fullscreenPreviewProvider.notifier).set(false);
    await h.settle();
    expect(mode(h), CompareViewMode.split);
  });
}
