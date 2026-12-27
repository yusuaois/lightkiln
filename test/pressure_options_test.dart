// Pressure options (settings of this device) and how they appear in the UI.
//
// - Mapping of a stroke: only pen strokes record options. With both switches off it is none. The
//   minimum of a switched off item is not recorded. Strokes that do not use flow, such as spot
//   heal, have only the size. γ = 1 is written as linear.
// - Sensitivity slider ↔ γ: 0 is linear, +0.5 is 0.5 (the default), the ends are 0.25 and 4.
// - Options are saved in the preferences and read back the same. Changes made before they are read
//   are not overwritten by old values. Bad values are clamped or replaced by defaults.
// - "Pen seen" is recorded at the first hover or pointer down of a pen in a run, whether or not the
//   stylus mode notice was shown. Fingers and the mouse do not count.
// - The notice at the first use of a pen says that the pressure options are in the brush settings.
// - Controls in the brush panel are hidden until a pen was seen. Sensitivity and the minimum of an
//   item appear only when it is on. Tools without flow lack the two flow items.
// - The panels of the local brush and of the retouch tools have the same controls and change the
//   same options.
// - The heal and spot heal panels have only the size group; clone and the history brush also have
//   flow.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/retouch/retouch_section.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/app/stylus_mode_guard.dart';
import 'package:e4pix/widgets/develop/sections/local/local_controls.dart';
import 'package:e4pix/widgets/develop/sections/local/pressure_controls.dart';

final _controls = find.byKey(const ValueKey('pressureControls'));
final _sizeSwitch = find.byKey(const ValueKey('pressureSize'));
final _flowSwitch = find.byKey(const ValueKey('pressureFlow'));
final _sensitivity = find.byKey(const ValueKey('pressureSensitivity'));
final _minSize = find.byKey(const ValueKey('pressureMinSize'));
final _minFlow = find.byKey(const ValueKey('pressureMinFlow'));

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump();
  }
}

Widget _panel(ProviderContainer c, Widget child) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    home: StylusModeGuard(
      child: Scaffold(body: SingleChildScrollView(child: child)),
    ),
  ),
);

