// Keys while a painted stroke is being changed: Delete and Backspace remove the selected stroke,
// and Esc and the back button on Android close it. Uses the real develop screen and the real focus.
import 'dart:convert';

import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/keybindings/app_action.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';
import '../helpers/translations.dart';

const _a = NodeId('l_a'), _brush = NodeId('c_brush'), _lum = NodeId('c_lum');
const _s1 = NodeId('s_1'), _s2 = NodeId('s_2'), _s3 = NodeId('s_3');
const _delete = LogicalKeyboardKey.delete, _backspace = LogicalKeyboardKey.backspace, _esc = LogicalKeyboardKey.escape;

class _Viewport extends FakeViewport {
  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

Stroke _stroke(NodeId id, double y) =>
    Stroke(id: id, points: StrokePoints.fromVecs([Vec2(1000, y), Vec2(5000, y)]), radius: 100, hardness: 0.5);

LocalAdjustment _local() => LocalAdjustment(
  id: _a,
  components: [
    BrushComponent(id: _brush, strokes: [_stroke(_s1, 1000), _stroke(_s2, 2000), _stroke(_s3, 3000)]),
    const LuminanceRangeComponent(id: _lum, op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
  ],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

void main() {
  setUp(() => loadTranslations('zh-CN'));

  /// Opens the develop screen on the local adjustments page and selects the stroke [selected].
  /// [bound] is the action that Delete is bound to.
  Future<DevelopHarness> open(
    WidgetTester tester, {
    NodeId? selected = _s2,
    bool picking = false,
    AppAction? bound,
  }) async {
    final h = await DevelopHarness.pump(
      tester,
      viewport: _Viewport.new,
      prefs: {
        if (bound != null) 'keybindings_v1': jsonEncode({bound.name: _delete.keyId}),
      },
    );
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: [_local()]));
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    h.c.read(selectedLocalIdProvider.notifier).set(_a);
    await h.settle();
    final n = h.c.read(strokeSelectionProvider.notifier);
    if (picking) n.togglePicking();
    if (selected != null) n.select(_brush, selected);
    await h.settle();
    return h;
  }

  DocumentState st(DevelopHarness h) => h.c.read(documentProvider);
  StrokeSelection sel(DevelopHarness h) => h.c.read(strokeSelectionProvider);
  List<NodeId> strokes(DevelopHarness h) => [
    for (final s in (st(h).doc!.localById(_a)!.componentById(_brush)! as BrushComponent).strokes) s.id,
  ];
  ShotFlag flag(DevelopHarness h) => h.c.read(activeShotProvider)!.flag;

  /// Presses [k] once, with [repeats] repeated key downs while it is held. Returns for each event
  /// whether it was handled.
  Future<List<bool>> press(DevelopHarness h, LogicalKeyboardKey k, {int repeats = 0}) async {
    final handled = [await h.tester.sendKeyDownEvent(k)];
    for (var i = 0; i < repeats; i++) {
      handled.add(await h.tester.sendKeyRepeatEvent(k));
      await h.tester.pump();
    }
    handled.add(await h.tester.sendKeyUpEvent(k));
    await h.settle();
    return handled;
  }

  group('deleting the selected stroke', () {
    for (final k in [_delete, _backspace]) {
      testWidgets('${k.keyLabel}: one history step, and an undo brings it back; stroke picking stays on', (tester) async {
        final h = await open(tester, picking: true);
        final before = st(h).history.length;
        expect(await press(h, k), everyElement(isTrue));
        expect(strokes(h), [_s1, _s3]);
        expect(sel(h), const StrokeSelection(picking: _a));
        expect(st(h).history, hasLength(before + 1));
        h.c.read(documentProvider.notifier).undo();
        await h.settle();
        expect(strokes(h), [_s1, _s2, _s3]);
        expect(sel(h).stroke, isNull);
      });
    }

    testWidgets('also deletes with Ctrl held (just used to pick by click)', (tester) async {
      final h = await open(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      expect(await press(h, _delete), everyElement(isTrue));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(strokes(h), [_s1, _s3]);
    });

    testWidgets('nothing selected: goes to the action bound to the key, or is not handled', (tester) async {
      var h = await open(tester, selected: null, picking: true, bound: AppAction.flagReject);
      await press(h, _delete);
      expect(flag(h), ShotFlag.reject);
      expect(await press(h, _backspace), everyElement(isFalse));
      expect(strokes(h), hasLength(3));
      await h.finish();
      h = await open(tester, selected: null);
      expect(await press(h, _delete, repeats: 1), everyElement(isFalse));
      expect(strokes(h), hasLength(3));
    });

    testWidgets('deletes first even when bound to another action; holding it deletes only one stroke and does not run that action, but the next press does', (tester) async {
      final h = await open(tester, bound: AppAction.brushLarger);
      double radius() => h.c.read(brushSettingsProvider).radius;
      final before = st(h).history.length, r = radius();
      expect(await press(h, _delete, repeats: 5), everyElement(isTrue));
      expect(strokes(h), [_s1, _s3]);
      expect(st(h).history, hasLength(before + 1));
      expect(radius(), r);
      expect(await press(h, _delete, repeats: 1), [isTrue, isTrue, isFalse]);
      expect(radius(), greaterThan(r));
      expect(strokes(h), [_s1, _s3]);
    });

    testWidgets('another stroke selected while the key is held: deleted only on the next press', (tester) async {
      final h = await open(tester);
      await tester.sendKeyDownEvent(_delete);
      h.c.read(strokeSelectionProvider.notifier).select(_brush, _s3);
      expect(await tester.sendKeyRepeatEvent(_delete), isTrue);
      expect(await tester.sendKeyUpEvent(_delete), isTrue);
      expect(strokes(h), [_s1, _s3]);
      await press(h, _delete);
      expect(strokes(h), [_s1]);
    });

    testWidgets('still deletes characters in the text field for renaming', (tester) async {
      final h = await open(tester);
      await tester.ensureVisible(find.byIcon(Icons.edit_outlined).first);
      await tester.tap(find.byIcon(Icons.edit_outlined).first);
      await h.settle();
      final field = find.byType(EditableText);
      await tester.enterText(field, 'abc');
      final text = tester.state<EditableTextState>(field).widget.controller;
      await press(h, _backspace);
      expect(text.text, 'ab');
      expect(strokes(h), hasLength(3));
      expect(sel(h).stroke?.id, _s2);
    });

    testWidgets('during a slider drag or a stroke: swallowed without deleting; a press after the release deletes', (tester) async {
      final h = await open(tester, bound: AppAction.flagReject);
      final box = tester.renderObject<RenderBox>(find.byType(LocalMaskOverlay));
      final drag = h.c.read(isUserDraggingSliderProvider.notifier);
      drag.set(true);
      expect(await press(h, _delete, repeats: 2), everyElement(isTrue));
      expect(strokes(h), hasLength(3));
      drag.set(false);
      await h.settle();

      final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await g.down(box.localToGlobal(box.size.center(Offset.zero)));
      await tester.pump();
      expect(sel(h).stroke?.id, _s2, reason: 'not yet confirmed as a stroke');
      expect(await press(h, _delete), everyElement(isTrue));
      expect(strokes(h), hasLength(3));
      await g.cancel();
      await g.removePointer();
      await h.settle();

      expect(sel(h).stroke?.id, _s2);
      expect(flag(h), ShotFlag.none);
      await press(h, _delete);
      expect(strokes(h), [_s1, _s3]);
    });

    testWidgets('Delete and Esc also work with the focus on a slider', (tester) async {
      final h = await open(tester);
      final slider = find.byType(Slider).first;
      await tester.ensureVisible(slider);
      Element? inside() {
        final at = FocusManager.instance.primaryFocus?.context;
        return at?.findAncestorWidgetOfExactType<Slider>() == null ? null : at! as Element;
      }

      for (var i = 0; i < 80 && inside() == null; i++) {
        await press(h, LogicalKeyboardKey.tab);
      }
      expect(inside(), isNotNull);
      expect(await press(h, _delete), everyElement(isTrue));
      expect(strokes(h), [_s1, _s3]);
      h.c.read(strokeSelectionProvider.notifier).select(_brush, _s1);
      await h.settle();
      expect(await press(h, _esc), [isTrue, isFalse]);
      expect(sel(h), const StrokeSelection());
    });

    testWidgets('not used in full screen', (tester) async {
      final h = await open(tester);
      h.c.read(fullscreenPreviewProvider.notifier).set(true);
      await h.settle();
      expect(await press(h, _delete), everyElement(isFalse));
      expect(strokes(h), hasLength(3));
    });
  });

  group('dismiss', () {
    final ways = <String, Future<void> Function(DevelopHarness h)>{
      'Esc': (h) => press(h, _esc),
      'back button': (h) async {
        await h.tester.binding.handlePopRoute();
        await h.settle();
      },
    };
    for (final MapEntry(key: name, value: close) in ways.entries) {
      testWidgets('$name: closes the selected stroke together with stroke picking; changes nothing else and does not ask whether to exit', (tester) async {
        for (final (selected, picking) in [(_s2, true), (_s2, false), (null, true)]) {
          final h = await open(tester, selected: selected, picking: picking);
          expect(sel(h).local, _a);
          await close(h);
          expect(sel(h), const StrokeSelection());
          expect(h.c.read(selectedLocalIdProvider), _a);
          expect(strokes(h), hasLength(3));
          expect(find.text(tr('exitConfirmTitle')), findsNothing);
          expect(find.byType(LocalMaskOverlay), findsOneWidget);
          await h.finish();
        }
      });

      testWidgets('$name with sampling on: closes sampling first, and acts here on the next press', (tester) async {
        final h = await open(tester);
        h.c.read(componentSampleProvider.notifier).toggle(_a, _lum);
        await h.settle();
        await close(h);
        expect(h.c.read(componentSampleProvider), isNull);
        expect(sel(h).stroke?.id, _s2);
        await close(h);
        expect(sel(h), const StrokeSelection());
      });
    }

    testWidgets('in full screen, Esc leaves full screen and the selection stays', (tester) async {
      final h = await open(tester, picking: true);
      h.c.read(fullscreenPreviewProvider.notifier).set(true);
      await h.settle();
      await press(h, _esc);
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
      expect((sel(h).stroke?.id, sel(h).picking), (_s2, _a));
    });
  });
}
