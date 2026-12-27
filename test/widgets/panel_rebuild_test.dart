// After a stroke is committed, the panels of the develop screen rebuild only what changes (the
// stroke count and the clear button) and none of the sliders. They still follow changes of
// parameters, names, components, the selection and the photo, and never overwrite strokes.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/retouch/retouch_section.dart';
import 'package:lightkiln/screens/develop_screen.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/horizontal_adjustment_panel.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/tracked_slider.dart';
import 'package:lightkiln/widgets/develop/vertical_adjustment_panel.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

const _layouts = {'portrait': Size(420, 900), 'landscape': Size(1400, 900)};
const _a = NodeId('l_a'), _b = NodeId('l_b'), _snap = NodeId('h_a');

LocalAdjustment _local(NodeId id, {String name = '', String? preset, double exposure = 1, List<MaskComponent>? components}) =>
    LocalAdjustment(
      id: id,
      name: name,
      presetId: preset,
      components: components ?? [BrushComponent(id: NodeId('c_${id.value}'))],
      effect: ParamsEffect(LocalParamValues({'exposure': exposure})),
    );

void main() {
  setUp(() => loadTranslations('zh-CN'));
  tearDown(() => debugOnRebuildDirtyWidget = null);

  Future<DevelopHarness> open(
    WidgetTester tester,
    Size size,
    DevelopTool tool, {
    List<LocalAdjustment> locals = const [],
    Map<NodeId, Snapshot> snapshots = const {},
    NodeId? selected,
  }) async {
    final h = await DevelopHarness.pump(tester, size: size);
    h.c.read(documentProvider.notifier).applyLoaded(
      EditDocument(source: h.source, locals: locals, snapshots: snapshots),
    );
    h.c.read(developToolProvider.notifier).set(tool);
    h.c.read(selectedLocalIdProvider.notifier).set(selected);
    await h.settle();
    return h;
  }

  EditDocument doc(DevelopHarness h) => h.c.read(documentProvider).doc!;
  List<Stroke> strokes(DevelopHarness h, NodeId id) =>
      [for (final c in doc(h).localById(id)!.components.whereType<BrushComponent>()) ...c.strokes];

  /// Paints a stroke on the picture with the mouse.
  Future<void> paint(DevelopHarness h, {double dy = 0}) async {
    final g = await h.tester.startGesture(h.rect.center + Offset(-40, dy), kind: PointerDeviceKind.mouse);
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(12, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await g.removePointer();
    await h.settle();
  }

  /// The widgets rebuilt during [body], with the count for each type.
  Future<Map<Type, int>> rebuilt(Future<void> Function() body) async {
    final counts = <Type, int>{};
    debugOnRebuildDirtyWidget = (e, _) => counts.update(e.widget.runtimeType, (n) => n + 1, ifAbsent: () => 1);
    await body();
    debugOnRebuildDirtyWidget = null;
    return counts;
  }

  /// The sliders in the panel and the frame of the panel and the page were not rebuilt.
  void expectQuiet(Map<Type, int> counts, {Iterable<Type> also = const []}) {
    for (final t in [TrackedSlider, DevelopScreen, VerticalAdjustmentPanel, HorizontalAdjustmentPanel, ...also]) {
      expect(counts[t] ?? 0, 0, reason: '$t');
    }
  }

  Finder text(String s) => find.text(s, skipOffstage: false);
  double slider(WidgetTester tester, String label) => tester
      .widget<MiniSlider>(find.byWidgetPredicate((w) => w is MiniSlider && w.label == label, skipOffstage: false))
      .value;

  for (final MapEntry(key: layout, value: size) in _layouts.entries) {
    group(layout, () {
      testWidgets('local adjustments page: painting on the selected item changes only the stroke count and the clear button', (tester) async {
        final h = await open(tester, size, DevelopTool.local, locals: [_local(_a), _local(_b)], selected: _a);
        expect(find.byType(TrackedSlider, skipOffstage: false).evaluate().length, greaterThan(8));
        expect(text('笔画：0'), findsOneWidget);
        expect(text('清除笔画'), findsNothing);
        for (var n = 1; n <= 3; n++) {
          final counts = await rebuilt(() => paint(h, dy: n * 10));
          expect(strokes(h, _a), hasLength(n));
          expect(text('笔画：$n'), findsOneWidget);
          expect(text('清除笔画'), findsOneWidget);
          expectQuiet(counts, also: [LocalPanel, LocalRow, LocalMaskControls, LocalParamsControls, BrushControls]);
        }
        h.c.read(documentProvider.notifier).undo();
        await h.settle();
        expect(text('笔画：2'), findsOneWidget);
        await tester.ensureVisible(text('清除笔画'));
        await tester.tap(text('清除笔画'));
        await h.settle();
        expect(strokes(h, _a), isEmpty);
        expect(text('笔画：0'), findsOneWidget);
        expect(text('清除笔画'), findsNothing);
        await h.finish();
      });

      testWidgets('dodge page: painting on the selected item rebuilds no slider; the stroke that creates an item adds a row', (tester) async {
        final h = await open(
          tester,
          size,
          DevelopTool.dodgeBurn,
          locals: [_local(_a, preset: BrushToolPreset.dodgeId)],
          selected: _a,
        );
        expect(find.byType(LocalRow, skipOffstage: false), findsOneWidget);
        final counts = await rebuilt(() => paint(h));
        expect(strokes(h, _a), hasLength(1));
        expectQuiet(counts, also: [LocalRow]);
        h.c.read(selectedLocalIdProvider.notifier).set(null);
        await h.settle();
        await paint(h, dy: 20);
        expect(doc(h).locals, hasLength(2));
        expect(find.byType(LocalRow, skipOffstage: false), findsNWidgets(2));
        expect(text('减淡 2'), findsOneWidget);
        await h.finish();
      });

      testWidgets('history restore page: painting on the selected item rebuilds no slider', (tester) async {
        final h = await open(
          tester,
          size,
          DevelopTool.historyRestore,
          locals: [
            const LocalAdjustment(
              id: _a,
              presetId: BrushToolPreset.historyRestoreId,
              components: [BrushComponent(id: NodeId('c_a'))],
              effect: HistoryRestoreEffect(_snap),
            ),
          ],
          snapshots: {
            _snap: HistorySnapshot(
              label: 'exposure',
              at: DateTime.utc(2026),
              fromRevision: 1,
              develop: const DevelopParams(exposure: -0.4),
            ),
          },
          selected: _a,
        );
        expect(find.byType(TrackedSlider, skipOffstage: false), findsWidgets);
        final counts = await rebuilt(() => paint(h));
        expect(strokes(h, _a), hasLength(1));
        expectQuiet(counts, also: [LocalRow]);
        await h.finish();
      });

      testWidgets('clone page: the panel is not rebuilt while painting; the button that clears everything appears after a stroke', (tester) async {
        final h = await open(tester, size, DevelopTool.spotRemove);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.tapAt(h.rect.center - const Offset(60, 40), kind: PointerDeviceKind.mouse);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await h.settle();
        expect(text('清除全部'), findsNothing);
        for (var n = 1; n <= 2; n++) {
          final counts = await rebuilt(() => paint(h, dy: n * 10));
          expect(doc(h).retouchStrokes, hasLength(n));
          expectQuiet(counts, also: [RetouchSection]);
          expect(text('清除全部'), findsOneWidget);
        }
        await h.finish();
      });

      testWidgets('three strokes painted with the panel untouched, then the exposure dragged: all three are there and the value is right', (tester) async {
        final h = await open(tester, size, DevelopTool.local, locals: [_local(_a)], selected: _a);
        for (var n = 0; n < 3; n++) {
          await paint(h, dy: n * 10);
        }
        final s = find.descendant(
          of: find.byWidgetPredicate((w) => w is MiniSlider && w.label == '曝光', skipOffstage: false),
          matching: find.byType(Slider, skipOffstage: false),
        );
        await tester.ensureVisible(s);
        await h.settle();
        await tester.drag(s, const Offset(-60, 0));
        await h.settle();
        final now = doc(h).localById(_a)!.paramValues!.valueOf('exposure');
        expect(now, lessThan(1));
        expect(slider(tester, '曝光'), now);
        expect(strokes(h, _a), hasLength(3));
        h.c.read(documentProvider.notifier).undo();
        await h.settle();
        expect(slider(tester, '曝光'), 1, reason: 'undo of one parameter change');
        expect(strokes(h, _a), hasLength(3));
        await h.finish();
      });

      testWidgets('selecting another item, renaming, switching off and changing the photo: the whole page is right', (tester) async {
        final h = await open(
          tester,
          size,
          DevelopTool.local,
          locals: [
            _local(_a),
            _local(
              _b,
              name: '天空',
              exposure: -2,
              components: const [LuminanceRangeComponent(id: NodeId('c_b'), curve: LumPresetCurve(LumPreset.shadows))],
            ),
          ],
          selected: _a,
        );
        final edit = h.c.read(documentProvider.notifier);
        await paint(h);
        expect(slider(tester, '曝光'), 1);
        h.c.read(selectedLocalIdProvider.notifier).set(_b);
        await h.settle();
        expect(slider(tester, '曝光'), -2);
        expect(find.byType(BrushControls, skipOffstage: false), findsNothing);
        edit.apply((d) => d.updateLocal(_a, (l) => l.copyWith(name: 'face')), labelKeys: const ['rename']);
        await h.settle();
        expect(text('face'), findsOneWidget);
        expect(text('天空'), findsOneWidget);
        expect(find.byIcon(Icons.visibility_off_outlined, skipOffstage: false), findsNothing);
        edit.apply((d) => d.updateLocal(_a, (l) => l.copyWith(enabled: false)), labelKeys: const ['local']);
        await h.settle();
        expect(find.byIcon(Icons.visibility_off_outlined, skipOffstage: false), findsOneWidget);
        h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
        edit.applyLoaded(EditDocument(source: h.source, locals: [_local(_b, exposure: 0.5)]));
        await h.settle();
        expect(find.byType(LocalRow, skipOffstage: false), findsOneWidget);
        expect(text('face'), findsNothing);
        expect(find.byType(LocalMaskControls, skipOffstage: false), findsNothing);
        h.c.read(selectedLocalIdProvider.notifier).set(_b);
        await h.settle();
        expect(slider(tester, '曝光'), 0.5);
        expect(text('笔画：0'), findsOneWidget);
        await h.finish();
      });

      testWidgets('painting after all components were deleted: one more row in the component list; a component added later intersects with it', (tester) async {
        final h = await open(tester, size, DevelopTool.local, locals: [_local(_a, components: const [])], selected: _a);
        expect(find.byType(DropdownButton<MaskOp>, skipOffstage: false), findsNothing);
        await paint(h);
        expect(find.byType(DropdownButton<MaskOp>, skipOffstage: false), findsOneWidget);
        expect(text('笔画：1'), findsOneWidget);
        await tester.ensureVisible(find.byTooltip('添加组件', skipOffstage: false));
        await tester.tap(find.byTooltip('添加组件'));
        await h.settle();
        await tester.tap(find.text('径向').last);
        await h.settle();
        expect(find.byType(DropdownButton<MaskOp>, skipOffstage: false), findsNWidgets(2));
        expect(doc(h).localById(_a)!.components.map((c) => c.op), [MaskOp.add, MaskOp.intersect]);
        await h.finish();
      });
    });
  }
}
