// The hint of a luminance range: selecting the component shows a sentence above the three presets,
// translated into Chinese and English.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';

const _key = 'localComponentLumRangeHint';

void main() {
  test('both translations have the hint', () {
    for (final f in ['assets/translations/zh-CN.json', 'assets/translations/en-US.json']) {
      final map = jsonDecode(File(f).readAsStringSync()) as Map<String, dynamic>;
      expect((map[_key] as String?)?.trim(), isNotEmpty, reason: f);
    }
  });

  testWidgets('the hint is shown for a selected luminance range and not for other components', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    const lum = LuminanceRangeComponent(id: NodeId('c_lum'), curve: LumPresetCurve(LumPreset.midtones));
    const brush = BrushComponent(id: NodeId('c_brush'));
    final local = LocalAdjustment(
      id: const NodeId('l_a'),
      components: const [brush, lum],
      effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
    );
    Future<void> pumpWith(NodeId component) async {
      c.read(selectedComponentIdProvider.notifier).set(component);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: LocalMaskControls(local: local, readOnly: false)),
            ),
          ),
        ),
      );
    }

    await pumpWith(lum.id);
    // Without loaded translations tr() returns the key.
    expect(find.text(_key), findsOneWidget);
    await pumpWith(brush.id);
    expect(find.text(_key), findsNothing);
    await tester.pump(const Duration(seconds: 1));
  });
}
