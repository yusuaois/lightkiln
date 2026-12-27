// Shortcuts that act while held: they let go wherever the key is released, and also when the window
// is switched away or the focus moves to another page.
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  const key = LogicalKeyboardKey.backslash;
  bool original(DevelopHarness h) => h.c.read(compareBypassProvider);

  Future<DevelopHarness> held(WidgetTester tester) async {
    final h = await DevelopHarness.pump(tester);
    await tester.sendKeyDownEvent(key);
    expect(original(h), isTrue, reason: 'shows the original while held');
    return h;
  }

  testWidgets('window switched away while comparing with the original: lets go', (tester) async {
    final h = await held(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(original(h), isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.sendKeyUpEvent(key);
    await h.settle();
  });

  testWidgets('tap on the preview into full screen while comparing with the original, then release: lets go', (tester) async {
    final h = await held(tester);
    await tester.tapAt(h.rect.center);
    await h.settle();
    expect(h.c.read(fullscreenPreviewProvider), isTrue);
    await tester.sendKeyUpEvent(key);
    await h.settle();
    expect(original(h), isFalse);
  });

  testWidgets('entering crop editing while comparing with the original, then release: lets go', (tester) async {
    final h = await held(tester);
    h.c.read(cropEditModeProvider.notifier).set(true);
    await h.settle();
    await tester.sendKeyUpEvent(key);
    expect(original(h), isFalse);
    await h.settle();
  });

  testWidgets('tap into a text field while comparing with the original, then release: lets go', (tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(developToolProvider.notifier).set(DevelopTool.watermark);
    h.c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig(enabled: true, exifMode: ExifMode.custom));
    await h.settle();
    await tester.ensureVisible(find.byType(EditableText));
    await tester.sendKeyDownEvent(key);
    expect(original(h), isTrue);
    await tester.tap(find.byType(EditableText));
    await h.settle();
    await tester.sendKeyUpEvent(key);
    expect(original(h), isFalse);
    await h.settle();
  });

  testWidgets('dialog opened while comparing with the original, then release: lets go', (tester) async {
    final h = await held(tester);
    showDialog<void>(
      context: tester.element(find.byType(Scaffold).first),
      builder: (_) => const AlertDialog(content: Focus(autofocus: true, child: SizedBox(width: 10, height: 10))),
    );
    await h.settle();
    expect(original(h), isFalse);
    await tester.sendKeyUpEvent(key);
    await h.settle();
  });
}
