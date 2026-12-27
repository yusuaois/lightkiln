// Super-resolution panel: it loads the model itself when super-resolution is on, also for a photo
// that already had it on. When loading fails, it says so and has a button to try again.
import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/services/sr/sr_service.dart';
import 'package:lightkiln/widgets/develop/sections/sr/sr_section.dart';

import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  /// How often the panel asked for the model. The test supplies each result.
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
              builder: (_, p, _) => SrSection(params: p, service: sr, onChanged: (edit) => params.value = edit(params.value)),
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

  testWidgets('photo that already has super-resolution on: opening the panel loads the model', (tester) async {
    await open(tester, enabled: true);
    expect(status(), 'superResModelLoading');
    expect(loads, hasLength(1));
    await answer(tester, true);
    expect(status(), 'superResModelLoaded');
  });

  testWidgets('off does not load; switching it on or changing to a photo with it on loads, once in total', (tester) async {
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

  testWidgets('loading failed: says so, and the retry button loads again', (tester) async {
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

  testWidgets('loading failed: opening the panel again retries too; leaving the panel while it loads causes no error', (tester) async {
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