/// Hovers a pen over the picture (first use of a pen).
Future<void> _penHover(WidgetTester tester) async {
  final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
  await pen.addPointer(location: const Offset(40, 40));
  await pen.moveTo(const Offset(44, 42));
  await _settle(tester);
  await pen.removePointer();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('① 一笔的映射', () {
    const off = PressureOptions();
    expect(off.mappingFor(pen: true), PressureMapping.none);
    expect(off.mappingFor(pen: false), PressureMapping.none);

    const both = PressureOptions(size: true, flow: true, gamma: 0.5, minSize: 0.3, minFlow: 0.15);
    expect(both.mappingFor(pen: false), PressureMapping.none, reason: '手指、鼠标的笔画不写选项');
    expect(
      both.mappingFor(pen: true),
      const PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.3, minFlow: 0.15),
    );
    expect(
      both.mappingFor(pen: true, allowFlow: false),
      const PressureMapping(size: true, curve: 'gamma:0.5', minSize: 0.3),
      reason: '不用流量的笔画：流量关着，最小流量不记',
    );
    expect(
      both.copyWith(size: false).mappingFor(pen: true),
      const PressureMapping(flow: true, curve: 'gamma:0.5', minFlow: 0.15),
      reason: '大小关着：最小大小留缺省',
    );
    expect(both.copyWith(size: false).mappingFor(pen: true, allowFlow: false), PressureMapping.none);
    expect(both.copyWith(gamma: 1).mappingFor(pen: true).curve, 'linear');
    // Defaults.
    expect((off.size, off.flow, off.gamma, off.minSize, off.minFlow), (false, false, 0.5, 0.2, 0.1));
  });

  test('② 灵敏度滑块 ↔ γ', () {
    expect(pressureGammaFromSlider(0), 1.0);
    expect(pressureGammaFromSlider(0.5), 0.5);
    expect(pressureGammaFromSlider(1), 0.25);
    expect(pressureGammaFromSlider(-1), 4.0);
    expect(pressureGammaFromSlider(7), 0.25);
    expect(pressureGammaToSlider(0.5), closeTo(0.5, 1e-12));
    expect(pressureGammaToSlider(kPressureGammaDefault), closeTo(0.5, 1e-12));
    for (var s = -1.0; s <= 1.0; s += 0.125) {
      expect(pressureGammaToSlider(pressureGammaFromSlider(s)), closeTo(s, 2e-3));
    }
    expect(pressureGammaToSlider(100), -1.0);
    expect(pressureGammaToSlider(0.001), 1.0);
  });

  test('③ 选项写进偏好，重新读回来一样；读回来之前改过的不被旧值盖掉；坏值钳住', () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final n = c.read(pressureOptionsProvider.notifier);
    await n.loaded;
    expect(c.read(pressureOptionsProvider), const PressureOptions());
    await n.setSize(true);
    await n.setGamma(0.354);
    await n.setMinSize(0.35);
    await n.setMinFlow(0.07);
    final p = await SharedPreferences.getInstance();
    expect(
      (p.getBool('pressure_size'), p.getBool('pressure_flow'), p.getDouble('pressure_gamma'), p.getDouble('pressure_min_size'),
          p.getDouble('pressure_min_flow')),
      (true, false, 0.354, 0.35, 0.07),
    );

    final again = ProviderContainer();
    addTearDown(again.dispose);
    await again.read(pressureOptionsProvider.notifier).loaded;
    expect(again.read(pressureOptionsProvider), const PressureOptions(size: true, gamma: 0.354, minSize: 0.35, minFlow: 0.07));

    // Changed before the preferences are read: the old values do not overwrite it.
    final early = ProviderContainer();
    addTearDown(early.dispose);
    final e = early.read(pressureOptionsProvider.notifier);
    final saving = e.setFlow(true);
    await e.loaded;
    await saving;
    expect(early.read(pressureOptionsProvider).flow, isTrue);
    expect(early.read(pressureOptionsProvider).size, isFalse);

    SharedPreferences.setMockInitialValues({
      'pressure_size': true,
      'pressure_gamma': -3.0,
      'pressure_min_size': 7.0,
      'pressure_min_flow': -1.0,
    });
    final bad = ProviderContainer();
    addTearDown(bad.dispose);
    await bad.read(pressureOptionsProvider.notifier).loaded;
    expect(bad.read(pressureOptionsProvider), const PressureOptions(size: true, gamma: 0.5, minSize: 1.0, minFlow: 0.0));
  });

  testWidgets('④「收到过笔」：第一次收到笔的事件时记；触控笔模式提示过的设备同样记；手指、鼠标不算', (tester) async {
    // Someone without a pen who used the stylus mode switch: the notice counts as shown, but no pen
    // was seen.
    SharedPreferences.setMockInitialValues({'stylus_mode': false, 'stylus_mode_prompted': true});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await tester.pumpWidget(_panel(c, const BrushStrokeSettings()));
    await _settle(tester);
    expect(c.read(penSeenProvider), isFalse);

    final finger = await tester.startGesture(const Offset(300, 300), kind: PointerDeviceKind.touch);
    await finger.up();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(300, 300));
    await mouse.moveTo(const Offset(310, 300));
    await mouse.removePointer();
    await _settle(tester);
    expect(c.read(penSeenProvider), isFalse, reason: '手指、鼠标不算');
    expect((await SharedPreferences.getInstance()).getBool('pen_seen'), isNull);

    await _penHover(tester);
    expect(c.read(penSeenProvider), isTrue);
    expect((await SharedPreferences.getInstance()).getBool('pen_seen'), isTrue);
    // A device with the notice already shown does not get it again, and the switch does not change
    // on its own.
    expect(find.byKey(const ValueKey('stylusModeOnNotice')), findsNothing);
    expect(c.read(stylusModeProvider).enabled, isFalse);

    // The next run reads that a pen was seen.
    final next = ProviderContainer();
    addTearDown(next.dispose);
    await next.read(penSeenProvider.notifier).loaded;
    expect(next.read(penSeenProvider), isTrue);
  });

  testWidgets('⑤ 第一次用笔的提示条带着「压感的选项在画笔设置里」', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await tester.pumpWidget(_panel(c, const BrushStrokeSettings()));
    await _settle(tester);
    await _penHover(tester);
    final notice = find.byKey(const ValueKey('stylusModeOnNotice'));
    expect(notice, findsOneWidget);
    expect(find.descendant(of: notice, matching: find.textContaining('stylusModeOnNotice')), findsOneWidget);
    expect(find.descendant(of: notice, matching: find.textContaining('stylusModePressureHint')), findsOneWidget);
    expect(c.read(penSeenProvider), isTrue);
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
  });

  testWidgets('⑥ 画笔面板里的控件：收到过笔才显示；开着哪一项才有灵敏度和它的最小值', (tester) async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await tester.pumpWidget(_panel(c, const BrushStrokeSettings()));
    await _settle(tester);
    expect(_controls, findsNothing, reason: '没收到过笔：不显示');
    expect(find.byType(PressureControls), findsOneWidget);

    await _penHover(tester);
    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(_controls, findsOneWidget);
    expect(_sizeSwitch, findsOneWidget);
    expect(_flowSwitch, findsOneWidget);
    expect(tester.widget<Switch>(_sizeSwitch).value, isFalse);
    expect(tester.widget<Switch>(_flowSwitch).value, isFalse);
    expect(_sensitivity, findsNothing, reason: '两个开关都关');
    expect(_minSize, findsNothing, reason: '两个开关都关');
    expect(_minFlow, findsNothing, reason: '两个开关都关');

    await tester.ensureVisible(_sizeSwitch);
    await tester.tap(_sizeSwitch);
    await _settle(tester);
    expect(c.read(pressureOptionsProvider).size, isTrue);
    expect(_sensitivity, findsOneWidget);
    expect(_minSize, findsOneWidget);
    expect(_minFlow, findsNothing);
    expect(find.descendant(of: _sensitivity, matching: find.text('+50')), findsOneWidget, reason: '默认 γ = 0.5');
    expect(find.descendant(of: _minSize, matching: find.text('20')), findsOneWidget);

    await tester.ensureVisible(_flowSwitch);
    await tester.tap(_flowSwitch);
    await _settle(tester);
    expect(c.read(pressureOptionsProvider).flow, isTrue);
    expect(_sensitivity, findsOneWidget);
    expect(_minSize, findsOneWidget);
    expect(_minFlow, findsOneWidget);
    expect(find.descendant(of: _minFlow, matching: find.text('10')), findsOneWidget);

    await tester.ensureVisible(_sizeSwitch);
    await tester.tap(_sizeSwitch);
    await _settle(tester);
    expect(_sensitivity, findsOneWidget);
    expect(_minSize, findsNothing);
    expect(_minFlow, findsOneWidget);
    expect((await SharedPreferences.getInstance()).getBool('pressure_flow'), isTrue);
  });

  testWidgets('⑥ 补：不用流量的工具没有流量那两项', (tester) async {
    SharedPreferences.setMockInitialValues({'pen_seen': true, 'pressure_size': true, 'pressure_flow': true});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await tester.pumpWidget(_panel(c, const PressureControls(flow: false)));
    await _settle(tester);
    expect(_controls, findsOneWidget, reason: '偏好里记着收到过笔：这次运行不用再碰一下笔');
    expect(_sizeSwitch, findsOneWidget);
    expect(_flowSwitch, findsNothing);
    expect(_sensitivity, findsOneWidget);
    expect(_minSize, findsOneWidget);
    expect(_minFlow, findsNothing);
  });

  testWidgets('⑦ 局部画笔的面板、修饰工具的面板都有这一组控件，改的是同一套选项', (tester) async {
    SharedPreferences.setMockInitialValues({'pen_seen': true});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final which = ValueNotifier<int>(0);
    addTearDown(which.dispose);
    await tester.pumpWidget(
      _panel(
        c,
        ValueListenableBuilder<int>(
          valueListenable: which,
          builder: (_, v, _) => switch (v) {
            0 => const BrushStrokeSettings(),
            1 => const RetouchSection(tool: RetouchToolKind.clone),
            _ => const RetouchSection(tool: RetouchToolKind.spotHeal),
          },
        ),
      ),
    );
    await _settle(tester);
    expect(_controls, findsOneWidget);
    await tester.ensureVisible(_flowSwitch);
    await tester.tap(_flowSwitch);
    await _settle(tester);

    which.value = 1;
    await _settle(tester);
    expect(_controls, findsOneWidget, reason: '仿制的面板');
    expect(tester.widget<Switch>(_flowSwitch).value, isTrue, reason: '同一套选项');
    expect(_minFlow, findsOneWidget);
    await tester.ensureVisible(_sizeSwitch);
    await tester.tap(_sizeSwitch);
    await _settle(tester);
    expect(c.read(pressureOptionsProvider), const PressureOptions(size: true, flow: true));

    which.value = 2;
    await _settle(tester);
    expect(_controls, findsOneWidget, reason: '污点修复的面板');
    expect(tester.widget<Switch>(_sizeSwitch).value, isTrue);
    expect(_flowSwitch, findsNothing, reason: '污点修复只用大小');
    expect(_minFlow, findsNothing, reason: '污点修复只用大小');
    expect(_sensitivity, findsOneWidget);
    expect(_minSize, findsOneWidget);
  });

  testWidgets('⑧ 修复、污点修复的面板只有大小那一组，仿制、历史画笔有流量', (tester) async {
    SharedPreferences.setMockInitialValues({'pen_seen': true, 'pressure_size': true, 'pressure_flow': true});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final which = ValueNotifier<RetouchToolKind>(RetouchToolKind.heal);
    addTearDown(which.dispose);
    await tester.pumpWidget(
      _panel(
        c,
        ValueListenableBuilder<RetouchToolKind>(
          valueListenable: which,
          builder: (_, t, _) => RetouchSection(key: ValueKey(t), tool: t),
        ),
      ),
    );
    for (final t in [RetouchToolKind.heal, RetouchToolKind.spotHeal, RetouchToolKind.clone, RetouchToolKind.history]) {
      which.value = t;
      await _settle(tester);
      final flow = t == RetouchToolKind.clone || t == RetouchToolKind.history;
      expect(_controls, findsOneWidget, reason: t.name);
      expect(_sizeSwitch, findsOneWidget, reason: t.name);
      expect(_sensitivity, findsOneWidget, reason: t.name);
      expect(_minSize, findsOneWidget, reason: t.name);
      expect(_flowSwitch, flow ? findsOneWidget : findsNothing, reason: t.name);
      expect(_minFlow, flow ? findsOneWidget : findsNothing, reason: t.name);
    }
  });
}
