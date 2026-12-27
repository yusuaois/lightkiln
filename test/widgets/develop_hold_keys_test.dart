// Shortcuts that act while held: they let go wherever the key is released, and also when the window
// is switched away or the focus moves to another page. The keys for the next and previous photo go
// on while held.
import 'dart:io';

import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

/// Says that the photo is on screen or still to appear.
class _Viewport extends ViewportRenderNotifier {
  static bool opening = false;

  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  void attachBase() {}

  @override
  void detachBase() {}

  @override
  bool get awaitsBase => opening;
}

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

  testWidgets('key for the next or previous photo held: goes on once the photo has been on screen for a moment, up to the end', (tester) async {
    _Viewport.opening = false;
    final h = await DevelopHarness.pump(tester, viewport: _Viewport.new);
    final more = ['${h.b}.c.jpg', '${h.b}.d.jpg'];
    await tester.runAsync(() async {
      for (final path in more) {
        File(path).writeAsBytesSync([0]);
      }
      await h.c.read(shotsNotifierProvider.notifier).addFiles(more);
    });
    h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.a)!);
    String? shown() => h.c.read(activeShotPathProvider);
    const next = LogicalKeyboardKey.arrowDown, previous = LogicalKeyboardKey.arrowUp;
    Future<void> repeat(LogicalKeyboardKey key, int milliseconds) async {
      for (var t = 0; t < milliseconds; t += 50) {
        expect(await tester.sendKeyRepeatEvent(key), isTrue, reason: 'does not move the focus');
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.sendKeyDownEvent(next);
    expect(shown(), h.b);
    _Viewport.opening = true;
    await repeat(next, 1000);
    expect(shown(), h.b, reason: 'not on screen yet');
    _Viewport.opening = false;
    await repeat(next, 200);
    expect(shown(), h.b, reason: 'only just on screen');
    await repeat(next, 100);
    expect(shown(), more.first);
    await repeat(next, 2000);
    expect(shown(), more.last, reason: 'does not start over');
    await tester.sendKeyUpEvent(next);

    await tester.sendKeyDownEvent(previous);
    await repeat(previous, 2000);
    expect(shown(), h.a);
    await tester.sendKeyUpEvent(previous);
    await tester.sendKeyEvent(previous);
    expect(shown(), more.last, reason: 'a new press starts over');
    await h.settle();
  });
}
