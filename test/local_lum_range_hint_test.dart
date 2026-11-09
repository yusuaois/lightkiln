// 「明亮度范围」组件的说明（5c 手测 B4）：选中这个组件时，三档预设上方有一句说明；中英文都有翻译。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_controls.dart';

const _key = 'localComponentLumRangeHint';

void main() {
  test('中英文翻译都有这句说明', () {
    for (final f in ['assets/translations/zh-CN.json', 'assets/translations/en-US.json']) {
      final map = jsonDecode(File(f).readAsStringSync()) as Map<String, dynamic>;
      expect((map[_key] as String?)?.trim(), isNotEmpty, reason: f);
    }
  });

  testWidgets('选中明亮度范围组件时显示说明；选中别的组件时不显示', (tester) async {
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
    // 没有加载翻译时 tr() 返回键名
    expect(find.text(_key), findsOneWidget);
    await pumpWith(brush.id);
    expect(find.text(_key), findsNothing);
    await tester.pump(const Duration(seconds: 1));
  });
}
