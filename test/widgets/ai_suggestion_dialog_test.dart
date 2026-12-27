// AI 建议的对话框：窄的手机上三个按钮在同一行；「重新生成」是图标，名字还在
import 'dart:async';

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/services/ai/ai_color_service.dart';
import 'package:e4pix/widgets/ai/ai_suggestion_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/roboto.dart';
import '../helpers/translations.dart';

void main() {
  for (final (lang, regenerate, apply, request) in [
    ('zh-CN', '重新生成', '应用', '请求建议'),
    ('en-US', 'Regenerate', 'Apply', 'Request Suggestion'),
  ]) {
    testWidgets('$lang：三个按钮一行放得下，点图标回到填写要求', (tester) async {
      // Roboto 里没有汉字；测试字体的字都是方的，正好和汉字一样宽
      if (lang == 'en-US' && !await loadRoboto(tester)) return;
      final semantics = tester.ensureSemantics();
      loadTranslations(lang);
      await tester.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          home: AISuggestionDialog(
            currentParams: AdjustmentParams.neutral,
            renderPreviewToFile: () => Completer<String>().future,
            initialSuggestion: AIColorSuggestion(reasoning: 'x', mood: 'x', raw: const {'exposure': 0.35}),
          ),
        ),
      );
      final again = find.byTooltip(regenerate);
      expect(find.text(regenerate), findsNothing);
      expect(tester.getSemantics(again), isSemantics(tooltip: regenerate, isButton: true));
      final row = {
        for (final b in [find.byType(TextButton), again, find.byType(FilledButton)]) tester.getCenter(b).dy.round(),
      };
      expect(row, hasLength(1));
      expect(find.widgetWithText(FilledButton, apply), findsOneWidget);

      await tester.tap(again);
      await tester.pumpAndSettle();
      expect(again, findsNothing);
      expect(find.widgetWithText(FilledButton, request), findsOneWidget);
      semantics.dispose();
    });
  }
}
