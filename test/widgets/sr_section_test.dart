// 超分面板：开着超分就自己加载模型，照片本来就开着的也一样；没加载成时写出来，点「重试」再试
import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/services/sr/sr_service.dart';
import 'package:e4pix/widgets/develop/sections/sr/sr_section.dart';

import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  /// 面板要过几次模型；每次的结果由测试给
  late List<Completer<bool>> loads;
  late SrService sr;
  late ValueNotifier<AdjustmentParams> params;

  setUp(() {
    loads = [];
    sr = SrService.forTesting((_) {}, load: () => (loads..add(Completer())).last.future);
    params = ValueNotifier(AdjustmentParams.neutral);
  });

  Future<void> open(WidgetTester tester, {required bool enabled}) async {
    params.value = params.value.copyWith(srEnabled: enabled);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: params,
              builder: (_, p, _) => SrSection(params: p, service: sr, onChanged: (v) => params.value = v),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> answer(WidgetTester tester, bool ok) async {
    loads.last.complete(ok);
    await tester.pump();
    await tester.pump();
  }

  String status() => [
    for (final key in ['superResModelLoading', 'superResModelLoaded', 'superResModelFailed'])
      if (find.text(tr(key)).evaluate().isNotEmpty) key,
  ].join(' ');

  testWidgets('照片本来就开着超分：打开面板就加载', (tester) async {
    await open(tester, enabled: true);
    expect(status(), 'superResModelLoading');
    expect(loads, hasLength(1));
    await answer(tester, true);
    expect(status(), 'superResModelLoaded');
  });

  testWidgets('关着不加载；打开开关、换到一张开着的照片时加载，一共一次', (tester) async {
    await open(tester, enabled: false);
    expect(loads, isEmpty);
    await tester.tap(find.byType(Switch));
    await tester.pump();
    await tester.pump();
    expect(loads, hasLength(1));
    await answer(tester, true);
    params.value = params.value.copyWith(srEnabled: false);
    await tester.pump();
    params.value = params.value.copyWith(srEnabled: true);
    await tester.pump();
    expect(status(), 'superResModelLoaded');
    expect(loads, hasLength(1));
  });

  testWidgets('没加载成：写出来，点「重试」再加载', (tester) async {
    await open(tester, enabled: true);
    await answer(tester, false);
    expect(status(), 'superResModelFailed');
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump();
    expect(status(), 'superResModelLoading');
    expect(find.text('重试'), findsNothing);
    expect(loads, hasLength(2));
    await answer(tester, true);
    expect(status(), 'superResModelLoaded');
  });

  testWidgets('没加载成，再打开面板也会重试；加载到一半离开面板不出错', (tester) async {
    await open(tester, enabled: true);
    await answer(tester, false);
    await tester.pumpWidget(const SizedBox());
    await open(tester, enabled: true);
    expect(loads, hasLength(2));
    await tester.pumpWidget(const SizedBox());
    await answer(tester, true);
    expect(tester.takeException(), isNull);
    await open(tester, enabled: true);
    expect(status(), 'superResModelLoaded');
    expect(loads, hasLength(2));
  });
}
