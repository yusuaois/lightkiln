// Changing a painted stroke: which stroke is selected, whether stroke picking is on (and when
// either ends by itself), and the two buttons and three sliders in the panel. Uses the real develop
// screen. Picking on the photo has its own test.
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/preset_brush_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/stroke_edit_controls.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

const _a = NodeId('l_a'), _b = NodeId('l_b');
const _brush = NodeId('c_brush'), _brush2 = NodeId('c_brush2'), _lum = NodeId('c_lum');
const _s1 = NodeId('s_1'), _s2 = NodeId('s_2'), _s3 = NodeId('s_3');
const _snap = NodeId('h_a');

Stroke _stroke(NodeId id, {double y = 1000, double radius = 80, StrokeMode mode = StrokeMode.paint}) => Stroke(
  id: id,
  mode: mode,
  points: StrokePoints.fromVecs([Vec2(1000, y), Vec2(3000, y)]),
  radius: radius,
  hardness: 0.5,
  opacity: 0.8,
);

/// A brush component with two strokes and a luminance range.
LocalAdjustment _local([NodeId id = _a, List<MaskComponent>? components]) => LocalAdjustment(
  id: id,
  components:
      components ??
      [
        BrushComponent(id: _brush, strokes: [_stroke(_s1), _stroke(_s2, y: 2000)]),
        const LuminanceRangeComponent(id: _lum, op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
      ],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

/// Two brush components: the first with two strokes, the second with one.
LocalAdjustment _twoBrushes() => _local(_a, [
  BrushComponent(id: _brush, strokes: [_stroke(_s1), _stroke(_s2, y: 2000)]),
  BrushComponent(id: _brush2, strokes: [_stroke(_s3, y: 3000)]),
]);

void main() {
  setUp(() => loadTranslations('zh-CN'));

  Future<DevelopHarness> open(
    WidgetTester tester, {
    List<LocalAdjustment>? locals,
    DevelopTool tool = DevelopTool.local,
    NodeId? selected = _a,
    Size size = const Size(1400, 900),
    Map<NodeId, Snapshot> snapshots = const {},
  }) async {
    final h = await DevelopHarness.pump(tester, size: size);
    h.c
        .read(documentProvider.notifier)
        .applyLoaded(EditDocument(source: h.source, locals: locals ?? [_local(), _local(_b)], snapshots: snapshots));
    h.c.read(developToolProvider.notifier).set(tool);
    h.c.read(selectedLocalIdProvider.notifier).set(selected);
    await h.settle();
    return h;
  }

  DocumentState st(DevelopHarness h) => h.c.read(documentProvider);
  StrokeSelection sel(DevelopHarness h) => h.c.read(strokeSelectionProvider);
  StrokeSelectionNotifier n(DevelopHarness h) => h.c.read(strokeSelectionProvider.notifier);
  BrushComponent brush(DevelopHarness h, [NodeId local = _a, NodeId component = _brush]) =>
      st(h).doc!.localById(local)!.componentById(component)! as BrushComponent;
  Stroke stroke(DevelopHarness h, NodeId id, [NodeId component = _brush]) => brush(h, _a, component).strokeById(id)!;

  Finder chip(String label) => find.widgetWithText(PillChip, label, skipOffstage: false);
  bool usable(WidgetTester tester, String label) => tester.widget<PillChip>(chip(label)).onTap != null;
  bool lit(WidgetTester tester, String label) => tester.widget<PillChip>(chip(label)).isActive;
  Finder said(String s) => find.text(s, skipOffstage: false);
  Finder row(String label) =>
      find.byWidgetPredicate((w) => w is MiniSlider && w.label == label, skipOffstage: false);
  Finder sliderOf(String label) =>
      find.descendant(of: row(label), matching: find.byType(Slider, skipOffstage: false), skipOffstage: false);
  String shown(WidgetTester tester, String label) {
    final r = tester.widget<MiniSlider>(row(label));
    return r.formatter!(r.value);
  }

  Future<void> tap(DevelopHarness h, Finder f) async {
    await h.tester.ensureVisible(f);
    await h.tester.pump();
    await h.tester.tap(f);
    await h.settle();
  }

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

  /// Stroke picking is on, and the second stroke is selected.
  Future<DevelopHarness> picked(WidgetTester tester, {List<LocalAdjustment>? locals}) async {
    final h = await open(tester, locals: locals);
    await tap(h, chip('选择笔画'));
    n(h).select(_brush, _s2);
    await h.settle();
    expect(sel(h), const StrokeSelection(
      stroke: (local: _a, component: _brush, id: _s2, radius: 80),
      picking: _a,
    ));
    expect(h.c.read(selectedComponentIdProvider), _brush, reason: 'the selected component becomes the one with the stroke');
    return h;
  }

  void expectClosed(DevelopHarness h) => expect(sel(h), const StrokeSelection());

  group('scale of the size slider', () {
    test('the ends are 25 and 400, the middle is 100, and three quarters is 200; values outside are clamped to the ends', () {
      expect(strokeSizeFromSlider(0), 25);
      expect(strokeSizeFromSlider(0.25), 50);
      expect(strokeSizeFromSlider(0.5), 100);
      expect(strokeSizeFromSlider(0.75), 200);
      expect(strokeSizeFromSlider(1), 400);
      expect(strokeSizeFromSlider(-1), 25);
      expect(strokeSizeFromSlider(2), 400);
      expect(strokeSizeToSlider(100), 0.5);
      expect(strokeSizeToSlider(10), 0);
      expect(strokeSizeToSlider(1000), 1);
    });

    test('every whole percentage converted to a position and back is itself', () {
      for (var p = kStrokeSizeMin; p <= kStrokeSizeMax; p++) {
        expect(strokeSizeFromSlider(strokeSizeToSlider(p)), p);
      }
    });
  });

  group('only deselects', () {
    testWidgets('stroke deleted or cleared: stroke picking stays on while there are other strokes', (tester) async {
      final h = await picked(tester);
      LocalAdjustmentActions.reading(h.c.read).deleteStroke(_a, _brush, _s2);
      await h.settle();
      expect(sel(h), const StrokeSelection(picking: _a));
      expect(lit(tester, '选择笔画'), isTrue);
      expect(said('点击照片中的笔画以选中，再次点击切换到下层笔画'), findsOneWidget);
    });

    testWidgets('undo of the step that painted it: deselects; a redo does not select it again', (tester) async {
      final h = await open(tester);
      await paint(h);
      final added = brush(h).strokes.last.id;
      await tap(h, chip('上一笔'));
      expect(sel(h).stroke?.id, added);
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expectClosed(h);
      h.c.read(documentProvider.notifier).redo();
      await h.settle();
      expectClosed(h);
      await h.finish();
    });

    testWidgets('changed and then undone: the stroke is still there and still selected', (tester) async {
      final h = await picked(tester);
      final actions = LocalAdjustmentActions.reading(h.c.read);
      actions.editStroke(_a, _brush, _s2, (s) => s.copyWith(radius: 160));
      await h.settle();
      expect(stroke(h, _s2).radius, 160);
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(stroke(h, _s2).radius, 80);
      expect(sel(h).stroke?.id, _s2);
      expect(sel(h).picking, _a);
    });

    testWidgets('another brush component selected', (tester) async {
      final h = await picked(tester, locals: [_twoBrushes()]);
      h.c.read(selectedComponentIdProvider.notifier).set(_brush2);
      await h.settle();
      expect(sel(h), const StrokeSelection(picking: _a));
    });

    testWidgets('its component is switched off: stroke picking stays on while another component has strokes to pick', (tester) async {
      final h = await picked(tester, locals: [_twoBrushes()]);
      h.c
          .read(documentProvider.notifier)
          .apply((d) => d.updateLocal(_a, (l) => l.updateComponent(_brush, (c) => c.withHeader(enabled: false))));
      await h.settle();
      expect(sel(h), const StrokeSelection(picking: _a));
    });

    testWidgets('picking a stroke from another component: the selected component follows, and the new stroke stays selected', (tester) async {
      final h = await picked(tester, locals: [_twoBrushes()]);
      n(h).select(_brush2, _s3);
      await h.settle();
      expect(h.c.read(selectedComponentIdProvider), _brush2);
      expect(sel(h).stroke, (local: _a, component: _brush2, id: _s3, radius: 80));
      expect(sel(h).picking, _a);
    });
  });

  group('both end', () {
    testWidgets('done button: the settings of the brush come back', (tester) async {
      final h = await picked(tester);
      expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsNothing);
      await tap(h, chip('完成'));
      expectClosed(h);
      expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsOneWidget);
      expect(lit(tester, '选择笔画'), isFalse);
    });

    testWidgets('photo changed: a local adjustment and stroke with the same ids in the new photo are not selected', (tester) async {
      final h = await picked(tester);
      h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
      h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: [_local()]));
      h.c.read(selectedLocalIdProvider.notifier).set(_a);
      await h.settle();
      expect(brush(h).strokeById(_s2), isNotNull);
      expectClosed(h);
    });

    testWidgets('another local adjustment selected, and back again', (tester) async {
      final h = await picked(tester);
      h.c.read(selectedLocalIdProvider.notifier).set(_b);
      h.c.read(selectedLocalIdProvider.notifier).set(_a);
      await h.settle();
      expectClosed(h);
      expect(lit(tester, '选择笔画'), isFalse);
    });

    testWidgets('only stroke picking on, without a selected component: also ends when the local adjustment or the photo changes', (tester) async {
      final h = await open(tester);
      n(h).togglePicking();
      expect(sel(h), const StrokeSelection(picking: _a));
      expect(h.c.read(selectedComponentIdProvider), isNull);
      h.c.read(selectedLocalIdProvider.notifier).set(_b);
      expectClosed(h);
      h.c.read(selectedLocalIdProvider.notifier).set(_a);
      n(h).togglePicking();
      expect(sel(h).picking, _a);
      h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
      expectClosed(h);
      h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: [_local()]));
      h.c.read(selectedLocalIdProvider.notifier).set(_a);
      await h.settle();
      expectClosed(h);
    });

    testWidgets('local adjustment deleted', (tester) async {
      final h = await picked(tester);
      h.c.read(documentProvider.notifier).apply((d) => d.copyWith(locals: [_local(_b)]));
      await h.settle();
      expectClosed(h);
    });

    testWidgets('document becomes read-only', (tester) async {
      final h = await picked(tester);
      h.c
          .read(documentProvider.notifier)
          .applyLoaded(EditDocument(source: const SourceInfo(1000, 600), locals: [_local()]));
      await h.settle();
      expect(st(h).readOnly, isTrue);
      expectClosed(h);
    });

    testWidgets('page left, and back again', (tester) async {
      final h = await picked(tester);
      h.c.read(developToolProvider.notifier).set(DevelopTool.light);
      await h.settle();
      expectClosed(h);
      h.c.read(developToolProvider.notifier).set(DevelopTool.local);
      h.c.read(selectedLocalIdProvider.notifier).set(_a);
      await h.settle();
      expectClosed(h);
      expect(lit(tester, '选择笔画'), isFalse);
    });

    testWidgets('dodge page to the local adjustments page: ends too, although the item is still selected', (tester) async {
      final h = await open(
        tester,
        tool: DevelopTool.dodgeBurn,
        locals: [
          LocalAdjustment(
            id: _a,
            presetId: BrushToolPreset.dodgeId,
            components: [
              BrushComponent(id: _brush, strokes: [_stroke(_s1)]),
            ],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 0.5})),
          ),
        ],
      );
      n(h).togglePicking();
      n(h).selectPrevious();
      expect(sel(h).stroke?.id, _s1);
      expect(sel(h).picking, _a);
      h.c.read(developToolProvider.notifier).set(DevelopTool.local);
      await h.settle();
      expect(h.c.read(selectedLocalIdProvider), _a);
      expectClosed(h);
    });

    testWidgets('crop or side-by-side comparison entered; not on again after leaving', (tester) async {
      final h = await open(tester);
      final toggles = <String, void Function()>{
        'crop': () => h.c.read(cropEditModeProvider.notifier).set(!h.c.read(cropEditModeProvider)),
        'side-by-side comparison': h.c.read(compareViewModeProvider.notifier).toggleSplit,
      };
      for (final MapEntry(key: what, value: toggle) in toggles.entries) {
        n(h).togglePicking();
        n(h).select(_brush, _s2);
        await h.settle();
        expect(sel(h).stroke?.id, _s2, reason: what);
        expect(sel(h).picking, _a, reason: what);
        toggle();
        expectClosed(h);
        n(h).togglePicking();
        n(h).selectPrevious();
        expectClosed(h);
        await h.settle();
        toggle();
        await h.settle();
        expectClosed(h);
      }
    });

    testWidgets('brush changed to smart selection or subject', (tester) async {
      for (final mode in [BrushMode.wand, BrushMode.subject]) {
        final h = await picked(tester);
        h.c.read(brushSettingsProvider.notifier).setMode(mode);
        await h.settle();
        expectClosed(h);
        expect(chip('选择笔画'), findsNothing, reason: 'these two modes do not have this row');
        h.c.read(brushSettingsProvider.notifier).setMode(BrushMode.paint);
        await h.settle();
        expectClosed(h);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('the selected component is no longer a brush', (tester) async {
      final h = await picked(tester);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      await h.settle();
      expectClosed(h);
      h.c.read(selectedComponentIdProvider.notifier).set(_brush);
      await h.settle();
      expectClosed(h);
    });

    testWidgets('last remaining stroke deleted with stroke picking on: it switches itself off, the brush settings come back, and both buttons are disabled', (tester) async {
      final h = await open(
        tester,
        locals: [
          _local(_a, [
            BrushComponent(id: _brush, strokes: [_stroke(_s1)]),
          ]),
        ],
      );
      await tap(h, chip('选择笔画'));
      n(h).select(_brush, _s1);
      await h.settle();
      await tap(h, chip('删除'));
      expect(brush(h).strokes, isEmpty);
      expectClosed(h);
      expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsOneWidget);
      expect(usable(tester, '选择笔画'), isFalse);
      expect(usable(tester, '上一笔'), isFalse);
      expect(st(h).history.last.labelKeys, ['localStrokeDelete']);
    });

    testWidgets('the only component with strokes switched off while stroke picking is on', (tester) async {
      final h = await picked(tester);
      h.c
          .read(documentProvider.notifier)
          .apply((d) => d.updateLocal(_a, (l) => l.updateComponent(_brush, (c) => c.withHeader(enabled: false))));
      await h.settle();
      expectClosed(h);
    });

    testWidgets('dodge page changed to burn: the next stroke would create a new item', (tester) async {
      final h = await open(
        tester,
        tool: DevelopTool.dodgeBurn,
        locals: [
          LocalAdjustment(
            id: _a,
            presetId: BrushToolPreset.dodgeId,
            components: [
              BrushComponent(id: _brush, strokes: [_stroke(_s1)]),
            ],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 0.5})),
          ),
        ],
      );
      await tap(h, chip('选择笔画'));
      await tap(h, chip('上一笔'));
      expect(sel(h).stroke?.id, _s1);
      expect(sel(h).picking, _a);
      final presets = h.c.read(presetBrushProvider);
      h.c.read(presetBrushProvider.notifier).set(presets.copyWith(dodgeBurn: PresetBrush.burn));
      await h.settle();
      expectClosed(h);
      expect(usable(tester, '选择笔画'), isFalse);
      expect(usable(tester, '上一笔'), isFalse);
    });
  });

  group('only one can be on', () {
    testWidgets('color picker in the top bar switched on: stroke picking ends and the selected stroke stays; switching picking on again closes the color picker', (tester) async {
      final h = await picked(tester);
      h.c.read(colorPickerModeProvider.notifier).set(true);
      await h.settle();
      expect(sel(h).picking, isNull);
      expect(sel(h).stroke?.id, _s2);
      n(h).togglePicking();
      await h.settle();
      expect(sel(h).picking, _a);
      expect(h.c.read(colorPickerModeProvider), isFalse);
    });

    testWidgets('sampling on the photo switched on: both end (the selected component is no longer a brush)', (tester) async {
      final h = await picked(tester);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      h.c.read(componentSampleProvider.notifier).toggle(_a, _lum);
      await h.settle();
      expectClosed(h);
      expect(h.c.read(componentSampleProvider), const ComponentSampleTarget(_a, _lum));
    });
  });

  group('panel', () {
    testWidgets('both buttons are there but disabled without strokes; after two strokes, the button for the previous stroke takes the second, then the first, then the second again', (tester) async {
      final h = await open(
        tester,
        locals: [
          _local(_a, const [BrushComponent(id: _brush)]),
        ],
      );
      expect(usable(tester, '选择笔画'), isFalse);
      expect(usable(tester, '上一笔'), isFalse);
      await tester.tap(chip('上一笔'), warnIfMissed: false);
      await tester.tap(chip('选择笔画'), warnIfMissed: false);
      await h.settle();
      expectClosed(h);

      await paint(h);
      await paint(h, dy: 30);
      final [first, second] = [for (final s in brush(h).strokes) s.id];
      expect(usable(tester, '选择笔画'), isTrue);
      await tap(h, chip('上一笔'));
      expect(sel(h).stroke?.id, second);
      expect(sel(h).picking, isNull, reason: 'the button for the previous stroke does not switch stroke picking on');
      expect(lit(tester, '选择笔画'), isFalse);
      await tap(h, chip('上一笔'));
      expect(sel(h).stroke?.id, first);
      await tap(h, chip('上一笔'));
      expect(sel(h).stroke?.id, second);
      await h.finish();
    });

    testWidgets('with a selection the settings are those of the stroke and not of the brush; the radius at the selection is remembered', (tester) async {
      final h = await open(tester);
      expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsOneWidget);
      expect(row('大小'), findsOneWidget);
      await tap(h, chip('上一笔'));
      expect(sel(h).stroke, (local: _a, component: _brush, id: _s2, radius: 80));
      expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsNothing);
      expect(said('已选笔画'), findsOneWidget);
      expect(shown(tester, '大小'), '100%');
      expect(tester.widget<MiniSlider>(row('大小')).value, 0.5);
      expect(shown(tester, '硬度'), '50');
      expect(shown(tester, '流量'), '80');
      expect(chip('选择笔画'), findsOneWidget, reason: 'the first row is always there');
      expect(chip('上一笔'), findsOneWidget);
    });

    testWidgets('low window: picking a stroke on the photo scrolls the panel to its settings, unless they are already in view', (tester) async {
      final h = await open(tester, size: const Size(1400, 560));
      Rect panel() => tester.getRect(find.byType(LocalPanel));
      ScrollPosition scroll() => tester
          .state<ScrollableState>(find.descendant(of: find.byType(LocalPanel), matching: find.byType(Scrollable)).first)
          .position;
      n(h).select(_brush, _s2);
      await h.settle();
      expect(scroll().pixels, greaterThan(0));
      for (final label in ['大小', '流量']) {
        final r = tester.getRect(row(label));
        expect(r.top >= panel().top - 0.5 && r.bottom <= panel().bottom + 0.5, isTrue, reason: '$label $r ${panel()}');
      }

      final at = scroll().pixels;
      n(h).select(_brush, _s1);
      await h.settle();
      expect(scroll().pixels, at);
      await h.finish();
    });

    testWidgets('an erasing stroke has a different text', (tester) async {
      final h = await open(
        tester,
        locals: [
          _local(_a, [
            BrushComponent(id: _brush, strokes: [_stroke(_s1), _stroke(_s2, y: 1200, mode: StrokeMode.erase)]),
          ]),
        ],
      );
      await tap(h, chip('上一笔'));
      expect(said('已选笔画（擦除）'), findsOneWidget);
      await tap(h, chip('上一笔'));
      expect(said('已选笔画'), findsOneWidget);
      expect(said('已选笔画（擦除）'), findsNothing);
    });

    testWidgets('stroke picking on without a selection: only one line of explanation; tapping again switches it off', (tester) async {
      final h = await open(tester);
      await tap(h, chip('选择笔画'));
      expect(sel(h), const StrokeSelection(picking: _a));
      expect(lit(tester, '选择笔画'), isTrue);
      expect(said('点击照片中的笔画以选中，再次点击切换到下层笔画'), findsOneWidget);
      expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsNothing);
      await tap(h, chip('选择笔画'));
      expectClosed(h);
      expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsOneWidget);
    });

    testWidgets('selected component is switched off, so a stroke would create a new one: no previous stroke', (tester) async {
      final h = await open(
        tester,
        locals: [
          _local(_a, [
            BrushComponent(id: _brush, strokes: [_stroke(_s1)]),
            const BrushComponent(id: _brush2),
          ]),
        ],
      );
      expect(usable(tester, '上一笔'), isFalse, reason: 'a stroke goes into the last brush component, which has no strokes yet');
      expect(usable(tester, '选择笔画'), isTrue);
      h.c.read(selectedComponentIdProvider.notifier).set(_brush);
      await h.settle();
      expect(usable(tester, '上一笔'), isTrue);
      h.c
          .read(documentProvider.notifier)
          .apply((d) => d.updateLocal(_a, (l) => l.updateComponent(_brush, (c) => c.withHeader(enabled: false))));
      await h.settle();
      expect(usable(tester, '上一笔'), isFalse);
      expect(usable(tester, '选择笔画'), isFalse);
      n(h).selectPrevious();
      n(h).select(_brush, _s1);
      n(h).togglePicking();
      expectClosed(h);
    });

    for (final (tool, name) in [(DevelopTool.dodgeBurn, 'dodge / burn'), (DevelopTool.sponge, 'sponge')]) {
      testWidgets('$name page: no previous stroke without a selected item; after a stroke, which creates an item, there is one and it is selected', (tester) async {
        final h = await open(tester, tool: tool, locals: const [], selected: null);
        expect(usable(tester, '上一笔'), isFalse);
        expect(usable(tester, '选择笔画'), isFalse);
        await paint(h);
        final l = st(h).doc!.locals.single;
        expect(h.c.read(selectedLocalIdProvider), l.id);
        final c = l.components.whereType<BrushComponent>().single;
        await tap(h, chip('上一笔'));
        expect(sel(h).stroke, (local: l.id, component: c.id, id: c.strokes.single.id, radius: c.strokes.single.radius));
        expect(said('已选笔画'), findsOneWidget);
        expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsNothing);
        await tap(h, chip('完成'));
        expect(find.byType(BrushStrokeSettings, skipOffstage: false), findsOneWidget);
        await h.finish();
      });
    }

    testWidgets('history restore page: has a previous stroke only when the snapshot of the selected item can be used', (tester) async {
      LocalAdjustment item(NodeId id, NodeId snapshot) => LocalAdjustment(
        id: id,
        presetId: BrushToolPreset.historyRestoreId,
        components: [
          BrushComponent(id: _brush, strokes: [_stroke(_s1)]),
        ],
        effect: HistoryRestoreEffect(snapshot),
      );
      final h = await open(
        tester,
        tool: DevelopTool.historyRestore,
        locals: [item(_a, _snap), item(_b, const NodeId('h_gone'))],
        snapshots: {
          _snap: HistorySnapshot(
            label: 'exposure',
            at: DateTime.utc(2026),
            fromRevision: 1,
            develop: const DevelopParams(exposure: -0.4),
          ),
        },
      );
      await tap(h, chip('上一笔'));
      expect(sel(h).stroke?.id, _s1);
      expect(said('已选笔画'), findsOneWidget);
      h.c.read(selectedLocalIdProvider.notifier).set(_b);
      await h.settle();
      expectClosed(h);
      expect(usable(tester, '上一笔'), isFalse, reason: 'snapshot gone: the next stroke would create a new item');
      expect(usable(tester, '选择笔画'), isFalse);
    });

    for (final lang in ['zh-CN', 'en-US']) {
      testWidgets('width of a phone in portrait (320): both rows of buttons fit and no text is cut off ($lang)', (tester) async {
        loadTranslations(lang);
        final h = await open(
          tester,
          size: const Size(320, 720),
          locals: [
            _local(_a, [
              BrushComponent(id: _brush, strokes: [_stroke(_s1, mode: StrokeMode.erase)]),
            ]),
          ],
        );
        n(h).togglePicking();
        await h.settle();
        n(h).selectPrevious();
        await h.settle();
        final chips = find.byType(PillChip, skipOffstage: false);
        final labels = find.descendant(of: chips, matching: find.byType(RichText, skipOffstage: false), skipOffstage: false);
        expect(labels.evaluate().length, greaterThanOrEqualTo(4));
        for (final e in labels.evaluate()) {
          final p = e.renderObject! as RenderParagraph;
          expect(p.didExceedMaxLines, isFalse, reason: p.text.toPlainText());
          expect(p.size.width, lessThan(200), reason: p.text.toPlainText());
        }
        final title = lang == 'zh-CN' ? '已选笔画（擦除）' : 'Selected Stroke (Erase)';
        expect(said(title), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a PillChip elsewhere has no additional layer around it; a disabled one is faded and does not react', (tester) async {
      var taps = 0;
      Future<void> pump(VoidCallback? onTap) => tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: PillChip(icon: Icons.add, label: 'x', isActive: false, onTap: onTap),
          ),
        ),
      );
      await pump(() => taps++);
      expect(find.descendant(of: find.byType(PillChip), matching: find.byType(Opacity)), findsNothing);
      final size = tester.getSize(find.byType(PillChip));
      await tester.tap(find.byType(PillChip));
      expect(taps, 1);
      await pump(null);
      expect(tester.widget<Opacity>(find.descendant(of: find.byType(PillChip), matching: find.byType(Opacity))).opacity, 0.4);
      expect(tester.getSize(find.byType(PillChip)), size, reason: 'still takes its place');
      await tester.tap(find.byType(PillChip));
      expect(taps, 1);
    });
  });

  group('the three sliders', () {
    /// The position of the value [v] (0–1) on the slider track.
    Offset at(Rect r, double v) => Offset(r.left + 16 + v * (r.width - 32), r.center.dy);

    Future<(DevelopHarness, Rect)> opened(WidgetTester tester, String label) async {
      final h = await open(tester);
      await tap(h, chip('上一笔'));
      await tester.ensureVisible(row(label));
      await h.settle();
      return (h, tester.getRect(sliderOf(label)));
    }

    testWidgets('size dragged to the end: exactly 400%, four times the radius at the selection; one history step and none during the drag; an undo returns to 100%', (tester) async {
      final (h, r) = await opened(tester, '大小');
      final before = st(h).history.length;
      final g = await tester.startGesture(at(r, 0.5), kind: PointerDeviceKind.mouse);
      await tester.pump();
      for (var i = 0; i < 8; i++) {
        await g.moveBy(Offset(0.7 * (r.width - 32) / 8, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(stroke(h, _s2).radius, 320, reason: 'the document follows during the drag');
      expect(st(h).history, hasLength(before), reason: 'no history during the drag');
      await g.up();
      await g.removePointer();
      await h.settle();
      expect(stroke(h, _s2).radius, 320);
      expect(shown(tester, '大小'), '400%');
      expect(st(h).history, hasLength(before + 1));
      expect(st(h).history.last.labelKeys, ['localStrokeEdit']);
      expect(sel(h).stroke?.radius, 80, reason: 'the ratio is still relative to the size at the selection');
      expect(stroke(h, _s1).radius, 80, reason: 'other strokes unchanged');
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(stroke(h, _s2).radius, 80);
      expect(shown(tester, '大小'), '100%');
      expect(sel(h).stroke?.id, _s2);
    });

    testWidgets('size: exactly 200% at three quarters, with exactly twice the radius; values between are rounded to 1%, and what is shown is what is stored', (tester) async {
      final (h, _) = await opened(tester, '大小');
      final before = st(h).history.length;
      final s = tester.widget<Slider>(sliderOf('大小'));
      s.onChangeStart!(0.5);
      s.onChanged!(0.75);
      await tester.pump();
      expect(stroke(h, _s2).radius, 160);
      s.onChanged!(0.6180339);
      await tester.pump();
      final pct = (25 * math.pow(16, 0.6180339)).round();
      expect(stroke(h, _s2).radius, 80 * (pct / 100));
      expect(shown(tester, '大小'), '$pct%');
      tester.widget<Slider>(sliderOf('大小')).onChangeEnd!(0.6180339);
      await h.settle();
      expect(st(h).history, hasLength(before + 1));
      expect(tester.widget<MiniSlider>(row('大小')).value, strokeSizeToSlider(pct));
    });

    testWidgets('hardness and flow: written as multiples of 0.01, with one history step each', (tester) async {
      for (final (label, read) in <(String, double Function(Stroke))>[('硬度', (s) => s.hardness), ('流量', (s) => s.opacity)]) {
        final (h, r) = await opened(tester, label);
        final before = st(h).history.length;
        final was = read(stroke(h, _s2));
        final g = await tester.startGesture(r.center, kind: PointerDeviceKind.mouse);
        await tester.pump();
        for (var i = 0; i < 5; i++) {
          await g.moveBy(const Offset(-7.3, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await g.removePointer();
        await h.settle();
        final v = read(stroke(h, _s2));
        expect(v, isNot(was), reason: label);
        expect((v * 100).round() / 100, v, reason: label);
        expect(shown(tester, label), '${(v * 100).round()}');
        expect(st(h).history, hasLength(before + 1), reason: label);
        expect(stroke(h, _s2).radius, 80);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('original value outside the slider range: clamped only for display and not written back without a drag', (tester) async {
      final h = await open(
        tester,
        locals: [
          _local(_a, [
            BrushComponent(id: _brush, strokes: [_stroke(_s1).copyWith(opacity: 0.02, hardness: 1.5)]),
          ]),
        ],
      );
      final before = st(h).doc;
      await tap(h, chip('上一笔'));
      expect(shown(tester, '流量'), '5');
      expect(shown(tester, '硬度'), '100');
      // The ratio can get out of range after an undo. Here the radius is set directly to 10 times
      // the one at the selection.
      LocalAdjustmentActions.reading(h.c.read).editStroke(_a, _brush, _s1, (s) => s.copyWith(radius: 800));
      await h.settle();
      expect(shown(tester, '大小'), '400%');
      expect(tester.widget<MiniSlider>(row('大小')).value, 1);
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(identical(st(h).doc!.locals, before!.locals) || st(h).doc!.locals == before.locals, isTrue);
      expect(stroke(h, _s1).opacity, 0.02);
      expect(stroke(h, _s1).hardness, 1.5);
    });

    testWidgets('panel unmounted during a drag: still goes into the history as one step', (tester) async {
      final (h, r) = await opened(tester, '大小');
      final before = st(h).history.length;
      final g = await tester.startGesture(at(r, 0.5), kind: PointerDeviceKind.mouse);
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await g.moveBy(Offset(0.2 * (r.width - 32) / 4, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final dragged = stroke(h, _s2).radius;
      expect(dragged, greaterThan(120));
      h.c.read(developToolProvider.notifier).set(DevelopTool.light);
      await h.settle();
      await g.up();
      await g.removePointer();
      await h.settle();
      expect(stroke(h, _s2).radius, dragged);
      expect(st(h).history, hasLength(before + 1));
      expectClosed(h);
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(stroke(h, _s2).radius, 80);
    });

    testWidgets('another stroke selected during a drag: the old one commits one step; the finger still drags, but the new one does not change', (tester) async {
      final (h, r) = await opened(tester, '大小');
      final before = st(h).history.length;
      final g = await tester.startGesture(at(r, 0.5), kind: PointerDeviceKind.mouse);
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await g.moveBy(Offset(0.2 * (r.width - 32) / 4, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final dragged = stroke(h, _s2).radius;
      expect(dragged, greaterThan(120));
      n(h).selectPrevious();
      await h.settle();
      expect(sel(h).stroke?.id, _s1);
      expect(st(h).history, hasLength(before + 1));
      expect(h.c.read(isUserDraggingSliderProvider), isFalse);
      for (var i = 0; i < 4; i++) {
        await g.moveBy(Offset(0.1 * (r.width - 32) / 4, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await g.removePointer();
      await h.settle();
      expect(stroke(h, _s1).radius, 80);
      expect(stroke(h, _s2).radius, dragged);
      expect(shown(tester, '大小'), '100%');
      expect(st(h).history, hasLength(before + 1));
    });

    testWidgets('dragging the hardness of the selected stroke: nothing else in the panel is rebuilt', (tester) async {
      final (h, r) = await opened(tester, '硬度');
      final counts = <Type, int>{};
      debugOnRebuildDirtyWidget = (e, _) => counts.update(e.widget.runtimeType, (n) => n + 1, ifAbsent: () => 1);
      addTearDown(() => debugOnRebuildDirtyWidget = null);
      final g = await tester.startGesture(r.center, kind: PointerDeviceKind.mouse);
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await g.moveBy(const Offset(-8, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await g.removePointer();
      await h.settle();
      debugOnRebuildDirtyWidget = null;
      expect(stroke(h, _s2).hardness, lessThan(0.5));
      for (final t in [LocalPanel, LocalRow, LocalMaskControls, LocalParamsControls, BrushControls, StrokeAwareBrushSettings]) {
        expect(counts[t] ?? 0, 0, reason: '$t');
      }
    });
  });
}
