// Undo during a stroke (top bar button, other hand) and a change of the overlay during a stroke:
// the stroke ends as usual and is not left hanging.
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/state/providers.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';

const _id = NodeId('l_a'), _comp = NodeId('c_a');

class _Viewport extends FakeViewport {
  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

LocalAdjustment _brushLocal() => LocalAdjustment(
  id: _id,
  components: const [BrushComponent(id: _comp)],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

void main() {
  /// Opens the local brush page with two history steps: a local adjustment with a brush was added,
  /// and with [painted] a stroke was painted in it.
  Future<DevelopHarness> open(WidgetTester tester, {bool painted = false}) async {
    final h = await DevelopHarness.pump(tester, viewport: _Viewport.new);
    final doc = h.c.read(documentProvider.notifier);
    doc.apply((d) => d.copyWith(locals: [_brushLocal()]));
    if (painted) {
      final old = Stroke(
        id: const NodeId('s_old'),
        points: StrokePoints.fromVecs(const [Vec2(100, 100), Vec2(300, 100)]),
        radius: 40,
        hardness: 0.5,
        flow: 1,
      );
      doc.apply(
        (d) => d.updateLocal(_id, (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).copyWith(strokes: [old]))),
      );
    }
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    await h.settle();
    return h;
  }

  List<Stroke> strokes(DevelopHarness h) => [
    for (final l in h.c.read(documentProvider).doc!.locals)
      for (final c in l.components.whereType<BrushComponent>()) ...c.strokes,
  ];

  /// Paints a stroke with the mouse from the center of the picture and runs [midway] in the middle
  /// of it.
  Future<void> paint(DevelopHarness h, Future<void> Function() midway) async {
    final g = await h.tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: h.rect.center);
    await g.down(h.rect.center);
    for (var i = 0; i < 8; i++) {
      if (i == 4) {
        expect(h.c.read(renderSchedulerProvider).interacting, isTrue);
        await midway();
      }
      await g.moveBy(const Offset(12, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await h.tester.pump();
    await g.removePointer();
    await h.tester.pump();
  }

  Future<bool> keys(DevelopHarness h, List<LogicalKeyboardKey> held, LogicalKeyboardKey k) async {
    for (final m in held) {
      await h.tester.sendKeyDownEvent(m);
    }
    final handled = await h.tester.sendKeyDownEvent(k);
    await h.tester.sendKeyUpEvent(k);
    for (final m in held.reversed) {
      await h.tester.sendKeyUpEvent(m);
    }
    await h.tester.pump();
    return handled;
  }

  const ctrl = LogicalKeyboardKey.controlLeft, shift = LogicalKeyboardKey.shiftLeft, z = LogicalKeyboardKey.keyZ;

  testWidgets('撤掉的是选中的那一项：抬起之后这一笔结束，什么都不提交，键有反应', (tester) async {
    final h = await open(tester);
    final vp = FakeViewport.of(h.c);
    late DocumentState undone;
    await paint(h, () async {
      h.c.read(documentProvider.notifier).undo();
      undone = h.c.read(documentProvider);
      // The result of the undo reaches the overlay.
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
    });
    expect(h.c.read(renderSchedulerProvider).interacting, isFalse);
    final live = vp.strokes.single;
    expect(live.cancelled || live.rejected, isTrue, reason: '实时的画面撤掉');
    final s = h.c.read(documentProvider);
    expect(s.doc!.locals, isEmpty);
    expect((s.index, s.history.length), (undone.index, undone.history.length), reason: '没有多一步，还能重做');
    final before = h.zoom;
    expect(await keys(h, const [ctrl], LogicalKeyboardKey.digit1), isTrue);
    await h.settle();
    expect(h.zoom, isNot(before));
    await h.finish();
  });

  testWidgets('撤掉的是同一项里的上一笔：这一笔照常提交', (tester) async {
    final h = await open(tester, painted: true);
    await paint(h, () async {
      h.c.read(documentProvider.notifier).undo();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
    });
    expect(h.c.read(renderSchedulerProvider).interacting, isFalse);
    expect(strokes(h).map((s) => s.id.value), isNot(contains('s_old')));
    expect(strokes(h).single.points.length, 9);
    await h.finish();
  });

  testWidgets('画到一半智能选区开始算、算完：这一笔照常画完', (tester) async {
    final h = await open(tester);
    await paint(h, () async {
      h.c.read(brushSettingsProvider.notifier).setWandBusy(true);
      await tester.pump(const Duration(milliseconds: 16));
      h.c.read(brushSettingsProvider.notifier).setWandBusy(false);
    });
    expect(h.c.read(renderSchedulerProvider).interacting, isFalse);
    expect(strokes(h).single.points.length, 9);
    await h.finish();
  });

  testWidgets('全屏里也能撤销、重做；画到一半同样不做', (tester) async {
    final h = await open(tester, painted: true);
    h.c.read(fullscreenPreviewProvider.notifier).set(true);
    await h.settle();
    expect(await keys(h, const [ctrl], z), isTrue);
    expect(strokes(h), isEmpty);
    expect(await keys(h, const [ctrl, shift], z), isTrue);
    expect(strokes(h), hasLength(1));
    await paint(h, () async {
      final before = h.c.read(documentProvider);
      expect(await keys(h, const [ctrl], z), isTrue);
      expect(h.c.read(documentProvider), same(before));
    });
    expect(strokes(h), hasLength(2));
    expect(await keys(h, const [ctrl], z), isTrue);
    expect(strokes(h), hasLength(1));
    expect(h.c.read(fullscreenPreviewProvider), isTrue);
    await h.finish();
  });

  testWidgets('画到一半按 Ctrl + Z、Ctrl + Shift + Z：算处理了，文档不变', (tester) async {
    final h = await open(tester, painted: true);
    await paint(h, () async {
      final before = h.c.read(documentProvider);
      expect(await keys(h, const [ctrl], z), isTrue);
      expect(h.c.read(documentProvider), same(before));
      expect(await keys(h, const [ctrl, shift], z), isTrue);
      expect(h.c.read(documentProvider), same(before));
    });
    expect(strokes(h), hasLength(2));
    expect(await keys(h, const [ctrl], z), isTrue);
    expect(strokes(h), hasLength(1), reason: '抬起之后照常撤销');
    await h.finish();
  });
}
