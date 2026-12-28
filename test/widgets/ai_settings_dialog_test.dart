// The AI settings: "Suggest automatically while tethering" takes effect at once wherever it is
// switched, the chosen model is the one that is used, and nothing is saved without "Save". The
// provider is asked for its models only when the user presses the button.
import 'dart:async';
import 'dart:convert';

import 'package:lightkiln/services/ai/ai_providers.dart';
import 'package:lightkiln/services/ai/ai_settings.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/ai/ai_model_dialog.dart';
import 'package:lightkiln/widgets/ai/ai_settings_dialog.dart';
import 'package:lightkiln/widgets/settings/ai_tiles.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

/// Stands in for every provider and answers with [answer]. Keeps the requests.
class _Provider extends http.BaseClient {
  _Provider(this.answer);

  /// The models of a list.
  _Provider.listing(List<String> ids)
    : this(() => http.Response(jsonEncode({'data': [for (final id in ids) {'id': id}]}), 200));

  FutureOr<http.Response> Function() answer;
  final requests = <http.BaseRequest>[];
  bool aborted = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requests.add(request);
    final sent = Completer<http.StreamedResponse>();
    if (request case http.Abortable(:final abortTrigger?)) {
      abortTrigger.whenComplete(() {
        if (sent.isCompleted) return;
        aborted = true;
        sent.completeError(http.RequestAbortedException());
      });
    }
    Future.sync(answer).then((r) {
      if (!sent.isCompleted) sent.complete(http.StreamedResponse(Stream.value(r.bodyBytes), r.statusCode));
    }, onError: sent.completeError);
    return sent.future;
  }
}

