// Holding Alt: a click in the clone tool takes a sample. The state is right after switching the
// window away and back, with AltGr, and when Alt is pressed while a dialog is open.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/state/providers.dart';

import '../helpers/develop_harness.dart';

const _alt = LogicalKeyboardKey.altLeft, _ctrl = LogicalKeyboardKey.controlLeft;
const _source = Vec2(1000, 1000);

void main() {
  /// The clone tool with a sample taken.
  Future<DevelopHarness> clone(WidgetTester tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(developToolProvider.notifier).set(DevelopTool.spotRemove);
    h.c.read(retouchToolProvider.notifier).setSource(_source);
    await h.settle();
    return h;
  }

  int strokes(DevelopHarness h) => h.c.read(documentProvider).doc!.retouchStrokes.length;
  Vec2? source(DevelopHarness h) => h.c.read(retouchToolProvider).source;

  Future<void> click(DevelopHarness h) async {
    final g = await h.tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    await h.tester.pump(const Duration(milliseconds: 16));
    await g.up();
    await g.removePointer();
    await h.settle();
  }

  void state(DevelopHarness h, AppLifecycleState s) => h.tester.binding.handleAppLifecycleStateChanged(s);

  Future<void> expectSamples(DevelopHarness h, {required String reason}) async {
    final n = strokes(h);
    h.c.read(retouchToolProvider.notifier).setSource(_source);
    await click(h);
    expect(strokes(h), n, reason: reason);
    expect(source(h)!.x, closeTo(h.source.width / 2, 1), reason: reason);
  }

  Future<void> expectPaints(DevelopHarness h, {required String reason}) async {
    final n = strokes(h);
    h.c.read(retouchToolProvider.notifier).setSource(_source);
    await click(h);
    expect(strokes(h), n + 1, reason: reason);
  }

  testWidgets('switching the window away and back with Alt held, without getting the release: a click paints instead of sampling; pressing Alt again samples as usual', (tester) async {
    final h = await clone(tester);
    await tester.sendKeyDownEvent(_alt);
    await expectSamples(h, reason: 'held');
    state(h, AppLifecycleState.inactive);
    await tester.pump();
    state(h, AppLifecycleState.resumed);
    await tester.pump();
    await expectPaints(h, reason: 'not pressed again after coming back');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await expectPaints(h, reason: 'other keys do not count');
    // The engine sends the missing release before the next press.
    await tester.sendKeyUpEvent(_alt);
    await tester.sendKeyDownEvent(_alt);
    await expectSamples(h, reason: 'pressed again');
    await tester.sendKeyUpEvent(_alt);
    await expectPaints(h, reason: 'released');
    await h.finish();
  });

  testWidgets('still held after coming back: a repeated key down counts as held', (tester) async {
    final h = await clone(tester);
    await tester.sendKeyDownEvent(_alt);
    state(h, AppLifecycleState.inactive);
    state(h, AppLifecycleState.resumed);
    await tester.pump();
    await tester.sendKeyRepeatEvent(_alt);
    await expectSamples(h, reason: 'repeat');
    await tester.sendKeyUpEvent(_alt);
    await h.finish();
  });

  testWidgets('Ctrl + Alt (AltGr) paints; samples after Ctrl is released', (tester) async {
    final h = await clone(tester);
    await tester.sendKeyDownEvent(_ctrl);
    await tester.sendKeyDownEvent(_alt);
    await expectPaints(h, reason: 'Ctrl + Alt');
    await tester.sendKeyUpEvent(_ctrl);
    await expectSamples(h, reason: 'only Alt');
    await tester.sendKeyUpEvent(_alt);
    await h.finish();
  });

  testWidgets('Alt pressed while a dialog is open: samples after it closes', (tester) async {
    final h = await clone(tester);
    final context = tester.element(find.byType(Scaffold).first);
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(content: Focus(autofocus: true, child: SizedBox(width: 10, height: 10))),
    );
    await h.settle();
    await tester.sendKeyDownEvent(_alt);
    Navigator.of(context).pop();
    await h.settle();
    await expectSamples(h, reason: 'still held');
    await tester.sendKeyUpEvent(_alt);
    await h.finish();
  });
}
