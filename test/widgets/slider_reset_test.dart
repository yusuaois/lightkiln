// The value of a slider. A double tap on it resets to the default, and does nothing where there is
// no default.
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/core/registry/local_params.dart';
import 'package:lightkiln/core/theme/neutral_slider.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/doc_v2_samples.dart';

void main() {
  /// Double-taps the value in [tile].
  Future<void> doubleTapValue(WidgetTester tester, Finder tile) async {
    final value = find.descendant(of: tile, matching: find.byType(Text)).last;
    await tester.tap(value);
    await tester.pump(kDoubleTapMinTime);
    await tester.tap(value);
    await tester.pump(kDoubleTapTimeout);
  }

  Finder tile(String label) => find.byWidgetPredicate((w) => w is DevelopSliderTile && w.label == label);

  /// Where the fill of the track starts (0 = far left).
  double fillFrom(WidgetTester tester, Finder tile) =>
      (tester.widget<SliderTheme>(find.descendant(of: tile, matching: find.byType(SliderTheme))).data.trackShape!
              as NeutralTrackShape)
          .neutral;

  testWidgets('general slider', (tester) async {
    for (final (min, max, reset, to, from) in const [
      (-5.0, 5.0, null, 0.0, 0.5),
      (0.0, 100.0, null, null, 0.0),
      (20.0, 200.0, null, null, 0.0),
      (0.0, 100.0, 0.0, 0.0, 0.0),
      (0.0, 100.0, 100.0, 100.0, 0.0),
      (2000.0, 12000.0, 5500.0, 5500.0, 0.35),
      (0.5, 3.0, 1.0, 1.0, 0.2),
    ]) {
      final why = '$min–$max, resetValue $reset';
      double? got;
      final start = min + (max - min) / 2;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: DevelopSliderTile(
                label: 'x',
                value: start,
                min: min,
                max: max,
                resetValue: reset,
                onChanged: (v) => got = v,
              ),
            ),
          ),
        ),
      );
      expect(fillFrom(tester, tile('x')), closeTo(from, 1e-9), reason: why);
      await doubleTapValue(tester, tile('x'));
      expect(got, to, reason: why);
    }
  });

  testWidgets('values: only positive numbers of a two-sided slider have a "+", and a value that rounds to 0 has no sign', (tester) async {
    for (final (min, value, text) in const [
      (-5.0, 0.3, '+0.3'),
      (-5.0, -0.3, '-0.3'),
      (-5.0, 0.04, '0.0'),
      (-5.0, -0.04, '0.0'),
      (-5.0, -0.0, '0.0'),
      (0.0, 0.3, '0.3'),
    ]) {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: DevelopSliderTile(label: 'x', value: value, min: min, max: 5, fractionDigits: 1, onChanged: (_) {}),
            ),
          ),
        ),
      );
      expect(find.text(text), findsOneWidget, reason: '$value');
    }
  });

  testWidgets('the same for the values of local adjustments', (tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(selectedLocalIdProvider.notifier).set(const NodeId('a'));
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    const whole = LuminanceRangeComponent(id: NodeId('m'), op: MaskOp.add, curve: LumCustomCurve(lo: 0, hi: 1));
    for (final (exposure, temperature, texts) in const [
      (0.5, 300.0, ['+0.50', '+300']),
      (-0.5, -300.0, ['-0.50', '-300']),
      (0.0, 0.0, ['0.00', '0']),
      (-0.004, -0.0, ['0.00', '0']),
    ]) {
      final params = {'exposure': exposure, 'temperatureShift': temperature};
      h.c.read(documentProvider.notifier).apply((d) => d.copyWith(locals: [localOf('a', const [whole], params)]));
      await h.settle();
      for (final (key, text) in [('exposure', texts.first), ('temperatureShift', texts.last)]) {
        final slider = find.byWidgetPredicate((w) => w is MiniSlider && w.label == localParamDefByKey[key]!.labelKey);
        expect(find.descendant(of: slider, matching: find.text(text)), findsOneWidget, reason: '$key $params');
      }
    }
    await h.finish();
  });

  testWidgets('color temperature returns to 5500, exposure to 0', (tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(documentProvider.notifier).applyV1Global(
      (p) => p.copyWith(temperature: 8000, exposure: 2),
      labelKeys: const ['x'],
    );
    await h.settle();
    await doubleTapValue(tester, tile('exposure'));
    await h.settle();
    expect(h.c.read(documentProvider).doc!.develop.exposure, 0);

    h.c.read(developToolProvider.notifier).set(DevelopTool.color);
    await h.settle();
    await doubleTapValue(tester, tile('whiteBalance'));
    await h.settle();
    expect(h.c.read(documentProvider).doc!.v1Global.temperature, 5500);
  });

  testWidgets('LUT strength returns to 100%, and the fill starts at the left end', (tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(
        develop: d.develop.copyWith(lutNameA: 'a', lutIntensityA: 0.3, lutNameB: 'b', lutIntensityB: 0.6),
      ),
      labelKeys: const ['LUT'],
    );
    h.c.read(developToolProvider.notifier).set(DevelopTool.lut);
    await h.settle();
    expect(tile('intensity'), findsNWidgets(2));
    for (final slot in [0, 1]) {
      expect(fillFrom(tester, tile('intensity').at(slot)), 0);
      await doubleTapValue(tester, tile('intensity').at(slot));
    }
    await h.settle();
    final develop = h.c.read(documentProvider).doc!.develop;
    expect((develop.lutIntensityA, develop.lutIntensityB), (1.0, 1.0));
  });

  testWidgets('size and hardness of the retouch brushes: a double tap does nothing', (tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(developToolProvider.notifier).set(DevelopTool.spotRemove);
    await h.settle();
    RetouchBrush brush() => h.c.read(retouchToolProvider).brushOf(RetouchToolKind.clone);
    final before = brush();
    final sliders = find.byType(DevelopSliderTile);
    await doubleTapValue(tester, sliders.at(0));
    await doubleTapValue(tester, sliders.at(1));
    await h.settle();
    expect((brush().radius, brush().hardness), (before.radius, before.hardness));
  });
}
