// The switch and the tolerance of the auto mask. With strokes in the brush component they show and
// change that component, and one drag is one history step. Without strokes they belong to the
// brush, and the first stroke writes them to the component; later strokes do not change it. Uses
// the real develop screen.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_section.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

const _a = NodeId('l_a'), _brush = NodeId('c_brush'), _brush2 = NodeId('c_brush2');

Stroke _stroke(String id, double y) =>
    Stroke(id: NodeId(id), points: StrokePoints.fromVecs([Vec2(1000, y), Vec2(3000, y)]), radius: 80, hardness: 0.5);

void main() {
  setUp(() => loadTranslations('zh-CN'));

  Future<DevelopHarness> open(WidgetTester tester, List<BrushComponent> brushes) async {
    final h = await DevelopHarness.pump(tester, size: const Size(1400, 900));
    final local = LocalAdjustment(
      id: _a,
      components: brushes,
      effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
    );
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: [local]));
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    h.c.read(selectedLocalIdProvider.notifier).set(_a);
    await h.settle();
    return h;
  }

  BrushComponent brush(DevelopHarness h, [NodeId id = _brush]) =>
      h.c.read(documentProvider).doc!.localById(_a)!.componentById(id)! as BrushComponent;
  int steps(DevelopHarness h) => h.c.read(documentProvider).history.length;

  final toggle = find.descendant(
    of: find
        .ancestor(of: find.text('自动蒙版', skipOffstage: false), matching: find.byType(Row, skipOffstage: false))
        .first,
    matching: find.byType(Switch, skipOffstage: false),
    skipOffstage: false,
  );
  final tolerance = find.byWidgetPredicate((w) => w is MiniSlider && w.label == '容差', skipOffstage: false);
  bool on(WidgetTester tester) => tester.widget<Switch>(toggle).value;
  double shown(WidgetTester tester) => tester.widget<MiniSlider>(tolerance).value;

  Future<void> tapToggle(DevelopHarness h) async {
    await h.tester.ensureVisible(toggle);
    await h.tester.pump();
    await h.tester.tap(toggle);
    await h.settle();
  }

  /// Drags the tolerance slider. Every step on the way changes the document.
  Future<void> drag(DevelopHarness h, {void Function()? each}) async {
    final slider = find.descendant(
      of: tolerance,
      matching: find.byType(Slider, skipOffstage: false),
      skipOffstage: false,
    );
    await h.tester.ensureVisible(slider);
    await h.tester.pump();
    final g = await h.tester.startGesture(h.tester.getCenter(slider));
    for (var i = 0; i < 5; i++) {
      await g.moveBy(const Offset(12, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
      each?.call();
    }
    await g.up();
    await h.settle();
  }

  Future<void> paint(DevelopHarness h) async {
    final g = await h.tester.startGesture(h.rect.center + const Offset(-40, 0), kind: PointerDeviceKind.mouse);
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(12, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await g.removePointer();
    await h.settle();
  }

  testWidgets('组件里有笔画：开关、「容差」是它的；开、拖、关各是一步历史，撤销后面板跟着回来', (tester) async {
    final h = await open(tester, [
      BrushComponent(id: _brush, strokes: [_stroke('s_1', 1000), _stroke('s_2', 2000)]),
    ]);
    expect(on(tester), isFalse);
    expect(tolerance, findsNothing);
    var n = steps(h);
    await tapToggle(h);
    expect(brush(h).refine, const EdgeRefine());
    expect(brush(h).strokes.length, 2);
    expect(steps(h), ++n);
    expect(on(tester), isTrue);
    expect(shown(tester), 0.15);

    final seen = <double>{};
    await drag(h, each: () => seen.add(brush(h).refine!.tolerance));
    final dragged = brush(h).refine!.tolerance;
    expect(seen.length, greaterThan(2), reason: '拖动中就改组件');
    expect(dragged, greaterThan(0.15));
    expect(shown(tester), dragged);
    expect(h.c.read(brushSettingsProvider).tolerance, dragged, reason: '画笔自己的跟着记');
    expect(steps(h), ++n, reason: '一次拖动一步');

    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(brush(h).refine, const EdgeRefine());
    expect(shown(tester), 0.15);

    await tapToggle(h);
    expect(brush(h).refine, isNull);
    expect(on(tester), isFalse);
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(on(tester), isTrue);
    await h.finish();
  });

  testWidgets('组件里还没有笔画：改的是画笔自己的，文档不变；第一笔写进组件，之后画的不改它', (tester) async {
    final h = await open(tester, const [BrushComponent(id: _brush)]);
    final n = steps(h);
    await tapToggle(h);
    await drag(h);
    final tol = h.c.read(brushSettingsProvider).tolerance;
    expect(tol, greaterThan(0.15));
    expect(shown(tester), tol);
    expect(brush(h).refine, isNull);
    expect(steps(h), n);

    await paint(h);
    expect(brush(h).strokes.length, 1);
    expect(brush(h).refine, EdgeRefine(tolerance: tol));

    h.c.read(brushSettingsProvider.notifier)
      ..setAutoMask(false)
      ..setTolerance(0.5);
    await h.settle();
    expect(on(tester), isTrue, reason: '显示的是组件的');
    await paint(h);
    expect(brush(h).strokes.length, 2);
    expect(brush(h).refine, EdgeRefine(tolerance: tol));
    await h.finish();
  });

  testWidgets('两个画笔组件：显示、改的是选中的那一个', (tester) async {
    final h = await open(tester, [
      BrushComponent(id: _brush, strokes: [_stroke('s_1', 1000)], refine: const EdgeRefine(tolerance: 0.3)),
      BrushComponent(id: _brush2, strokes: [_stroke('s_2', 2000)]),
    ]);
    expect(on(tester), isFalse, reason: '没有选中的：最后一个');
    h.c.read(selectedComponentIdProvider.notifier).set(_brush);
    await h.settle();
    expect(on(tester), isTrue);
    expect(shown(tester), 0.3);
    await tapToggle(h);
    expect(brush(h).refine, isNull);
    await tapToggle(h);
    expect(brush(h).refine, const EdgeRefine(tolerance: 0.3), reason: '再打开时是关掉之前的容差');
    expect(brush(h, _brush2).refine, isNull);
    await h.finish();
  });
}
