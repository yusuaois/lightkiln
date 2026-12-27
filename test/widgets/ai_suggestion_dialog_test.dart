// The AI suggestion dialog: on a narrow phone all three buttons are on one line, and "Regenerate"
// is an icon that keeps its name.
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
    testWidgets('$lang: the three buttons fit on one line, and tapping the icon goes back to the request', (tester) async {
      // Roboto has no Chinese characters. All glyphs of the test font are square, which matches
      // their width.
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
