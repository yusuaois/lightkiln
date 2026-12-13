// 触控笔模式的开关：持久化、设置页、第一次用笔的提示（StylusModeGuard）。
//   ① 拨开关写进偏好（开关、已经提示过），重新读回来一样；读回来之前拨过的不被旧值盖掉；
//   ② 设置页「编辑」一节的开关；
//   ③ 第一次收到笔的事件（悬停 / 落下）：提示一次、打开、记下已经提示过；之后不再提示；手指、鼠标不算；
//   ④ 用户在那之前拨过开关、或者偏好里已经提示过：不提示、不自动打开；
//   ⑤ 开关在下一次落下时生效：正在画的一笔（手指的、笔的第一笔）照原来的路画完。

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

/// 偏好的读写、提示的异步都走微任务：多 pump 几次
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump();
  }
}

/// 根上的结构（main.dart）：MaterialApp → StylusModeGuard → 页面。页面上一块用 [StrokeInputRegion] 画的地方，
/// penOnly 跟着开关走（局部画笔、修饰工具的 overlay 就是这样接的）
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
    // 手指、鼠标的事件不算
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

    // 提示条过去之后再用笔：不再提示（进场动画做完才开始计时）
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(_notice, findsNothing);
    await pen.moveTo(const Offset(220, 210));
    await pen.down(const Offset(220, 210));
    await pen.up();
    await _settle(tester);
    expect(_notice, findsNothing);
    // 用户关掉之后再用笔：不再提示，开关不自己变回去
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
    // 不等偏好读完就来笔事件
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
    // 手指在画（已经认定）时笔第一次出现（悬停）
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
    // 这一笔接着画到抬起：一笔，不放弃、不拆开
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
    // 下一次手指落下：不画
    final n = log.length;
    final finger2 = await tester.startGesture(const Offset(100, 400), kind: PointerDeviceKind.touch, pointer: 3);
    await finger2.moveBy(const Offset(40, 0));
    await finger2.up();
    await tester.pump();
    expect(log.length, n, reason: '笔模式开了：手指不画');
    await pen.removePointer();
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());

    // 笔的第一笔（笔模式还关着时落下）：落下即画，打开之后照样画完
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