void main() {
  late ProviderContainer c;

  /// With automatic suggestions on, opens the dialog from the settings page and unchecks them.
  Future<void> switchOff(WidgetTester tester) async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'ai_auto_tether': true});
    c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(aiAutoNotifierProvider, (_, _) {});
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: AISettingsLink())),
      ),
    );
    await tester.pumpAndSettle();
    expect(c.read(aiAutoNotifierProvider).enabled, isTrue);
    await tester.tap(find.byType(AISettingsLink));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(Checkbox));
    await tester.tap(find.byType(Checkbox));
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
  }

  testWidgets('switched off in the settings and saved: no more suggestions at once, and still off at the next start', (tester) async {
    await switchOff(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.read(aiAutoNotifierProvider).enabled, isFalse);
    expect(await AISettings.getAutoAI(), isFalse);
  });

  testWidgets('cancel: nothing changes', (tester) async {
    await switchOff(tester);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.read(aiAutoNotifierProvider).enabled, isTrue);
    expect(await AISettings.getAutoAI(), isTrue);
  });

  /// Opens the dialog with [saved] in the settings file, chooses [label] as the model, types [name]
  /// if there is one, and saves.
  Future<void> choose(WidgetTester tester, Map<String, Object> saved, String label, [String? name]) async {
    loadTranslations('en-US');
    SharedPreferences.setMockInitialValues(saved);
    await tester.pumpWidget(
      const ProviderScope(child: MaterialApp(home: Scaffold(body: AISettingsDialog()))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<String>).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
    if (name != null) await tester.enterText(find.byType(TextField).last, name);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
  }

  testWidgets('a model picked from the list is the one that is used, for every provider', (tester) async {
    for (final preset in AIProviderPreset.all) {
      for (final model in preset.preconfiguredModels) {
        await tester.pumpWidget(const SizedBox());
        await choose(tester, {'ai_provider': preset.id, 'ai_model_${preset.id}': 'some-model'}, model.label);
        expect(await AISettings.getModel(), model.id, reason: preset.id);
      }
    }
  });

  test('the names of the providers and where to get a key are in the language of the interface', () {
    for (final (language, expected) in [
      ('en-US', ['Google Gemini', 'Qwen', 'Kimi', 'Zhipu GLM', 'Custom (OpenAI-Compatible)']),
      ('zh-CN', ['Google Gemini', '通义千问', 'Kimi', '智谱 GLM', '自定义（兼容 OpenAI）']),
    ]) {
      loadTranslations(language);
      expect([
        for (final id in ['gemini', 'qwen', 'kimi', 'zhipu', 'custom_openai']) AIProviderPreset.byId(id).displayName,
      ], expected);
      for (final preset in AIProviderPreset.all) {
        expect(tr(preset.apiKeyOriginTrKey!), isNot(preset.apiKeyOriginTrKey));
      }
    }
  });

  testWidgets('a typed model name is used, and shown again the next time', (tester) async {
    await choose(tester, {}, 'Custom…', 'claude-next');
    expect(await AISettings.getModel('anthropic'), 'claude-next');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      const ProviderScope(child: MaterialApp(home: Scaffold(body: AISettingsDialog()))),
    );
    await tester.pumpAndSettle();
    expect(find.widgetWithText(DropdownButtonFormField<String>, 'claude-next'), findsOneWidget);
    // It can be changed.
    await tester.tap(find.byType(DropdownButtonFormField<String>).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom…').last);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'claude-next'), findsOneWidget);
  });

  /// Opens the dialog in English with [saved] in the settings file.
  Future<void> open(WidgetTester tester, Map<String, Object> saved) async {
    loadTranslations('en-US');
    SharedPreferences.setMockInitialValues(saved);
    await tester.pumpWidget(
      const ProviderScope(child: MaterialApp(home: Scaffold(body: AISettingsDialog()))),
    );
    await tester.pumpAndSettle();
  }

  /// Chooses [option] in the [list] of the dialog, 0 for the providers and 1 for the models.
  Future<void> pick(WidgetTester tester, int list, String option) async {
    await tester.tap(find.byType(DropdownButtonFormField<String>).at(list));
    await tester.pumpAndSettle();
    await tester.tap(find.text(option).last);
    await tester.pumpAndSettle();
  }

  testWidgets('a model name that is emptied is the saved one again after a look at another provider', (tester) async {
    await open(tester, {'ai_provider': 'anthropic', 'ai_model_anthropic': 'claude-next'});
    await pick(tester, 1, 'Custom…');
    await tester.enterText(find.byType(TextField).last, '');
    await pick(tester, 0, AIProviderPreset.byId('openai').displayName);
    await pick(tester, 0, AIProviderPreset.byId('anthropic').displayName);
    expect(find.widgetWithText(DropdownButtonFormField<String>, 'claude-next'), findsOneWidget);
  });

  for (final (button, keys) in [
    ('Cancel', ['old', null]),
    ('Save', ['new', 'other']),
  ]) {
    testWidgets('keys typed for two providers stay while the other one is shown, and "$button" leaves $keys', (tester) async {
      await open(tester, {'ai_key_anthropic': 'old'});
      await tester.enterText(find.byType(TextField).last, 'new');
      await pick(tester, 0, AIProviderPreset.byId('openai').displayName);
      await tester.enterText(find.byType(TextField).last, 'other');
      await pick(tester, 0, AIProviderPreset.byId('anthropic').displayName);
      expect(find.widgetWithText(TextField, 'new'), findsOneWidget);
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
      final saved = await SharedPreferences.getInstance();
      expect([saved.getString('ai_key_anthropic'), saved.getString('ai_key_openai')], keys);
      expect(saved.getString('ai_provider'), button == 'Save' ? 'anthropic' : null);
    });
  }

  group('Get Model List', () {
    final button = find.widgetWithText(OutlinedButton, 'Get Model List');
    final model = find.byType(DropdownButtonFormField<String>).last;

    /// Opens the settings with [saved] in the settings file and [provider] on the other end, and runs [act].
    Future<void> settings(
      WidgetTester tester,
      _Provider provider,
      Map<String, Object> saved,
      Future<void> Function() act,
    ) async {
      loadTranslations('en-US');
      SharedPreferences.setMockInitialValues(saved);
      await http.runWithClient(() async {
        await tester.pumpWidget(
          const ProviderScope(child: MaterialApp(home: Scaffold(body: AISettingsDialog()))),
        );
        await tester.pumpAndSettle();
        await act();
      }, () => provider);
    }

    Future<void> press(WidgetTester tester, Finder at) async {
      await tester.tap(at);
      await tester.pumpAndSettle();
    }

    testWidgets('it needs a key, and a custom provider also an address', (tester) async {
      final provider = _Provider.listing(['m']);
      bool enabled() => tester.widget<OutlinedButton>(button).enabled;

      await settings(tester, provider, {}, () async {
        expect(enabled(), isFalse);
        await tester.enterText(find.byType(TextField), 'k');
        await tester.pump();
        expect(enabled(), isTrue);
      });
      await tester.pumpWidget(const SizedBox());
      await settings(tester, provider, {'ai_provider': 'custom_openai', 'ai_key_custom_openai': 'k'}, () async {
        for (final (address, expected) in [('', false), ('a.com', false), ('https://a.com/v1', true)]) {
          await tester.enterText(find.byType(TextField).first, address);
          await tester.pump();
          expect(enabled(), expected, reason: address);
        }
      });
      // Nothing was sent by opening the settings or typing.
      expect(provider.requests, isEmpty);
    });

    testWidgets('the model that is picked is used after Save, and the key can be one that is not saved yet', (tester) async {
      final provider = _Provider.listing(['gpt-next', 'gpt-6.2-sol']);
      await settings(tester, provider, {'ai_provider': 'openai', 'ai_key_openai': 'old'}, () async {
        await tester.enterText(find.byType(TextField), 'new');
        await tester.pump();
        await press(tester, button);
        expect(provider.requests.single.headers['Authorization'], 'Bearer new');
        // The current model is marked.
        expect(
          find.ancestor(of: find.byIcon(Icons.check), matching: find.widgetWithText(ListTile, 'gpt-6.2-sol')),
          findsOneWidget,
        );
        await press(tester, find.text('gpt-next'));
        expect(find.byType(AIModelDialog), findsNothing);
        expect(find.descendant(of: model, matching: find.text('gpt-next')), findsOneWidget);
        expect(await AISettings.getModel('openai'), 'gpt-6.2-sol');
        expect(await AISettings.getApiKey('openai'), 'old');

        await press(tester, find.text('Save'));
        expect(await AISettings.getModel('openai'), 'gpt-next');
        expect(await AISettings.getApiKey('openai'), 'new');
      });
    });

    testWidgets('a custom provider needs only its base URL and the key', (tester) async {
      final provider = _Provider.listing(['some-model', 'other-model']);
      await settings(tester, provider, {'ai_provider': 'custom_openai'}, () async {
        await tester.enterText(find.byType(TextField).at(0), 'https://a.com/v1');
        await tester.enterText(find.byType(TextField).at(1), 'k');
        await tester.pump();
        await press(tester, button);
        expect('${provider.requests.single.url}', 'https://a.com/v1/models');
        await press(tester, find.text('other-model'));
        expect(find.widgetWithText(TextField, 'other-model'), findsOneWidget);
        await press(tester, find.text('Save'));
        expect(await AISettings.getModel(), 'other-model');
      });
    });

    testWidgets('Cancel ends a request that waits, and changes nothing', (tester) async {
      final provider = _Provider(() => Completer<http.Response>().future);
      await settings(tester, provider, {'ai_key_anthropic': 'k'}, () async {
        await tester.tap(button);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        await press(tester, find.text('Cancel').last);
        expect(find.byType(AIModelDialog), findsNothing);
        expect(provider.aborted, isTrue);
        expect(find.descendant(of: model, matching: find.text('Claude Sonnet 5.6')), findsOneWidget);
      });
    });

    testWidgets('without a list, the reason is shown, Retry asks again, and the own models can be chosen', (tester) async {
      final provider = _Provider(() => throw http.ClientException('No route to host'));
      await settings(tester, provider, {'ai_key_anthropic': 'k'}, () async {
        await press(tester, button);
        expect(find.text("Can't connect to api.anthropic.com. Check your network."), findsOneWidget);
        provider.answer = () => http.Response('{"error": {"message": "invalid x-api-key"}}', 401);
        await press(tester, find.text('Retry'));
        expect(find.text('API error: invalid x-api-key'), findsOneWidget);
        expect(provider.requests, hasLength(2));
        await press(tester, find.text('Cancel').last);

        await press(tester, model);
        await press(tester, find.text('Claude Opus 5.6').last);
        await press(tester, find.text('Save'));
        expect(await AISettings.getModel('anthropic'), 'claude-opus-5-6');
      });
    });

    testWidgets('a long list can be searched by words of the name', (tester) async {
      final provider = _Provider(
        () => http.Response(
          jsonEncode({
            'data': [
              for (var i = 0; i < 300; i++) {'id': 'vendor/model-$i', 'name': 'Vendor: Model $i'},
              {'id': 'other/seer-9b', 'name': 'Other: Seer 9B'},
            ],
          }),
          200,
        ),
      );
      await settings(tester, provider, {'ai_provider': 'openrouter', 'ai_key_openrouter': 'k'}, () async {
        await press(tester, button);
        // Only the rows on the screen are built.
        expect(find.byType(ListTile).evaluate().length, lessThan(40));
        final search = find.descendant(of: find.byType(AIModelDialog), matching: find.byType(TextField));
        await tester.fling(find.byType(ListTile).at(3), const Offset(0, -400), 3000);
        await tester.pumpAndSettle();
        expect(find.text('Vendor: Model 0'), findsNothing);
        expect(search.hitTestable(), findsOneWidget);
        for (final (typed, expected) in [
          ('seer', ['Other: Seer 9B']),
          ('9B other', ['Other: Seer 9B']),
          ('vendor/model-299', ['Vendor: Model 299']),
          ('nothing', <String>[]),
        ]) {
          await tester.enterText(search, typed);
          await tester.pumpAndSettle();
          expect(
            [for (final row in tester.widgetList<ListTile>(find.byType(ListTile))) (row.title! as Text).data],
            expected,
            reason: typed,
          );
        }
        expect(find.text('No models found'), findsOneWidget);
      });
    });
  });
}
