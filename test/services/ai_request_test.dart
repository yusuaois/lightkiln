// What a request for a color suggestion contains for each provider, and which model it names.
import 'dart:convert';
import 'dart:typed_data';

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/services/ai/ai_color_service.dart';
import 'package:e4pix/services/ai/ai_providers.dart';
import 'package:e4pix/services/ai/ai_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const answer = '{"reasoning": "r", "mood": "m", "adjustments": {"exposure": 0.5}}';

  /// Asks provider [id] for a suggestion. Returns it with the request that was sent.
  Future<(AIColorSuggestion, Map<String, dynamic>)> ask(String id) async {
    SharedPreferences.setMockInitialValues({
      'ai_provider': id,
      'ai_key_$id': 'k',
      'ai_model_$id': 'some-model',
      'ai_endpoint_$id': 'https://example.com/$id',
    });
    late Map<String, dynamic> body;
    final suggestion = await http.runWithClient(
      () => AIColorService.suggest(
        imageBytes: Uint8List.fromList([1, 2, 3]),
        currentParams: AdjustmentParams.neutral,
      ),
      () => MockClient((request) async {
        body = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode(
            AIProviderPreset.byId(id).protocol == AIProtocol.anthropic
                ? {
                    'content': [
                      {'type': 'thinking', 'thinking': '', 'signature': 's'},
                      {'type': 'text', 'text': answer},
                    ],
                  }
                : {
                    'choices': [
                      {
                        'message': {'content': answer},
                      },
                    ],
                  },
          ),
          200,
        );
      }),
    );
    return (suggestion, body);
  }

  test('each provider gets the model, the photo and an output limit under the name it reads', () async {
    for (final preset in AIProviderPreset.all) {
      final (suggestion, body) = await ask(preset.id);
      expect(suggestion.raw['exposure'], 0.5, reason: preset.id);
      expect(body['model'], 'some-model', reason: preset.id);
      final [{'content': List<dynamic> content}] = body['messages'] as List;
      expect(jsonEncode(content.first), contains(base64Encode([1, 2, 3])), reason: preset.id);
      expect(
        [for (final key in body.keys) if (key.startsWith('max_')) key],
        [preset.id == 'openai' ? 'max_completion_tokens' : 'max_tokens'],
        reason: preset.id,
      );
    }
  });

  test('a saved model that a provider has switched off gives way to the default, but not at a custom address', () async {
    SharedPreferences.setMockInitialValues({
      'ai_model_openai': 'gpt-4o',
      'ai_model_deepseek': 'deepseek-v4-pro',
      'ai_model_custom_openai': 'gpt-4o',
      'ai_model_anthropic': 'claude-next',
    });
    expect(await AISettings.getModel('openai'), AIProviderPreset.byId('openai').defaultModelId);
    expect(await AISettings.getModel('deepseek'), AIProviderPreset.byId('deepseek').defaultModelId);
    expect(await AISettings.getModel('custom_openai'), 'gpt-4o');
    expect(await AISettings.getModel('anthropic'), 'claude-next');
  });

  test('the default model is not saved, so a later version can change it', () async {
    SharedPreferences.setMockInitialValues({'ai_model_openai': 'gpt-6-luna'});
    await AISettings.setModel('openai', AIProviderPreset.byId('openai').defaultModelId);
    expect((await SharedPreferences.getInstance()).getString('ai_model_openai'), isNull);
  });

  test('every default is in its list, and no replaced model is', () {
    for (final preset in AIProviderPreset.all) {
      final ids = {for (final m in preset.preconfiguredModels) m.id};
      if (ids.isNotEmpty) expect(ids, contains(preset.defaultModelId));
      expect(ids.intersection(preset.replacedModels), isEmpty);
    }
  });
}
