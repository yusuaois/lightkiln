// Holding Alt: a click in the clone tool takes a sample. The state is right after switching the
// window away and back, with AltGr, and when Alt is pressed while a dialog is open.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/state/providers.dart';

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

  testWidgets('按着 Alt 切走窗口再回来，松开没有收到：点一下是画，不是取样；再按 Alt 照常取样', (tester) async {
    final h = await clone(tester);
    await tester.sendKeyDownEvent(_alt);
    await expectSamples(h, reason: '按着');
    state(h, AppLifecycleState.inactive);
    await tester.pump();
    state(h, AppLifecycleState.resumed);
    await tester.pump();
    await expectPaints(h, reason: '回来之后没有再按');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await expectPaints(h, reason: '按别的键不算');
    // The engine sends the missing release before the next press.
    await tester.sendKeyUpEvent(_alt);
    await tester.sendKeyDownEvent(_alt);
    await expectSamples(h, reason: '又按下了');
    await tester.sendKeyUpEvent(_alt);
    await expectPaints(h, reason: '松开了');
    await h.finish();
  });

  testWidgets('回来时还按着：重复的按下算按着', (tester) async {
    final h = await clone(tester);
    await tester.sendKeyDownEvent(_alt);
    state(h, AppLifecycleState.inactive);
    state(h, AppLifecycleState.resumed);
    await tester.pump();
    await tester.sendKeyRepeatEvent(_alt);
    await expectSamples(h, reason: '重复');
    await tester.sendKeyUpEvent(_alt);
    await h.finish();
  });

  testWidgets('Ctrl + Alt（AltGr）是画；松开 Ctrl 之后是取样', (tester) async {
    final h = await clone(tester);
    await tester.sendKeyDownEvent(_ctrl);
    await tester.sendKeyDownEvent(_alt);
    await expectPaints(h, reason: 'Ctrl + Alt');
    await tester.sendKeyUpEvent(_ctrl);
    await expectSamples(h, reason: '只有 Alt');
    await tester.sendKeyUpEvent(_alt);
    await h.finish();
  });

  testWidgets('对话框开着时按下 Alt，关掉之后是取样', (tester) async {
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
    await expectSamples(h, reason: '还按着');
    await tester.sendKeyUpEvent(_alt);
    await h.finish();
  });
}
