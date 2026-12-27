// Brush shortcuts: [ makes it smaller, ] larger, and with Shift they change the hardness. Covers
// when they work and square brackets typed with AltGr.
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/screens/keybinding_settings_screen.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

const _smaller = LogicalKeyboardKey.bracketLeft, _larger = LogicalKeyboardKey.bracketRight;
const _shift = LogicalKeyboardKey.shiftLeft, _ctrl = LogicalKeyboardKey.controlLeft;
const _alt = LogicalKeyboardKey.altLeft, _altRight = LogicalKeyboardKey.altRight;
const _local = NodeId('l_a');

LocalAdjustment _brushLocal() => LocalAdjustment(
  id: _local,
  components: const [BrushComponent(id: NodeId('c_a'))],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

void main() {
  setUp(() => loadTranslations('zh-CN'));

  Future<DevelopHarness> open(
    WidgetTester tester,
    DevelopTool tool, {
    List<LocalAdjustment> locals = const [],
    NodeId? selected,
    Map<String, Object> prefs = const {},
  }) async {
    final h = await DevelopHarness.pump(tester, prefs: prefs);
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: locals));
    h.c.read(selectedLocalIdProvider.notifier).set(selected);
    h.c.read(developToolProvider.notifier).set(tool);
    await h.settle();
    return h;
  }

  /// Presses [k] once, with [repeats] repeated key downs while it is held. Returns whether the
  /// press was handled.
  Future<bool> press(
    DevelopHarness h,
    LogicalKeyboardKey k, {
    List<LogicalKeyboardKey> held = const [],
    String? character,
    int repeats = 0,
  }) async {
    for (final m in held) {
      await h.tester.sendKeyDownEvent(m);
    }
    final handled = await h.tester.sendKeyDownEvent(k, character: character);
    for (var i = 0; i < repeats; i++) {
      expect(await h.tester.sendKeyRepeatEvent(k, character: character), handled, reason: 'a repeat acts like the press');
    }
    await h.tester.sendKeyUpEvent(k);
    for (final m in held.reversed) {
      await h.tester.sendKeyUpEvent(m);
    }
    await h.tester.pump();
    return handled;
  }

  BrushSettings brush(DevelopHarness h) => h.c.read(brushSettingsProvider);
  BrushSettingsNotifier brushes(DevelopHarness h) => h.c.read(brushSettingsProvider.notifier);
  String size(DevelopHarness h) => formatBrushSize(brush(h).radius);
  RetouchBrush retouch(DevelopHarness h, RetouchToolKind k) => h.c.read(retouchToolProvider).brushOf(k);
  String shown(DevelopHarness h, RetouchToolKind k) => formatBrushSize(retouch(h, k).radius);

  testWidgets('keys work as usual after a dropdown, a popup menu or the rename dialog closes; a pan key held while it opens is let go', (tester) async {
    final h = await open(
      tester,
      DevelopTool.local,
      locals: [
        _brushLocal().copyWith(components: const [BrushComponent(id: NodeId('c_a')), BrushComponent(id: NodeId('c_b'))]),
      ],
      selected: _local,
    );
    final op = find.byType(DropdownButton<MaskOp>), rename = find.byIcon(Icons.edit_outlined);
    final add = find.descendant(of: find.byType(LocalPanel), matching: find.byType(PopupMenuButton<String>));
    final menuItem = find.byType(DropdownMenuItem<MaskOp>);
    final items = menuItem.evaluate().length;
    for (final (name, opener, isOpen, close) in [
      ('dropdown, an item chosen', op, () => menuItem.evaluate().length > items, () => tester.tap(menuItem.last)),
      ('dropdown, Esc', op, () => menuItem.evaluate().length > items, () => press(h, LogicalKeyboardKey.escape)),
      ('popup menu, a tap elsewhere', add, () => find.byType(PopupMenuItem<String>).evaluate().isNotEmpty, () => tester.tapAt(const Offset(4, 4))),
      ('rename, OK', rename, () => find.byType(AlertDialog).evaluate().isNotEmpty, () => tester.tap(find.byType(TextButton).last)),
      ('rename, Esc', rename, () => find.byType(AlertDialog).evaluate().isNotEmpty, () => press(h, LogicalKeyboardKey.escape)),
    ]) {
      for (final space in [false, true]) {
        final why = '$name${space ? ', opened with the pan key held' : ''}';
        if (space) {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
          expect(h.c.read(previewPanHoldProvider), isTrue, reason: why);
        }
        await tester.ensureVisible(opener.first);
        await tester.tap(opener.first);
        await h.settle();
        expect(isOpen(), isTrue, reason: why);
        expect(h.c.read(previewPanHoldProvider), isFalse, reason: why);
        if (space) await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await close();
        await h.settle();
        expect(isOpen(), isFalse, reason: why);

        final before = size(h);
        expect(await press(h, _larger), isTrue, reason: why);
        expect(size(h), isNot(before), reason: why);
        expect(await press(h, LogicalKeyboardKey.digit1, held: const [_ctrl]), isTrue, reason: why);
        await h.settle();
        expect(h.zoom, greaterThan(1.5), reason: why);
        await press(h, LogicalKeyboardKey.digit0, held: const [_ctrl]);
        await h.settle();
        expect(h.zoom, closeTo(1, 1e-6), reason: why);
      }
    }
    await h.finish();
  });

  testWidgets('from the smallest size to the largest and back: every press changes the number in the panel, and it stops at both ends', (tester) async {
    final h = await open(tester, DevelopTool.dodgeBurn);
    brushes(h).setRadius(kBrushRadiusMin);
    await tester.pump();
    for (final (key, end) in [(_larger, kBrushRadiusMax), (_smaller, kBrushRadiusMin)]) {
      var n = 0;
      // Every press changes the number until it reaches the end. The last step may still move a
      // little within that number.
      while (size(h) != formatBrushSize(end)) {
        final before = size(h);
        expect(await press(h, key), isTrue);
        expect(size(h), isNot(before));
        expect(find.text(size(h)), findsWidgets, reason: 'the panel follows');
        expect(++n, lessThan(60));
      }
      expect(n, greaterThan(20));
      expect(await press(h, key, repeats: 1), isTrue, reason: 'handled also at the end');
      expect(brush(h).radius, end);
    }
    // Away from the ends, one step larger and one step smaller return to the original value.
    for (final r in [0.0031, 0.0045, 0.0052, kBrushRadiusDefault, 0.0871, 0.12]) {
      for (final (there, back) in [(_larger, _smaller), (_smaller, _larger)]) {
        brushes(h).setRadius(r);
        await press(h, there);
        expect(size(h), isNot(formatBrushSize(r)));
        await press(h, back);
        expect(size(h), formatBrushSize(r));
      }
    }
    await h.settle();
  });

  testWidgets('holding the key keeps changing it; with Shift it changes the hardness to the next multiple of ten and stops at 0 and 100', (tester) async {
    final h = await open(tester, DevelopTool.dodgeBurn);
    brushes(h).setRadius(0.02);
    expect(await press(h, _larger, repeats: 3), isTrue);
    expect(brush(h).radius, closeTo(0.02 * 1.2 * 1.2 * 1.2 * 1.2, 1e-9));
    final r = brush(h).radius;
    for (final (from, key, want) in [(0.73, _larger, 80), (0.73, _smaller, 70), (0.7, _larger, 80), (0.7, _smaller, 60)]) {
      brushes(h).setHardness(from);
      expect(await press(h, key, held: [_shift]), isTrue);
      expect(brush(h).hardness * 100, closeTo(want, 1e-9), reason: '$from');
    }
    await press(h, _larger, held: [_shift], repeats: 8);
    expect(brush(h).hardness, 1);
    await press(h, _smaller, held: [_shift], repeats: 12);
    expect(brush(h).hardness, 0);
    expect(brush(h).radius, r, reason: 'the size does not change');
    await h.settle();
  });

  testWidgets('each of the four retouch tools changes its own brush, which is kept when switching away and back; works also before a sample is taken', (tester) async {
    final h = await open(tester, DevelopTool.spotRemove);
    final want = <RetouchToolKind, String>{};
    for (final k in RetouchToolKind.values) {
      h.c.read(developToolProvider.notifier).set(k.tool);
      await h.settle();
      expect(h.c.read(retouchToolProvider).source, isNull);
      final others = {for (final o in RetouchToolKind.values) if (o != k) o: retouch(h, o).radius};
      final before = shown(h, k), hardness = retouch(h, k).hardness;
      expect(await press(h, k == RetouchToolKind.clone ? _smaller : _larger), isTrue, reason: k.name);
      expect(shown(h, k), isNot(before));
      expect(retouch(h, k).hardness, hardness);
      expect(await press(h, _smaller, held: [_shift]), isTrue);
      expect(retouch(h, k).hardness, lessThan(hardness));
      expect({for (final o in others.keys) o: retouch(h, o).radius}, others);
      want[k] = shown(h, k);
    }
    for (final k in RetouchToolKind.values) {
      h.c.read(developToolProvider.notifier).set(k.tool);
      await h.settle();
      expect(shown(h, k), want[k]);
    }
    // The ends are 0.2 and 10, the same as for the slider in the panel.
    const k = RetouchToolKind.history;
    await press(h, _larger, repeats: 40);
    expect(retouch(h, k).radius, 0.1);
    await press(h, _smaller, repeats: 60);
    expect(retouch(h, k).radius, 0.002);
    await h.settle();
  });

  testWidgets('the local brush and the preset brush are the same one; switching between the pages always changes the brush in hand', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_brushLocal()], selected: _local);
    final clone = retouch(h, RetouchToolKind.clone).radius;
    var last = brush(h).radius;
    for (final tool in [
      DevelopTool.local,
      DevelopTool.dodgeBurn,
      DevelopTool.sponge,
      DevelopTool.historyRestore,
      DevelopTool.local,
    ]) {
      h.c.read(developToolProvider.notifier).set(tool);
      h.c.read(selectedLocalIdProvider.notifier).set(_local);
      await h.settle();
      expect(await press(h, _larger), isTrue, reason: tool.name);
      expect(brush(h).radius, greaterThan(last));
      last = brush(h).radius;
    }
    expect(retouch(h, RetouchToolKind.clone).radius, clone);
    h.c.read(developToolProvider.notifier).set(DevelopTool.spotRemove);
    await h.settle();
    await press(h, _larger);
    expect(brush(h).radius, last);
    expect(retouch(h, RetouchToolKind.clone).radius, greaterThan(clone));
    await h.settle();
  });

  testWidgets('the brush in hand is known: numbers in the notation of the panel, where the cursor is and whether it is a ring or a cross, and a tip equal to the ring of the cursor', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_brushLocal()], selected: _local);
    ActiveBrush hand() => h.c.read(activeBrushProvider).current!;
    Offset at() => h.rect.center + const Offset(30, 20);
    expect(hand().cursor, isNull);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: at());
    await tester.pump();
    for (final (tool, ring, size, hardness) in [
      (DevelopTool.local, true, '1.5', '70'),
      (DevelopTool.spotRemove, false, '2.0', '100%'),
      (DevelopTool.spotHeal, true, '1.5', '60%'),
      (DevelopTool.sponge, true, '1.5', '70'),
    ]) {
      h.c.read(developToolProvider.notifier).set(tool);
      await h.settle();
      await mouse.moveTo(at() + const Offset(1, 0));
      await mouse.moveTo(at());
      await tester.pump();
      expect((hand().sizeText, hand().hardnessText), (size, hardness), reason: tool.name);
      expect(find.text(size), findsWidgets, reason: '${tool.name}: in the panel');
      expect(find.text(hardness), findsWidgets, reason: '${tool.name}: in the panel');
      final display = h.c.read(hiResDisplaySizeProvider)!;
      final cursor = hand().cursor!;
      expect(cursor.ring, ring, reason: tool.name);
      expect((cursor.at - const Offset(30, 20) - display.center(Offset.zero)).distance, lessThan(1e-6));
      final tip = hand().tipAt(cursor.at)!;
      expect(tip.at, cursor.at);
      expect(tip.circle, closeTo(hand().radius * display.width, 1e-6));
    }
    await mouse.removePointer();
    await h.settle();
  });

  testWidgets('does nothing without a brush in hand', (tester) async {
    final gradient = LocalAdjustment(
      id: const NodeId('l_g'),
      components: const [LinearGradientComponent(id: NodeId('c_g'), start: Vec2(100, 100), end: Vec2(900, 900))],
      effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
    );
    final h = await open(tester, DevelopTool.local, locals: [_brushLocal(), gradient], selected: _local);
    final before = brush(h).radius, tools = h.c.read(retouchToolProvider);
    Future<void> none(String why) async {
      await h.settle();
      expect(await press(h, _larger), isFalse, reason: why);
      expect(await press(h, _smaller, held: [_shift]), isFalse, reason: why);
      expect(brush(h).radius, before, reason: why);
      expect(brush(h).hardness, BrushSettings.neutral.hardness, reason: why);
      expect(h.c.read(retouchToolProvider), same(tools), reason: why);
    }

    brushes(h).setMode(BrushMode.wand);
    await none('smart selection');
    brushes(h).setMode(BrushMode.subject);
    await none('subject');
    brushes(h).setMode(BrushMode.paint);
    h.c.read(selectedLocalIdProvider.notifier).set(const NodeId('l_g'));
    await none('only a gradient');
    h.c.read(selectedLocalIdProvider.notifier).set(null);
    await none('nothing selected');
    h.c.read(developToolProvider.notifier).set(DevelopTool.light);
    await none('light');
    h.c.read(developToolProvider.notifier).set(DevelopTool.spotRemove);
    h.c.read(cropEditModeProvider.notifier).set(true);
    await none('crop');
    h.c.read(cropEditModeProvider.notifier).set(false);
    h.c.read(compareViewModeProvider.notifier).toggleSplit();
    await none('side-by-side comparison');
    h.c.read(compareViewModeProvider.notifier).turnOff();
    for (final tool in [DevelopTool.spotRemove, DevelopTool.dodgeBurn]) {
      h.c.read(developToolProvider.notifier).set(tool);
      h.c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: SourceInfo(100, 80)));
      expect(h.c.read(documentProvider).readOnly, isTrue);
      await none('read-only');
    }
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source));
    await h.settle();
    expect(await press(h, _larger), isTrue, reason: 'works again');
    await h.settle();
  });

  testWidgets('works in full screen', (tester) async {
    final h = await open(tester, DevelopTool.dodgeBurn);
    await press(h, LogicalKeyboardKey.f11);
    await h.settle();
    expect(h.c.read(fullscreenPreviewProvider), isTrue);
    final r = brush(h).radius, hard = brush(h).hardness;
    expect(await press(h, _larger, repeats: 1), isTrue);
    expect(await press(h, _larger, held: [_shift]), isTrue);
    expect(brush(h).radius, closeTo(r * 1.44, 1e-9));
    expect(brush(h).hardness, greaterThan(hard));
    await press(h, LogicalKeyboardKey.f11);
    await h.settle();
    expect(await press(h, _smaller), isTrue);
    expect(brush(h).radius, closeTo(r * 1.2, 1e-9));
    await h.settle();
  });

  testWidgets('while a stroke is being painted: no change, and the finished stroke keeps its size', (tester) async {
    final h = await open(tester, DevelopTool.local, locals: [_brushLocal()], selected: _local);
    final r = brush(h).radius;
    final g = await tester.startGesture(h.rect.center, kind: PointerDeviceKind.mouse);
    await g.moveBy(const Offset(30, 5));
    await tester.pump();
    expect(h.c.read(renderSchedulerProvider).interacting, isTrue);
    expect(await press(h, _larger, repeats: 2), isTrue, reason: 'handled, and not passed on to other widgets');
    expect(await press(h, _larger, held: [_shift]), isTrue);
    expect((brush(h).radius, brush(h).hardness), (r, BrushSettings.neutral.hardness));
    await g.moveBy(const Offset(30, 5));
    await g.up();
    await h.settle();
    final s = h.c.read(documentProvider).doc!.localById(_local)!.components.whereType<BrushComponent>().single.strokes.single;
    expect(s.radius, closeTo(r * h.source.width, 1e-6));
    expect(await press(h, _larger), isTrue);
    expect(brush(h).radius, greaterThan(r));
    await g.removePointer();
    await h.finish();
  });

  testWidgets('rebound: the new key and Shift + the new key work, and [ no longer does', (tester) async {
    final k = LogicalKeyboardKey.keyK.keyId, j = LogicalKeyboardKey.keyJ.keyId;
    final h = await open(
      tester,
      DevelopTool.dodgeBurn,
      prefs: {'keybindings_v1': jsonEncode({'brushSmaller': j, 'brushLarger': k})},
    );
    final r = brush(h).radius;
    expect(await press(h, LogicalKeyboardKey.keyK), isTrue);
    expect(brush(h).radius, closeTo(r * 1.2, 1e-9));
    expect(await press(h, LogicalKeyboardKey.keyJ), isTrue);
    expect(brush(h).radius, closeTo(r, 1e-9));
    expect(await press(h, LogicalKeyboardKey.keyJ, held: [_shift]), isTrue);
    expect(brush(h).hardness * 100, closeTo(60, 1e-9));
    expect(await press(h, _smaller), isFalse);
    expect(await press(h, _larger, held: [_shift]), isFalse);
    await h.settle();
  });

  testWidgets('[ ] typed with AltGr work; Ctrl or Alt with a square bracket does not; AltGr + a digit does not rate', (tester) async {
    final h = await open(tester, DevelopTool.dodgeBurn);
    final r = brush(h).radius;
    for (final altGr in [
      [_ctrl, _altRight],
      [_ctrl, _alt],
      [_altRight],
    ]) {
      expect(await press(h, LogicalKeyboardKey.digit8, held: altGr, character: '['), isTrue, reason: '$altGr');
      expect(brush(h).radius, closeTo(r / 1.2, 1e-9));
      expect(await press(h, LogicalKeyboardKey.digit9, held: altGr, character: ']', repeats: 1), isTrue);
      expect(brush(h).radius, closeTo(r * 1.2, 1e-9));
      brushes(h).setRadius(r);
    }
    expect(await press(h, LogicalKeyboardKey.digit8, held: [_ctrl, _altRight], character: ''), isFalse);
    for (final held in [
      [_ctrl],
      [_alt],
      [_ctrl, _shift],
      [LogicalKeyboardKey.metaLeft],
      [_ctrl, _altRight],
    ]) {
      expect(await press(h, _smaller, held: held), isFalse, reason: '$held');
    }
    expect(await press(h, LogicalKeyboardKey.digit8, held: [_alt], character: '['), isFalse, reason: 'the left Alt is not AltGr');
    expect(brush(h).radius, r);
    expect(brush(h).hardness, BrushSettings.neutral.hardness);
    // The character belongs to the key itself, so it does not count.
    h.c.read(shotsNotifierProvider.notifier).updateRating(h.a, 3);
    await tester.pump();
    expect(await press(h, LogicalKeyboardKey.digit0, held: [_ctrl, _altRight], character: '0'), isFalse);
    expect(h.c.read(activeShotProvider)?.rating, 3);
    await h.settle();
  });

  testWidgets('brush group on the settings page: two keys and the note below', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(900, 4000);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(const ProviderScope(child: MaterialApp(home: KeybindingSettingsScreen())));
    await tester.pump();
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    for (final hint in ['按住 Shift 调整硬度，按住 Alt 擦除', '按住 Ctrl 点击笔画可选中，按 Delete 删除']) {
      expect(top('画笔'), lessThan(top(hint)));
      expect(top(hint), lessThan(top('画笔变小')));
    }
    for (final (label, key) in [('画笔变小', '['), ('画笔变大', ']')]) {
      expect(find.descendant(of: find.widgetWithText(ListTile, label), matching: find.text(key)), findsOneWidget);
    }
  });

  testWidgets('typing in a text field: the square brackets go to the text field', (tester) async {
    final h = await open(tester, DevelopTool.watermark);
    h.c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig(enabled: true, exifMode: ExifMode.custom));
    await h.settle();
    await tester.ensureVisible(find.byType(EditableText));
    await tester.tap(find.byType(EditableText));
    await h.settle();
    final r = brush(h).radius;
    expect(await press(h, _smaller), isFalse);
    expect(await press(h, LogicalKeyboardKey.digit8, held: [_ctrl, _altRight], character: '['), isFalse);
    expect(brush(h).radius, r);
    await h.settle();
  });
}
