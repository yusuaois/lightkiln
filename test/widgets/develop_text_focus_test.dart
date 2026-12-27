// The text field of the watermark page and the shortcuts of the develop screen. While typing in the
// field, the develop screen takes no keys. After leaving it, the shortcuts work as before.
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';

void main() {
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  /// The develop screen with the custom text field of the watermark page shown and focused.
  Future<DevelopHarness> start(WidgetTester tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(developToolProvider.notifier).set(DevelopTool.watermark);
    h.c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig(enabled: true, exifMode: ExifMode.custom));
    await h.settle();
    await tester.ensureVisible(find.byType(EditableText));
    await tester.tap(find.byType(EditableText));
    await h.settle();
    expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue);
    return h;
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey k) async {
    await tester.sendKeyDownEvent(k);
    await tester.sendKeyUpEvent(k);
    await tester.pump();
  }

  ShotFlag? flag(DevelopHarness h) => h.c.read(activeShotProvider)?.flag;

  testWidgets('text field focused: the develop screen reacts to none of its keys', (tester) async {
    final h = await start(tester);
    // An edit that can be undone.
    h.c.read(documentProvider.notifier).edit((d) => d.copyWith(develop: d.develop.copyWith(exposure: 1)));
    await h.settle();
    final edited = h.c.read(documentProvider);

    await key(tester, LogicalKeyboardKey.keyP);
    expect(flag(h), ShotFlag.none, reason: 'P');
    await key(tester, LogicalKeyboardKey.keyX);
    expect(flag(h), ShotFlag.none, reason: 'X');
    await key(tester, LogicalKeyboardKey.keyR);
    expect(h.c.read(cropEditModeProvider), isFalse, reason: 'R');
    await key(tester, LogicalKeyboardKey.digit3);
    expect(h.c.read(activeShotProvider)?.rating, 0, reason: '3');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.backslash);
    expect(h.c.read(compareBypassProvider), isFalse, reason: r'\');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.backslash);
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(h.c.read(activeShotPathProvider), h.a, reason: '↓');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await key(tester, LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(h.c.read(documentProvider), edited, reason: 'Ctrl + Z');
    await h.settle();
  }, variant: windows);

  testWidgets('tap elsewhere: the focus returns to the develop screen and the shortcuts work', (tester) async {
    final h = await start(tester);
    await tester.tapAt(tester.getCenter(find.byType(Scaffold).first), kind: PointerDeviceKind.mouse);
    await h.settle();
    if (h.c.read(fullscreenPreviewProvider)) {
      h.c.read(fullscreenPreviewProvider.notifier).set(false);
      await h.settle();
    }
    await key(tester, LogicalKeyboardKey.keyP);
    expect(flag(h), ShotFlag.pick);
  }, variant: windows);

  testWidgets('Enter: the focus returns to the develop screen and the shortcuts work', (tester) async {
    final h = await start(tester);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await h.settle();
    await key(tester, LogicalKeyboardKey.keyP);
    expect(flag(h), ShotFlag.pick);
  }, variant: windows);

  testWidgets('tap elsewhere, then enter and leave full screen: Esc leaves full screen and the shortcuts work', (tester) async {
    final h = await start(tester);
    await tester.tapAt(h.rect.bottomRight - const Offset(4, 4), kind: PointerDeviceKind.mouse);
    await h.settle();
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    await key(tester, LogicalKeyboardKey.escape);
    await h.settle();
    expect(h.c.read(fullscreenPreviewProvider), isFalse, reason: 'Esc leaves full screen');
    await key(tester, LogicalKeyboardKey.keyP);
    expect(flag(h), ShotFlag.pick);
    await h.settle();
  }, variant: windows);

  testWidgets('window switched away and back while typing: the focus is still in the text field', (tester) async {
    final h = await start(tester);
    final field = tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await h.settle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await h.settle();
    expect(FocusManager.instance.primaryFocus, field);
  }, variant: windows);
}
