// The AI suggestion dialog: on a narrow phone all three buttons are on one line, and "Regenerate"
// is an icon that keeps its name. It lists every change, and it can be closed while it waits.
import 'dart:async';
import 'dart:io';

import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/local_params.dart';
import 'package:lightkiln/core/models/mask_shape.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/services/ai/ai_color_service.dart';
import 'package:lightkiln/widgets/ai/ai_suggestion_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/roboto.dart';
import '../helpers/translations.dart';

/// Never answers, and records when its request is aborted.
class _Waiting extends http.BaseClient {
  int requests = 0;
  bool aborted = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requests++;
    if (request case http.Abortable(:final abortTrigger?)) abortTrigger.whenComplete(() => aborted = true);
    return Completer<http.StreamedResponse>().future;
  }
}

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

  testWidgets('local adjustments are listed by their reason', (tester) async {
    loadTranslations('en-US');
    const mask = LinearGradientMask.defaultTopToBottom;
    await tester.pumpWidget(
      MaterialApp(
        home: AISuggestionDialog(
          currentParams: AdjustmentParams.neutral,
          renderPreviewToFile: () => Completer<String>().future,
          initialSuggestion: AIColorSuggestion(
            reasoning: '',
            mood: '',
            raw: const {},
            localSuggestions: [
              AILocalSuggestion(mask: mask, params: LocalParams.neutral, reason: 'Darken the sky'),
              AILocalSuggestion(mask: mask, params: LocalParams.neutral, reason: ''),
            ],
          ),
        ),
      ),
    );
    expect(find.text('Darken the sky'), findsOneWidget);
    expect(find.text('AI Suggestion 2'), findsOneWidget);
    expect(find.text('AI suggests no changes'), findsNothing);
  });

  testWidgets('Cancel closes the dialog while it waits, and nothing is sent afterwards', (tester) async {
    loadTranslations('en-US');
    SharedPreferences.setMockInitialValues({'ai_key_anthropic': 'k'});
    late final Completer<String> photo;
    var requests = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => AISuggestionDialog(
                currentParams: AdjustmentParams.neutral,
                renderPreviewToFile: () => photo.future,
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.runAsync(
      () => http.runWithClient(
        () async {
          photo = Completer();
          await tester.tap(find.text('Request Suggestion'));
          await tester.pump();
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          await tester.tap(find.text('Cancel'));
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          expect(find.byType(AISuggestionDialog), findsNothing);

          final dir = Directory.systemTemp.createTempSync('lightkiln_ai');
          addTearDown(() => dir.deleteSync(recursive: true));
          final file = File('${dir.path}/photo.jpg')..writeAsBytesSync([1, 2, 3]);
          photo.complete(file.path);
          while (file.existsSync()) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        },
        () => MockClient((_) async {
          requests++;
          return http.Response('{}', 500);
        }),
      ),
    );
    expect(requests, 0);
  });

  testWidgets('Cancel while the provider is thinking ends the request', (tester) async {
    loadTranslations('en-US');
    SharedPreferences.setMockInitialValues({'ai_key_anthropic': 'k'});
    final dir = Directory.systemTemp.createTempSync('lightkiln_ai');
    addTearDown(() => dir.deleteSync(recursive: true));
    final client = _Waiting();
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => AISuggestionDialog(
                currentParams: AdjustmentParams.neutral,
                renderPreviewToFile: () async => (File('${dir.path}/photo.jpg')..writeAsBytesSync([1, 2, 3])).path,
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.runAsync(
      () => http.runWithClient(() async {
        await tester.tap(find.text('Request Suggestion'));
        await tester.pump();
        while (client.requests == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(client.aborted, isFalse);
        await tester.tap(find.text('Cancel'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(AISuggestionDialog), findsNothing);
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }, () => client),
    );
    expect(client.aborted, isTrue);
  });
}
