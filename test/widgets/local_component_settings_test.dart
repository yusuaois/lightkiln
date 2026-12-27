// Local adjustments page. The settings of a mask component are shown without clicking its row: those
// of the last brush, which gets the next stroke, otherwise those of the first component. The brush
// shown is the one that gets the stroke, also after deleting a brush and undoing that.
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

const _source = SourceInfo(800, 600);
const _radial = RadialGradientComponent(id: NodeId('c_radial'), center: Vec2(400, 300), rx: 100, ry: 100);
const _range = LuminanceRangeComponent(
  id: NodeId('c_range'),
  op: MaskOp.intersect,
  curve: LumPresetCurve(LumPreset.shadows),
);
const _brush = BrushComponent(id: NodeId('c_brush'));

void main() {
  late ProviderContainer c;

  setUp(() {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    c = ProviderContainer(overrides: [activeSourceInfoProvider.overrideWith((ref) => _source)]);
    c.listen(documentProvider, (_, _) {});
    c.read(activeShotPathProvider.notifier).set('a.jpg');
  });
  tearDown(() => c.dispose());

  /// Opens the page on a photo whose only adjustment has [components], without a selected one.
  Future<void> open(WidgetTester tester, List<MaskComponent> components) async {
    const id = NodeId('l_a');
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _source,
        locals: [
          if (components.isNotEmpty)
            LocalAdjustment(id: id, components: components, effect: ParamsEffect(LocalParamValues(const {}))),
        ],
      ),
    );
    if (components.isNotEmpty) c.read(selectedLocalIdProvider.notifier).set(id);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: Scaffold(body: SizedBox(width: 360, height: 600, child: LocalPanel())),
        ),
      ),
    );
    await tester.pump();
  }

  Finder feather() => find.byWidgetPredicate((w) => w is MiniSlider && w.label == '羽化', skipOffstage: false);
  Finder presets() => find.byType(SegmentedButton<LumPreset>, skipOffstage: false);
  Finder brush() => find.byType(BrushControls, skipOffstage: false);

  testWidgets('a new radial gradient: its feather is there and can be dragged', (tester) async {
    await open(tester, const []);
    await tester.tap(find.text('径向'));
    await tester.pumpAndSettle();
    expect(c.read(selectedComponentIdProvider), isNull);
    RadialGradientComponent radial() =>
        c.read(documentProvider).doc!.locals.single.components.single as RadialGradientComponent;
    final before = radial();
    await tester.ensureVisible(feather());
    await tester.pump();
    final slider = find.descendant(of: feather(), matching: find.byType(Slider));
    await tester.tapAt(tester.getTopLeft(slider) + Offset(40, tester.getSize(slider).height / 2));
    await tester.pumpAndSettle();
    expect(radial().feather, lessThan(before.feather));
  });

  testWidgets('several components: the last brush comes first, then the first component; a click shows another', (tester) async {
    await open(tester, const [_radial, _range]);
    expect(feather(), findsOneWidget);
    expect(presets(), findsNothing);

    await tester.tap(find.text('明亮度范围'));
    await tester.pump();
    expect(presets(), findsOneWidget);

    c.read(selectedComponentIdProvider.notifier).set(null);
    await open(tester, const [_radial, _brush, _range]);
    expect(brush(), findsOneWidget);
    expect(feather(), findsNothing);
  });

  testWidgets('the brush whose settings are shown gets the next stroke', (tester) async {
    var strokes = 0;
    Stroke stroke() => Stroke(
      id: NodeId('s_${strokes++}'),
      radius: 10,
      points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(20, 10)]),
    );
    const id = NodeId('l_a'), first = NodeId('c_first'), last = NodeId('c_last');
    final doc = c.read(documentProvider.notifier);
    List<BrushComponent> brushes() =>
        c.read(documentProvider).doc!.localById(id)!.components.whereType<BrushComponent>().toList();
    // Paints a stroke and returns the brush that got it.
    Future<NodeId> paint() async {
      final before = {for (final b in brushes()) b.id: b.strokes.length};
      LocalAdjustmentActions.reading(c.read).addStroke(id, stroke());
      await tester.pump();
      return brushes().singleWhere((b) => b.strokes.length != (before[b.id] ?? 0)).id;
    }

    Future<void> shownGetsIt(NodeId expected) async {
      expect(tester.widget<BrushControls>(brush()).component.id, expected);
      expect(await paint(), expected);
    }

    await open(tester, [
      BrushComponent(id: first, strokes: [stroke()]),
      _radial,
      BrushComponent(id: last, strokes: [stroke()]),
    ]);
    await shownGetsIt(last);

    c.read(selectedComponentIdProvider.notifier).set(first);
    await tester.pump();
    await shownGetsIt(first);

    // The selected brush is deleted: the last one. That and the stroke undone: the selected one
    // again.
    doc.apply((d) => d.updateLocal(id, (l) => l.removeComponent(first)));
    await tester.pump();
    await shownGetsIt(last);
    doc
      ..undo()
      ..undo();
    await tester.pump();
    await shownGetsIt(first);

    // Without a brush the gradient is shown. A stroke makes a brush, which is shown from then on.
    doc.apply((d) => d.updateLocal(id, (l) => l.removeComponent(first).removeComponent(last)));
    await tester.pump();
    expect(brush(), findsNothing);
    expect(feather(), findsOneWidget);
    await shownGetsIt(await paint());
  });
}
