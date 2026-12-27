// The stylus mode switch: persistence, settings page and the notice at the first use of a pen
// (StylusModeGuard).
//
// - Using the switch stores its state and that the notice was shown, and both are read back the
//   same. A change made before they are read is not overwritten by the old value.
// - The switch in the Editing section of the settings page.
// - The first pen event (hover or down) shows the notice once, turns the mode on and records it.
//   Later ones do not. Fingers and the mouse do not count.
// - When the user has used the switch before, or the preferences say that the notice was shown,
//   there is no notice and the mode does not turn on by itself.
// - The switch takes effect at the next pointer down. A stroke in progress (by finger, or the first
//   one by pen) finishes the way it started.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/input/stroke_gestures.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/app/stylus_mode_guard.dart';
import 'package:e4pix/widgets/settings/editing_tiles.dart';

final _notice = find.byKey(const ValueKey('stylusModeOnNotice'));

/// Preferences and the notice use microtasks, so pump several times.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump();
  }
}

/// The structure at the root (main.dart): MaterialApp → StylusModeGuard → page. An area of the page
/// paints with [StrokeInputRegion] whose penOnly follows the switch, like the overlays of the local
/// brush and the retouch tools.
Widget _app(ProviderContainer c, List<String> log) {
  return UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: StylusModeGuard(
        child: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => StrokeInputRegion(
              behavior: HitTestBehavior.opaque,
              penOnly: ref.watch(stylusModeProvider.select((s) => s.enabled)),
              onStart: (e) => log.add('start ${e.kind.name}'),
              onPoint: (_) => log.add('point'),
              onConfirmed: () => log.add('confirmed'),
              onEnd: (_, {required tap}) => log.add('end'),
              onGiveUp: () => log.add('giveUp'),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('① 拨开关：开关和「已经提示过」都写进偏好，重新读回来一样', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final n = c.read(stylusModeProvider.notifier);
    await n.loaded;
    expect(c.read(stylusModeProvider), const StylusModeState(), reason: '默认关、没提示过');
    await n.set(true);
    final p = await SharedPreferences.getInstance();
    expect(p.getBool('stylus_mode'), isTrue);
    expect(p.getBool('stylus_mode_prompted'), isTrue);

    final c2 = ProviderContainer();
    addTearDown(c2.dispose);
    await c2.read(stylusModeProvider.notifier).loaded;
    expect(c2.read(stylusModeProvider), const StylusModeState(enabled: true, prompted: true));
    await c2.read(stylusModeProvider.notifier).set(false);

    final c3 = ProviderContainer();
    addTearDown(c3.dispose);
    await c3.read(stylusModeProvider.notifier).loaded;
    expect(c3.read(stylusModeProvider), const StylusModeState(enabled: false, prompted: true));
  });

  test('① 补：偏好还没读回来时拨了开关，读回来的旧值不盖上去', () async {
    SharedPreferences.setMockInitialValues({'stylus_mode': true, 'stylus_mode_prompted': true});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final n = c.read(stylusModeProvider.notifier);
    final saving = n.set(false);
    await n.loaded;
    await saving;
    expect(c.read(stylusModeProvider), const StylusModeState(enabled: false, prompted: true));
  });

  testWidgets('② 设置页「编辑」一节：触控笔模式的开关，拨一下就改、写进偏好', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: SingleChildScrollView(child: EditingTiles()))),
      ),
    );
    await _settle(tester);
    final tile = find.byKey(const ValueKey('settingsStylusMode'));
    expect(tile, findsOneWidget);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    await tester.tap(tile);
    await _settle(tester);
    expect(c.read(stylusModeProvider), const StylusModeState(enabled: true, prompted: true));
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    expect((await SharedPreferences.getInstance()).getBool('stylus_mode'), isTrue);
    await tester.tap(tile);
    await _settle(tester);
    expect(c.read(stylusModeProvider), const StylusModeState(enabled: false, prompted: true));
    expect((await SharedPreferences.getInstance()).getBool('stylus_mode'), isFalse);
  });

  testWidgets('③ 第一次收到笔的悬停：提示一次，开关打开，记下已经提示过；之后的笔事件不再提示', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final log = <String>[];
    await tester.pumpWidget(_app(c, log));
    await _settle(tester);
    // Finger and mouse events do not count.
    final finger = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch);
    await finger.up();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(50, 50));
    await mouse.moveTo(const Offset(60, 60));
    await _settle(tester);
    expect(_notice, findsNothing);
    expect(c.read(stylusModeProvider).enabled, isFalse);

    final pen = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 7);
    await pen.addPointer(location: const Offset(200, 200));
    await pen.moveTo(const Offset(210, 205));
    await _settle(tester);
    expect(_notice, findsOneWidget);
    expect(c.read(stylusModeProvider), const StylusModeState(enabled: true, prompted: true));
    final p = await SharedPreferences.getInstance();
    expect(p.getBool('stylus_mode'), isTrue);
    expect(p.getBool('stylus_mode_prompted'), isTrue);

    // A pen used after the notice is gone shows nothing more (its timer starts after the entrance
    // animation).
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(_notice, findsNothing);
    await pen.moveTo(const Offset(220, 210));
    await pen.down(const Offset(220, 210));
    await pen.up();
    await _settle(tester);
    expect(_notice, findsNothing);
    // A pen used after the user turned the mode off shows nothing, and the switch does not turn
    // back on.
    await c.read(stylusModeProvider.notifier).set(false);
    await pen.moveTo(const Offset(230, 215));
    await _settle(tester);
    expect(_notice, findsNothing);
    expect(c.read(stylusModeProvider).enabled, isFalse);
    await pen.removePointer();
    await mouse.removePointer();
  });

  testWidgets('③ 补：第一次是笔落下（没有悬停）也一样；橡皮端按笔算', (tester) async {
    for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
      SharedPreferences.setMockInitialValues({});
      final c = ProviderContainer();
      final log = <String>[];
      await tester.pumpWidget(_app(c, log));
      await _settle(tester);
      final pen = await tester.startGesture(const Offset(200, 200), kind: kind);
      await _settle(tester);
      expect(_notice, findsOneWidget, reason: '$kind');
      expect(c.read(stylusModeProvider).enabled, isTrue);
      await pen.up();
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    }
  });

  testWidgets('④ 用户在这之前拨过开关（开或关）：第一次用笔不提示、不自动改开关', (tester) async {
    for (final before in [false, true]) {
      SharedPreferences.setMockInitialValues({});
      final c = ProviderContainer();
      final log = <String>[];
      await tester.pumpWidget(_app(c, log));
      await _settle(tester);
      await c.read(stylusModeProvider.notifier).set(before);
      final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
      await pen.addPointer(location: const Offset(200, 200));
      await pen.moveTo(const Offset(210, 205));
      await _settle(tester);
      expect(_notice, findsNothing, reason: '拨过开关（$before）');
      expect(c.read(stylusModeProvider).enabled, before);
      await pen.removePointer();
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    }
  });

  testWidgets('④ 补：偏好里已经提示过（上一次运行）：不提示；偏好读回来之前来的笔事件也按读回来的判断', (tester) async {
    SharedPreferences.setMockInitialValues({'stylus_mode': false, 'stylus_mode_prompted': true});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final log = <String>[];
    await tester.pumpWidget(_app(c, log));
    // A pen event comes before the preferences are read.
    final pen = await tester.startGesture(const Offset(200, 200), kind: PointerDeviceKind.stylus);
    await _settle(tester);
    expect(_notice, findsNothing);
    expect(c.read(stylusModeProvider), const StylusModeState(enabled: false, prompted: true));
    await pen.up();
    await _settle(tester);
  });

  testWidgets('⑤ 开关在下一次落下时生效：手指正在画的一笔、笔的第一笔都照原来的路画完', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final log = <String>[];
    await tester.pumpWidget(_app(c, log));
    await _settle(tester);
    // The first pen event (hover) comes while a finger is painting a confirmed stroke.
    final finger = await tester.startGesture(const Offset(100, 300), kind: PointerDeviceKind.touch, pointer: 1);
    for (var i = 0; i < 12; i++) {
      await finger.moveBy(const Offset(4, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(log.where((e) => e == 'confirmed'), hasLength(1));
    final pen = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 2);
    await pen.addPointer(location: const Offset(400, 300));
    await pen.moveTo(const Offset(405, 300));
    await _settle(tester);
    expect(c.read(stylusModeProvider).enabled, isTrue);
    expect(_notice, findsOneWidget);
    // The stroke goes on until the release: one stroke, neither given up nor split.
    for (var i = 0; i < 6; i++) {
      await finger.moveBy(const Offset(4, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await finger.up();
    await tester.pump();
    expect(log.where((e) => e.startsWith('start')), ['start touch']);
    expect(log.where((e) => e == 'point'), hasLength(18));
    expect(log.last, 'end');
    expect(log, isNot(contains('giveUp')));
    // The next finger down does not paint.
    final n = log.length;
    final finger2 = await tester.startGesture(const Offset(100, 400), kind: PointerDeviceKind.touch, pointer: 3);
    await finger2.moveBy(const Offset(40, 0));
    await finger2.up();
    await tester.pump();
    expect(log.length, n, reason: '笔模式开了：手指不画');
    await pen.removePointer();
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());

    // The first pen stroke starts while the mode is still off: it paints at once and is finished
    // after the mode turns on.
    SharedPreferences.setMockInitialValues({});
    final c2 = ProviderContainer();
    addTearDown(c2.dispose);
    final log2 = <String>[];
    await tester.pumpWidget(_app(c2, log2));
    await _settle(tester);
    final pen2 = await tester.startGesture(const Offset(200, 200), kind: PointerDeviceKind.stylus, pointer: 9);
    await _settle(tester);
    expect(c2.read(stylusModeProvider).enabled, isTrue);
    for (var i = 0; i < 5; i++) {
      await pen2.moveBy(const Offset(5, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await pen2.up();
    await tester.pump();
    expect(log2, ['start stylus', 'confirmed', 'point', 'point', 'point', 'point', 'point', 'end']);
    await tester.pump(const Duration(seconds: 10));
  });
}
