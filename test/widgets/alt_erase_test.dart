// Painting with Alt held erases. The stroke keeps its mode from start to end, and the switch in the
// panel does not change. Erasing does nothing when it would create a new item. The cursor shows a
// minus sign.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';

const _alt = LogicalKeyboardKey.altLeft, _ctrl = LogicalKeyboardKey.controlLeft;
const _local = NodeId('l_a'), _snap = NodeId('h_a');

class _Viewport extends FakeViewport {
  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

/// A stroke already in the selected item, since erasing is refused when there is nothing to erase.
final _old = Stroke(
  id: const NodeId('s_old'),
  points: StrokePoints.fromVecs(const [Vec2(100, 100), Vec2(300, 100)]),
  radius: 40,
  hardness: 0.5,
  flow: 1,
);

LocalAdjustment _item({LocalEffect? effect}) => LocalAdjustment(
  id: _local,
  components: [BrushComponent(id: const NodeId('c_a'), strokes: [_old])],
  effect: effect ?? ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

void main() {
  Future<DevelopHarness> open(
    WidgetTester tester,
    DevelopTool tool, {
    List<LocalAdjustment> locals = const [],
    Map<NodeId, Snapshot> snapshots = const {},
    NodeId? selected,
  }) async {
    final h = await DevelopHarness.pump(tester, viewport: _Viewport.new);
    h.c.read(documentProvider.notifier).applyLoaded(
      EditDocument(source: h.source, locals: locals, snapshots: snapshots),
    );
    h.c.read(selectedLocalIdProvider.notifier).set(selected);
    h.c.read(developToolProvider.notifier).set(tool);
    await h.settle();
    return h;
  }

  FakeViewport viewport(DevelopHarness h) => FakeViewport.of(h.c);
  DocumentState doc(DevelopHarness h) => h.c.read(documentProvider);
  /// The painted strokes, without [_old].
  List<StrokeMode> modes(DevelopHarness h, [NodeId id = _local]) => [
    for (final b in doc(h).doc!.localById(id)!.components.whereType<BrushComponent>())
      for (final s in b.strokes)
        if (s.id != _old.id) s.mode,
  ];

  /// Paints a stroke with the mouse. [midway] runs in the middle of it.
  Future<void> paint(DevelopHarness h, {Future<void> Function()? midway}) async {
    final g = await h.tester.startGesture(h.rect.center - const Offset(40, 0), kind: PointerDeviceKind.mouse);
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(12, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
      if (i == 2) await midway?.call();
    }
    await g.up();
    await g.removePointer();
    await h.settle();
  }

  Future<void> down(DevelopHarness h, [LogicalKeyboardKey k = _alt]) async => h.tester.sendKeyDownEvent(k);
  Future<void> up(DevelopHarness h, [LogicalKeyboardKey k = _alt]) async => h.tester.sendKeyUpEvent(k);

  testWidgets('按着 Alt 画的一笔是擦除，涂抹中交出去的每一版也是；松开之后是涂抹，面板的开关没动', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_item()], selected: _local);
    await down(h);
    await paint(h);
    expect(modes(h), [StrokeMode.erase]);
    final live = viewport(h).strokes.single;
    expect(live.updates, isNotEmpty);
    expect(live.updates.map((s) => s.mode).toSet(), {StrokeMode.erase});
    expect(live.committed!.mode, StrokeMode.erase);
    expect(h.c.read(brushSettingsProvider).erase, isFalse);
    await up(h);
    await paint(h);
    expect(modes(h), [StrokeMode.erase, StrokeMode.paint]);
    expect(viewport(h).strokes.last.updates.map((s) => s.mode).toSet(), {StrokeMode.paint});
  });

  testWidgets('画到一半按下、松开 Alt：这一笔不变', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_item()], selected: _local);
    await paint(h, midway: () => down(h));
    await paint(h, midway: () => up(h));
    expect(modes(h), [StrokeMode.paint, StrokeMode.erase]);
    for (final s in viewport(h).strokes) {
      expect(s.updates.map((u) => u.mode).toSet(), {s.committed!.mode});
    }
  });

  testWidgets('面板选着擦除：按不按 Alt 都是擦除；Ctrl + Alt 是普通的一笔', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_item()], selected: _local);
    h.c.read(brushSettingsProvider.notifier).setErase(true);
    await paint(h);
    await down(h);
    await paint(h);
    expect(modes(h), [StrokeMode.erase, StrokeMode.erase]);
    expect(h.c.read(brushSettingsProvider).erase, isTrue);
    h.c.read(brushSettingsProvider.notifier).setErase(false);
    await down(h, _ctrl);
    await paint(h);
    expect(modes(h).last, StrokeMode.paint);
    await up(h);
    await up(h, _ctrl);
  });

  testWidgets('减淡、海绵、恢复历史画面：在选中的项上同样；污点修复按着 Alt 照常画', (tester) async {
    final h = await open(tester, DevelopTool.dodgeBurn);
    for (final tool in [DevelopTool.dodgeBurn, DevelopTool.sponge]) {
      h.c.read(developToolProvider.notifier).set(tool);
      await h.settle();
      await paint(h);
      final id = h.c.read(selectedLocalIdProvider)!;
      await down(h);
      await paint(h);
      await up(h);
      expect(modes(h, id), [StrokeMode.paint, StrokeMode.erase], reason: tool.name);
    }
    h.c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: h.source,
        locals: [_item(effect: const HistoryRestoreEffect(_snap))],
        snapshots: {
          _snap: HistorySnapshot(
            label: 'exposure',
            at: DateTime.utc(2026),
            fromRevision: 1,
            develop: const DevelopParams(exposure: -0.4),
          ),
        },
      ),
    );
    h.c.read(selectedLocalIdProvider.notifier).set(_local);
    h.c.read(developToolProvider.notifier).set(DevelopTool.historyRestore);
    await h.settle();
    await down(h);
    await paint(h);
    expect(modes(h), [StrokeMode.erase]);
    h.c.read(developToolProvider.notifier).set(DevelopTool.spotHeal);
    await h.settle();
    await paint(h);
    expect(doc(h).doc!.retouchStrokes.single.stroke.mode, StrokeMode.paint);
    await up(h);
    await h.finish();
  });

  testWidgets('对话框开着时按下 Alt，关掉之后画：擦除', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_item()], selected: _local);
    final context = tester.element(find.byType(Scaffold).first);
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(content: Focus(autofocus: true, child: SizedBox(width: 10, height: 10))),
    );
    await h.settle();
    await down(h);
    Navigator.of(context).pop();
    await h.settle();
    await paint(h);
    await up(h);
    expect(modes(h), [StrokeMode.erase]);
  });

  group('要新建一项的擦除什么都不做', () {
    /// One stroke with Alt and one with erase chosen in the panel: document, history and selection
    /// are unchanged, and there is no trace. Painting works after Alt is released.
    Future<void> expectNothing(DevelopHarness h, {required int locals}) async {
      final before = doc(h), selected = h.c.read(selectedLocalIdProvider), strokes = viewport(h).strokes.length;
      void same(String why) {
        expect(doc(h).doc, before.doc, reason: why);
        expect((doc(h).history.length, doc(h).index), (before.history.length, before.index), reason: why);
        expect(h.c.read(selectedLocalIdProvider), selected, reason: why);
        expect(viewport(h).strokes.length, strokes, reason: '$why：没有笔迹');
        expect(h.c.read(renderSchedulerProvider).interacting, isFalse);
      }

      await down(h);
      await paint(h);
      await up(h);
      same('Alt');
      h.c.read(brushSettingsProvider.notifier).setErase(true);
      await paint(h);
      h.c.read(brushSettingsProvider.notifier).setErase(false);
      same('面板');
      await paint(h);
      expect(doc(h).doc!.locals, hasLength(locals + 1));
      expect(modes(h, h.c.read(selectedLocalIdProvider)!), [StrokeMode.paint]);
    }

    testWidgets('减淡页没有选中项', (tester) async {
      final h = await open(tester, DevelopTool.dodgeBurn);
      await expectNothing(h, locals: 0);
    });

    testWidgets('减淡页选中的是海绵画的那一项', (tester) async {
      final h = await open(tester, DevelopTool.sponge);
      await paint(h);
      expect(h.c.read(selectedLocalIdProvider), isNotNull);
      h.c.read(developToolProvider.notifier).set(DevelopTool.dodgeBurn);
      await h.settle();
      await expectNothing(h, locals: 1);
    });

    testWidgets('恢复历史画面选中的项快照不能用，有源', (tester) async {
      final h = await open(
        tester,
        DevelopTool.historyRestore,
        locals: [_item(effect: const HistoryRestoreEffect(NodeId('h_missing')))],
        selected: _local,
      );
      h.c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.3)));
      await h.settle();
      h.c.read(historyPanelProvider.notifier).selectBrushSource(0);
      h.c.read(selectedLocalIdProvider.notifier).set(_local);
      await h.settle();
      expect(h.c.read(historyPanelProvider).brushSource, isNotNull);
      await expectNothing(h, locals: 1);
    });
  });

  group('在选中的项上，要落的画笔组件里一笔都没有：擦除什么都不做', () {
    const empty = BrushComponent(id: NodeId('c_a'));
    const gradient = LinearGradientComponent(id: NodeId('c_g'), start: Vec2(100, 100), end: Vec2(900, 100));
    final painted = BrushComponent(id: const NodeId('c_b'), strokes: [_old]);
    for (final (name, components, selected, erases) in [
      ('空的画笔组件', <MaskComponent>[empty], null, false),
      ('一个组件都没有', <MaskComponent>[], null, false),
      ('选中的画笔组件是空的，别的有笔画', <MaskComponent>[empty, painted], 'c_a', false),
      ('选中的是渐变，落到有笔画的画笔组件', <MaskComponent>[painted, gradient], 'c_g', true),
    ]) {
      testWidgets('$name：${erases ? '照常擦除' : '不收'}', (tester) async {
        final h = await open(tester, DevelopTool.local, locals: [_item().copyWith(components: components)], selected: _local);
        h.c.read(selectedComponentIdProvider.notifier).set(selected == null ? null : NodeId(selected));
        await h.settle();
        final before = doc(h), live = viewport(h).strokes.length;
        await down(h);
        await paint(h);
        await up(h);
        if (erases) {
          expect(modes(h), [StrokeMode.erase]);
        } else {
          expect(doc(h).doc, before.doc);
          expect((doc(h).history.length, doc(h).index), (before.history.length, before.index));
          expect(viewport(h).strokes.length, live, reason: '没有笔迹');
        }
        expect(h.c.read(renderSchedulerProvider).interacting, isFalse);
        await paint(h);
        expect(modes(h).last, StrokeMode.paint, reason: '涂抹照常');
        await h.finish();
      });
    }
  });

  testWidgets('光标上的减号：不动鼠标，按下 Alt 就出来，松开就没；这一笔画着时跟着这一笔', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_item()], selected: _local);
    bool minus() => tester
        .widgetList<CustomPaint>(find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)))
        .map((p) => p.painter)
        .whereType<LocalMaskOverlayPainter>()
        .single
        .erases;
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: h.rect.center);
    await mouse.moveTo(h.rect.center + const Offset(5, 5));
    await tester.pump();
    expect(minus(), isFalse);
    await down(h);
    await tester.pump();
    expect(minus(), isTrue);
    await mouse.down(h.rect.center);
    await tester.pump();
    await up(h);
    await mouse.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(minus(), isTrue, reason: '这一笔还是擦除');
    await mouse.up();
    await tester.pump();
    expect(minus(), isFalse);
    h.c.read(brushSettingsProvider.notifier).setErase(true);
    await tester.pump();
    expect(minus(), isTrue, reason: '面板上选了擦除');
    await mouse.removePointer();
    await h.settle();
  });
}
