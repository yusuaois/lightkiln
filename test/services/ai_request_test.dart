// What a request for a color suggestion contains for each provider, which model it names, and what
// is read from the answer.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/services/ai/ai_api.dart';
import 'package:lightkiln/services/ai/ai_color_service.dart';
import 'package:lightkiln/services/ai/ai_providers.dart';
import 'package:lightkiln/services/ai/ai_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/log_lines.dart';
import '../helpers/translations.dart';

void main() {
  const answer = '{"reasoning": "r", "mood": "m", "adjustments": {"exposure": 0.5}}';

  /// Where the last request of [ask] went.
  late Uri address;

  /// Asks provider [id] for a suggestion and answers with [text], or not at all. Returns the
  /// suggestion with the request that was sent.
  Future<(AIColorSuggestion, Map<String, dynamic>)> ask(
    String id, {
    String? text = answer,
    String endpoint = 'https://example.com/v1',
  }) async {
    SharedPreferences.setMockInitialValues({
      'ai_provider': id,
      'ai_key_$id': 'k',
      'ai_model_$id': 'some-model',
      'ai_endpoint_$id': endpoint,
    });
    late Map<String, dynamic> body;
    final suggestion = await http.runWithClient(
      () => AIColorService.suggest(
        imageBytes: Uint8List.fromList([1, 2, 3]),
        currentParams: AdjustmentParams.neutral,
      ),
      () => MockClient((request) async {
        address = request.url;
        body = jsonDecode(request.body) as Map<String, dynamic>;
        if (text == null) throw http.ClientException('No route to host', request.url);
        return http.Response(
          jsonEncode(
            AIProviderPreset.byId(id).protocol == AIProtocol.anthropic
                ? {
                    'content': [
                      {'type': 'thinking', 'thinking': '', 'signature': 's'},
                      {'type': 'text', 'text': text},
                    ],
                  }
                : {
                    'choices': [
                      {
                        'message': {'content': text},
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
        [{'openai', 'qwen', 'kimi'}.contains(preset.id) ? 'max_completion_tokens' : 'max_tokens'],
        reason: preset.id,
      );
    }
  });

  /// Sends a request to provider [id], which gives the [answers] in turn. Returns the bodies that it got, without the
  /// message, and the error if there was one.
  Future<(List<Map<String, dynamic>>, Object?)> sent(String id, List<http.Response> answers) async {
    SharedPreferences.setMockInitialValues({
      'ai_provider': id,
      'ai_key_$id': 'k',
      'ai_model_$id': 'some-model',
      'ai_endpoint_$id': 'https://a.com/v1',
    });
    final bodies = <Map<String, dynamic>>[];
    Object? error;
    await http.runWithClient(
      () => AIColorService.suggest(
        imageBytes: Uint8List(3),
        currentParams: AdjustmentParams.neutral,
      ).then<void>((_) {}, onError: (Object e) => error = e),
      () => MockClient((request) async {
        bodies.add((jsonDecode(request.body) as Map<String, dynamic>)..remove('messages'));
        return answers[bodies.length - 1];
      }),
    );
    return (bodies, error);
  }

  http.Response refused(int status, String message) =>
      http.Response(jsonEncode({'error': {'message': message}}), status);

  test('when a model rejects the request, it is sent again with only the fields that it must have', () async {
    loadTranslations('en-US');
    for (final (id, first, second) in [
      ('anthropic', {'max_tokens': 16000, 'output_config': {'effort': 'low'}}, {'max_tokens': 16000}),
      ('openai', {'max_completion_tokens': 16000, 'reasoning_effort': 'low'}, {'max_completion_tokens': 16000}),
      ('gemini', {'max_tokens': 16000, 'reasoning_effort': 'low'}, <String, Object>{}),
      ('deepseek', {'max_tokens': 4096, 'thinking': {'type': 'disabled'}}, {'max_tokens': 4096}),
      ('qwen', {'max_completion_tokens': 16000, 'enable_thinking': false}, <String, Object>{}),
      ('kimi', {'max_completion_tokens': 16000, 'reasoning_effort': 'low'}, <String, Object>{}),
      ('zhipu', {'max_tokens': 16000, 'reasoning_effort': 'low'}, <String, Object>{}),
      ('openrouter', {'max_tokens': 16000, 'reasoning': {'effort': 'low'}}, {'max_tokens': 16000}),
      ('custom_openai', {'max_tokens': 16000}, <String, Object>{}),
      ('custom_anthropic', {'max_tokens': 16000}, {'max_tokens': 4096}),
    ]) {
      final ok = AIProviderPreset.byId(id).protocol == AIProtocol.anthropic
          ? {'content': [{'type': 'text', 'text': answer}]}
          : {'choices': [{'message': {'content': answer}}]};
      for (final status in [400, 422]) {
        final (bodies, error) = await sent(id, [refused(status, 'unknown field'), http.Response(jsonEncode(ok), 200)]);
        expect(bodies, [
          {'model': 'some-model', ...first},
          {'model': 'some-model', ...second},
        ], reason: id);
        expect(error, isNull, reason: id);
      }
    }

    // The second message tells more about the model than one about a field.
    final (bodies, error) = await sent('openai', [refused(400, 'unknown field'), refused(400, 'no images')]);
    expect(bodies, hasLength(2));
    expect('$error', 'API error: no images');
  });

  test('the reason of a failure is found in every form that the providers use', () async {
    loadTranslations('en-US');
    for (final body in [
      '{"error": {"code": 401, "message": "wrong key"}}',
      // Gemini.
      '[{"error": {"code": 400, "message": "wrong key", "status": "INVALID_ARGUMENT"}}]',
      // The list of Qwen.
      '{"code": "InvalidApiKey", "message": "wrong key", "request_id": "r"}',
    ]) {
      final (_, error) = await sent('openai', [http.Response(body, 401)]);
      expect('$error', 'API error: wrong key', reason: body);
    }
    for (final body in ['[]', '["x"]', 'null', '{"message": null}', '<html>', '']) {
      final (_, error) = await sent('openai', [http.Response(body, 401)]);
      expect('$error', 'API error: HTTP 401', reason: body);
    }
  });

  test('a key or model that is not accepted, or a busy provider, gets no second request', () async {
    for (final status in [401, 403, 404, 429, 500, 529]) {
      final (bodies, error) = await sent('anthropic', [refused(status, 'no')]);
      expect(bodies, hasLength(1), reason: '$status');
      expect(error, isA<AIException>(), reason: '$status');
    }
  });

  test('a custom address can be the base URL that a provider names, and a complete one stays as it is', () async {
    for (final (id, typed, expected) in [
      ('custom_openai', 'https://a.com', 'https://a.com/v1/chat/completions'),
      ('custom_openai', 'https://a.com/', 'https://a.com/v1/chat/completions'),
      ('custom_openai', 'http://10.0.0.5:1234/v1', 'http://10.0.0.5:1234/v1/chat/completions'),
      ('custom_openai', 'https://a.com/api/paas/v4/', 'https://a.com/api/paas/v4/chat/completions'),
      ('custom_openai', 'https://a.com/v1beta/openai/', 'https://a.com/v1beta/openai/chat/completions'),
      ('custom_anthropic', 'https://a.com', 'https://a.com/v1/messages'),
      ('custom_anthropic', 'https://a.com/v1', 'https://a.com/v1/messages'),
      ('custom_anthropic', 'https://a.com/api/anthropic', 'https://a.com/api/anthropic/v1/messages'),
      ('custom_openai', 'https://a.com/v1/chat/completions', 'https://a.com/v1/chat/completions'),
      ('custom_openai', 'https://a.com/d/chat/completions?api-version=1', 'https://a.com/d/chat/completions?api-version=1'),
      ('custom_openai', 'https://a.com/relay', 'https://a.com/relay'),
      ('custom_anthropic', 'https://a.com/v1/messages', 'https://a.com/v1/messages'),
    ]) {
      await ask(id, endpoint: typed);
      expect('$address', expected);
    }
    for (final preset in AIProviderPreset.all) {
      if (preset.defaultEndpoint case final complete?) {
        expect('${requestAddress(Uri.parse(complete), preset.protocol)}', complete);
      }
    }
  });

  test('the object is found in a code fence, between sentences and without its first brace', () async {
    for (final text in ['```json\n$answer\n```', 'Here it is:\n$answer\nDone.', answer.substring(1)]) {
      expect((await ask('openai', text: text)).$1.raw, {'exposure': 0.5}, reason: text);
    }
    await expectLater(ask('openai', text: 'I see no photo.'), throwsA(isA<AIException>()));
  });

  test('a local adjustment that lacks a field is left out, and the rest of the suggestion stays', () async {
    final text = jsonEncode({
      'adjustments': {'exposure': 0.5},
      'localSuggestions': [
        {'maskType': 'radial', 'maskShape': {'centerX': 0.5}, 'reason': 'a'},
        {'maskShape': <String, dynamic>{}, 'reason': 'b'},
        {
          'maskType': 'linear',
          'maskShape': {'startX': 0.5, 'startY': 0, 'endX': 0.5, 'endY': 0.4},
          'params': {'exposure': -0.3, 'contrast': null},
          'reason': 'sky',
        },
      ],
    });
    final (suggestion, _) = await ask('anthropic', text: text);
    expect(suggestion.raw, {'exposure': 0.5});
    expect([for (final s in suggestion.localSuggestions) (s.reason, s.params.exposure)], [('sky', -0.3)]);
  });

  /// Answers provider [id] with the object [body].
  Future<AIColorSuggestion> answered(String id, Map<String, Object?> body) {
    SharedPreferences.setMockInitialValues({'ai_provider': id, 'ai_key_$id': 'k'});
    return http.runWithClient(
      () => AIColorService.suggest(imageBytes: Uint8List.fromList([1, 2, 3]), currentParams: AdjustmentParams.neutral),
      () => MockClient((_) async => http.Response(jsonEncode(body), 200)),
    );
  }

  test('an answer that reports an error, or has no text where it belongs, gives a message of the app', () async {
    loadTranslations('en-US');
    // OpenRouter reports a failed provider with status 200 and only an error object.
    await expectLater(
      answered('openrouter', {
        'error': {'code': 502, 'message': 'Provider returned error'},
      }),
      throwsA(isA<AIException>().having((e) => e.message, 'message', contains('Provider returned error'))),
    );
    for (final (id, body) in <(String, Map<String, Object?>)>[
      ('openai', {'id': 'x'}),
      ('openai', {'choices': <Object>[]}),
      ('openai', {'choices': ['x']}),
      ('openai', {
        'choices': [
          {
            'message': {'content': null, 'refusal': 'no'},
          },
        ],
      }),
      ('anthropic', {'type': 'message', 'stop_reason': 'refusal'}),
      ('anthropic', {
        'content': ['x'],
      }),
      ('anthropic', {
        'content': [
          {'type': 'text', 'text': 7},
        ],
      }),
    ]) {
      await expectLater(answered(id, body), throwsA(isA<AIException>()), reason: '$id $body');
    }
  });

  test('numbers that are not finite are left out, and local adjustments stay within the range of their sliders', () async {
    final (suggestion, _) = await ask(
      'openai',
      text:
          '{"adjustments": {"exposure": "NaN", "contrast": "Infinity", "temperature": 1e999, "tint": "12"},'
          ' "localSuggestions": ['
          '{"maskType": "linear", "maskShape": {"startX": 0.5, "startY": 0, "endX": 0.5, "endY": 0.4},'
          ' "params": {"exposure": 50, "contrast": -1e999, "temperatureShift": 99999, "tint": 5}, "reason": "sky"},'
          '{"maskType": "linear", "maskShape": {"startX": 1e999}, "reason": "nowhere"},'
          '{"maskType": "radial", "maskShape": {"centerX": 0.5, "centerY": 0.5, "radiusX": 0, "radiusY": 0.2}, "reason": "flat"},'
          '{"maskType": "brush", "maskShape": {}, "reason": "strokes"}]}',
    );
    expect(suggestion.raw, {'exposure': null, 'contrast': null, 'temperature': null, 'tint': 12});
    expect(suggestion.applyTo(AdjustmentParams.neutral).exposure, 0);
    final [sky] = suggestion.localSuggestions;
    expect(sky.reason, 'sky');
    expect(
      (sky.params.exposure, sky.params.contrast, sky.params.temperatureShift, sky.params.tint),
      (3.0, -100.0, 3000, 5.0),
    );
  });

  test('a temperature off the slider is left out instead of taken to its end', () async {
    for (final (kelvin, expected) in [(-300, null), (5200, 5200), (15000, null)]) {
      final (suggestion, _) = await ask('openai', text: '{"adjustments": {"temperature": $kelvin}}');
      expect(suggestion.raw, {'temperature': expected});
    }
  });

  test('without a connection the message names the host, and an address needs one', () async {
    loadTranslations('en-US');
    await expectLater(
      ask('custom_openai', text: null, endpoint: 'https://ai.example.com/v1/chat/completions'),
      throwsA(isA<AIException>().having((e) => e.message, 'message', contains('ai.example.com. Check'))),
    );
    for (final endpoint in ['', 'ai.example.com/v1', 'https://']) {
      await expectLater(
        ask('custom_openai', endpoint: endpoint),
        throwsA(isA<AIException>().having((e) => e.message, 'message', contains('endpoint'))),
        reason: endpoint,
      );
    }
  });

  group('the log', () {
    loadTranslations('zh-CN');

    /// The lines of a request to OpenAI, without the time and memory.
    Future<List<String>> log(FutureOr<http.Response> Function() answer, {Future<void>? abort, String key = 'k'}) async {
      SharedPreferences.setMockInitialValues({'ai_provider': 'openai', 'ai_key_openai': key, 'ai_model_openai': 'm-1'});
      final lines = await logLines(
        () => http.runWithClient(
          () => AIColorService.suggest(
            imageBytes: Uint8List(212000),
            currentParams: AdjustmentParams.neutral,
            userIntent: 'like the wedding of Bob',
            abort: abort,
          ).then<void>((_) {}, onError: (_) {}),
          () => MockClient((_) async => answer()),
        ),
      );
      return [
        for (final line in lines)
          line.replaceAll(RegExp(r', \d+ MB used|, \d+ MB free| (in|after) \d\.\d s|\d+ ms'), ''),
      ];
    }

    const started = '[AI] request started: openai, m-1, photo of 0.2 MB';
    http.Response completion(String text, {String reason = 'stop'}) => http.Response(
      jsonEncode({
        'choices': [
          {
            'message': {'content': text},
            'finish_reason': reason,
          },
        ],
      }),
      200,
      headers: {'content-type': 'application/json'},
    );

    test('says which values came back', () async {
      const text = '{"mood": "calm", "adjustments": {"exposure": 0.5, "tint": 3}, "hsl": {"red": {"h": 5}}}';
      expect(await log(() => completion(text)), [started, '[AI] request done (answer ), exposure, tint, hsl']);
    });

    test('gives the reason of a failure in English, without a word of the wish or the answer', () async {
      expect(await log(() => throw http.ClientException('No route to host')), [
        started,
        '[AI] request failed in answer (answer ): ClientException: No route to host',
      ]);
      expect(await log(() => http.Response('{"error": {"message": "The model `m-1` does not exist"}}', 404)), [
        started,
        '[AI] request failed in answer, HTTP 404, 56 B (answer ): The model `m-1` does not exist',
      ]);
      expect(await log(() => http.Response('<html>', 502, headers: {'content-type': 'text/html'})), [
        started,
        '[AI] request failed in answer, HTTP 502, text/html, 6 B (answer ): the answer is no JSON',
      ]);
      expect(await log(() => completion('A bride on the beach', reason: 'length')), [
        started,
        '[AI] request failed in answer, HTTP 200, application/json, 85 B, finish_reason: length (answer ): '
            'no adjustments in the 20 characters of the answer',
      ]);
      expect(await log(() => http.Response(jsonEncode({'error': {'message': 'x' * 5000}}), 500)), [
        started,
        endsWith(': ${'x' * 300}'),
      ]);
      expect(await log(() => completion(answer), key: ''), ['[AI] no request: openai has no key']);
    });

    test('says why a request was sent again', () async {
      final answers = [refused(400, 'Unsupported parameter'), completion(answer)];
      expect(await log(() => answers.removeAt(0)), [
        started,
        '[AI] asking again without reasoning_effort: Unsupported parameter',
        '[AI] request done (answer , second answer ), exposure',
      ]);
    });

    test('tells a request that was cancelled from a failed one', () async {
      final close = Completer<void>();
      final lines = await log(() async {
        close.complete();
        await pumpEventQueue();
        throw http.RequestAbortedException();
      }, abort: close.future);
      expect(lines, [started, '[AI] request cancelled in answer (answer )']);
    });
  });

  testWidgets('a provider that sends nothing back: after two minutes the message says that it cannot be reached', (tester) async {
    loadTranslations('en-US');
    SharedPreferences.setMockInitialValues({'ai_key_anthropic': 'k'});
    Object? error;
    unawaited(
      http
          .runWithClient(
            () => AIColorService.suggest(imageBytes: Uint8List(3), currentParams: AdjustmentParams.neutral),
            () => MockClient((_) => Completer<http.Response>().future),
          )
          .then<void>((_) {}, onError: (Object e) => error = e),
    );
    await tester.pump(const Duration(seconds: 119));
    expect(error, isNull);
    await tester.pump(const Duration(seconds: 1));
    expect(error, isA<AIException>().having((e) => e.message, 'message', contains('api.anthropic.com. Check')));
  });

  test('a saved model that a provider has switched off gives way to the default, and any other choice stays', () async {
    for (final (id, saved, kept) in [
      ('openai', 'gpt-4o', false),
      ('deepseek', 'deepseek-v4-pro', false),
      ('openrouter', 'openai/gpt-4o', false),
      ('anthropic', 'claude-sonnet-4-6', false),
      ('anthropic', 'claude-opus-4-7', true),
      ('anthropic', 'claude-haiku-4-5-20251001', true),
      ('openrouter', 'google/gemini-2.5-pro', true),
      ('anthropic', 'claude-next', true),
      ('custom_openai', 'gpt-4o', true),
    ]) {
      SharedPreferences.setMockInitialValues({'ai_model_$id': saved});
      expect(await AISettings.getModel(id), kept ? saved : AIProviderPreset.byId(id).defaultModelId, reason: saved);
    }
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
