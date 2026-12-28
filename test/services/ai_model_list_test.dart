// The list of models that a provider offers: where it is read, who gets the key, which models are left out, their
// order, and what is said and logged when there is none.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lightkiln/services/ai/ai_color_service.dart';
import 'package:lightkiln/services/ai/ai_model_list.dart';
import 'package:lightkiln/services/ai/ai_providers.dart';

import '../helpers/log_lines.dart';
import '../helpers/translations.dart';

void main() {
  setUpAll(() => loadTranslations('en-US'));

  const key = 'sk-very-secret';

  Future<List<AIModelOption>> fetch(
    FutureOr<http.Response> Function(http.Request request) answer, {
    String id = 'openai',
    String endpoint = '',
    Future<void>? abort,
  }) => http.runWithClient(
    () => AIModelList.fetch(preset: AIProviderPreset.byId(id), endpoint: endpoint, apiKey: key, abort: abort),
    () => MockClient((request) async => answer(request)),
  );

  /// The list that provider [id] shows when it answers with the entries [models].
  Future<List<String>> shown(String id, List<Object?> models) async => [
    for (final m in await fetch(
      id: id,
      endpoint: 'https://a.com/v1',
      (_) => http.Response(jsonEncode({'data': models}), 200),
    ))
      m.label == m.id ? m.id : '${m.label} (${m.id})',
  ];

  Matcher fails(String message) => throwsA(isA<AIException>().having((e) => e.message, 'message', message));

  test('each provider is asked at its own address, and the key is only in the header it reads', () async {
    for (final (id, endpoint, address, header) in [
      ('anthropic', '', 'https://api.anthropic.com/v1/models?limit=1000', 'x-api-key'),
      ('openai', '', 'https://api.openai.com/v1/models', 'Authorization'),
      ('gemini', '', 'https://generativelanguage.googleapis.com/v1beta/openai/models', 'Authorization'),
      ('deepseek', '', 'https://api.deepseek.com/models', 'Authorization'),
      (
        'qwen',
        '',
        'https://dashscope.aliyuncs.com/api/v1/models?capabilities=VU&page_size=100',
        'Authorization',
      ),
      ('kimi', '', 'https://api.moonshot.cn/v1/models', 'Authorization'),
      ('zhipu', '', 'https://open.bigmodel.cn/api/paas/v4/models', 'Authorization'),
      ('openrouter', '', 'https://openrouter.ai/api/v1/models?input_modalities=image&limit=1000', 'Authorization'),
      // An address that an old version saved is not used.
      ('openai', 'https://a.com/v1', 'https://api.openai.com/v1/models', 'Authorization'),
      ('custom_openai', 'https://a.com', 'https://a.com/v1/models', 'Authorization'),
      ('custom_openai', 'http://10.0.0.5:1234/v1/', 'http://10.0.0.5:1234/v1/models', 'Authorization'),
      ('custom_openai', 'https://a.com/x/v4/chat/completions', 'https://a.com/x/v4/models', 'Authorization'),
      ('custom_openai', 'https://a.com/chat/completions?v=1', 'https://a.com/models?v=1', 'Authorization'),
      ('custom_anthropic', 'https://a.com/anthropic', 'https://a.com/anthropic/v1/models?limit=1000', 'x-api-key'),
      ('custom_anthropic', 'https://a.com/v1/messages', 'https://a.com/v1/models?limit=1000', 'x-api-key'),
    ]) {
      late http.Request request;
      await fetch(id: id, endpoint: endpoint, (r) {
        request = r;
        return http.Response('{"data": [{"id": "m"}]}', 200);
      });
      expect((request.method, '${request.url}'), ('GET', address));
      expect([for (final h in request.headers.entries) if (h.value.contains('secret')) h.key], [header]);
      // A redirect would take the key to another host.
      expect(request.followRedirects, isFalse);
    }
  });

  test('models that say they take no images are left out, and so are names of other kinds', () async {
    expect(
      await shown('custom_openai', [
        {'id': 'unknown'},
        {
          'id': 'claude-blind',
          'capabilities': {
            'image_input': {'supported': false},
          },
        },
        {
          'id': 'claude-seeing',
          'capabilities': {
            'image_input': {'supported': true},
          },
        },
        {'id': 'deepseek-text', 'input_modalities': ['text']},
        {'id': 'deepseek-both', 'input_modalities': ['text', 'image']},
        {
          'id': 'router-text',
          'architecture': {
            'input_modalities': ['text', 'file'],
          },
        },
        {'id': 'kimi-text', 'supports_image_in': false},
        {'id': 'kimi-both', 'supports_image_in': true},
        for (final other in [
          'text-embedding-3-large', 'nomic-embed-text', 'gpt-image-2.5-flare', 'dall-e-3', 'sora-2', 'tts-1-hd',
          'whisper-1', 'gpt-transcribe', 'gpt-audio-1.5', 'gpt-realtime-2.1-mini', 'gpt-live-1.2',
          'omni-moderation-latest', 'models/imagen-4.0-generate-001', 'BAAI/bge-reranker-v2-m3', 'Qwen-Image',
          'models/gemini-nano-banana-2.1', 'models/lyria-3.5', 'qwen3-asr-flash',
        ])
          {'id': other},
        // Words that only contain one of those.
        {'id': 'olive-audiophile'},
        // Not an entry.
        'x',
        {'name': 'no id'},
      ]),
      ['unknown', 'claude-seeing', 'deepseek-both', 'kimi-both', 'olive-audiophile'],
    );
  });

  test('Gemini: the names have the form that a request needs', () async {
    final [first, ...] = AIProviderPreset.byId('gemini').preconfiguredModels;
    for (final id in ['gemini', 'custom_openai']) {
      expect(await shown(id, [
        {'id': 'models/gemini-next', 'object': 'model', 'owned_by': 'google', 'display_name': 'Gemini Next'},
        {'id': 'models/gemma-9-31b-it', 'object': 'model', 'owned_by': 'google', 'display_name': 'Gemma 9'},
        {'id': 'models/${first.id}', 'object': 'model', 'owned_by': 'google', 'display_name': first.label},
        // A local server may list a path.
        {'id': 'models/7b/model.gguf'},
      ]), [
        if (id == 'gemini') '${first.label} (${first.id})',
        'Gemini Next (gemini-next)',
        'Gemma 9 (gemma-9-31b-it)',
        if (id != 'gemini') '${first.label} (${first.id})',
        'models/7b/model.gguf',
      ]);
    }
  });

  group('Qwen, which sends its list in pages', () {
    Map<String, Object?> model(int i, {String time = '2026-01-01 08:00:00', String input = 'Image'}) => {
      'model': 'qwen-$i',
      'name': 'Qwen-$i',
      'capabilities': ['Reasoning', 'VU', 'TG'],
      'published_time': time,
      'inference_metadata': {
        'request_modality': ['Text', input],
        'response_modality': ['Text'],
      },
    };

    /// Answers with the [pages] in turn, of a list that has [total] models. Returns what is shown, and the page numbers
    /// that were asked for.
    Future<(List<String>, List<String?>)> pages(int total, List<List<Object?>> pages) async {
      final asked = <String?>[];
      final models = await fetch(id: 'qwen', (request) {
        expect(request.url.queryParameters, containsPair('capabilities', 'VU'));
        asked.add(request.url.queryParameters['page_no']);
        return http.Response(
          jsonEncode({
            'success': true,
            'output': {'total': total, 'page_no': asked.length, 'page_size': 100, 'models': pages[asked.length - 1]},
          }),
          200,
        );
      });
      return ([for (final m in models) '${m.label} (${m.id})'], asked);
    }

    test('every page is read, the newest model comes first, and one without images is left out', () async {
      final (models, asked) = await pages(5, [
        [model(1), model(2, time: '2026-08-02 12:14:32')],
        [model(3, time: '2026-08-02 12:14:33'), model(4, input: 'Audio')],
        [{...model(5), 'published_time': null}],
      ]);
      expect(models, ['Qwen-3 (qwen-3)', 'Qwen-2 (qwen-2)', 'Qwen-1 (qwen-1)', 'Qwen-5 (qwen-5)']);
      expect(asked, [null, '2', '3']);
    });

    test('a page without models is the last one, even if the total is higher', () async {
      final (models, asked) = await pages(9, [[model(1)], []]);
      expect(models, ['Qwen-1 (qwen-1)']);
      expect(asked, [null, '2']);
    });

    test('a page that fails gives its reason, and no part of the list', () async {
      var asked = 0;
      await expectLater(
        fetch(id: 'qwen', (_) {
          return asked++ == 0
              ? http.Response(jsonEncode({'output': {'total': 2, 'models': [model(1)]}}), 200)
              : http.Response('{"code": "Throttling", "message": "Requests rate limit exceeded"}', 429);
        }),
        fails('API error: Requests rate limit exceeded'),
      );
      expect(asked, 2);
    });
  });

  test('recommended models come first, then the newest, and equal times keep the order of the provider', () async {
    final preset = AIProviderPreset.byId('openai');
    final [first, second, ...] = preset.preconfiguredModels;
    expect(
      await shown('openai', [
        {'id': 'old', 'created': 1},
        {'id': second.id, 'created': 5},
        {'id': 'new', 'created': 9},
        {'id': 'b', 'created': 3},
        {'id': 'a', 'created': 3},
        {'id': first.id, 'created': 2},
      ]),
      ['${first.label} (${first.id})', '${second.label} (${second.id})', 'new', 'b', 'a', 'old'],
    );
    expect(
      await shown('anthropic', [
        {'id': 'claude-b', 'display_name': 'Claude B', 'created_at': '2026-12-21T00:00:00Z'},
        {'id': 'claude-a', 'display_name': 'Claude A', 'created_at': '2026-02-04T00:00:00Z'},
      ]),
      ['Claude B (claude-b)', 'Claude A (claude-a)'],
    );
  });

  test('a model that the app replaces is not offered', () async {
    for (final preset in AIProviderPreset.all) {
      expect(await shown(preset.id, [for (final id in ['m', ...preset.replacedModels]) {'id': id}]), ['m']);
    }
  });

  test('a list that cannot be read gives the message of the provider, the host, or that there are no models', () async {
    await expectLater(
      fetch((_) => http.Response('{"error": {"message": "Incorrect API key"}}', 401)),
      fails('API error: Incorrect API key'),
    );
    await expectLater(fetch((_) => http.Response('Not found', 404)), fails('API error: HTTP 404'));
    await expectLater(fetch((_) => http.Response('', 302)), fails('API error: HTTP 302'));
    for (final body in ['{"data": []}', '{}', '{"data": "x"}', '{"data": [{"id": "tts-1"}]}']) {
      await expectLater(fetch((_) => http.Response(body, 200)), fails('No models found'), reason: body);
    }
    await expectLater(
      fetch(id: 'custom_openai', endpoint: 'https://ai.a.com/v1', (_) => throw http.ClientException('x')),
      fails("Can't connect to ai.a.com. Check your network."),
    );
  });

  test('the log has the provider, the status and the number of models, but no key, address or message', () async {
    Future<List<String>> log(FutureOr<http.Response> Function() answer, {Future<void>? abort}) => logLines(
      () => fetch(id: 'custom_openai', endpoint: 'https://bob-home.net/v1', abort: abort, (_) => answer())
          .then<void>((_) {}, onError: (_) {}),
    );

    expect(await log(() => http.Response('{"data": [{"id": "a"}, {"id": "b"}, {"id": "tts-1"}]}', 200)), [
      '[AI] models of custom_openai: HTTP 200, 2 models',
    ]);
    expect(await log(() => http.Response('{"error": {"message": "Incorrect API key: sk-ver***"}}', 401)), [
      '[AI] models of custom_openai: HTTP 401',
    ]);
    expect(
      await log(
        () => throw const SocketException('Failed host lookup: bob-home.net', osError: OSError('No route', 113)),
      ),
      ['[AI] models of custom_openai: no answer, OS Error: No route, errno = 113'],
    );
    expect(await log(() => throw const FormatException('Invalid HTTP header field value', key)), [
      '[AI] models of custom_openai: no answer, FormatException',
    ]);
    expect(await log(() => throw http.RequestAbortedException()), ['[AI] models of custom_openai: cancelled']);
  });

  testWidgets('a provider that sends nothing back: after 30 seconds the message says that it cannot be reached', (
    tester,
  ) async {
    Object? error;
    unawaited(fetch((_) => Completer<http.Response>().future).then<void>((_) {}, onError: (Object e) => error = e));
    await tester.pump(const Duration(seconds: 29));
    expect(error, isNull);
    await tester.pump(const Duration(seconds: 1));
    expect('$error', "Can't connect to api.openai.com. Check your network.");
  });

  group('over a real connection', () {
    late HttpServer server;
    final seen = <HttpRequest>[];

    setUp(() async {
      // The test binding answers every request itself.
      HttpOverrides.global = null;
      seen.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
    });

    Future<List<AIModelOption>> ask({Future<void>? abort}) => AIModelList.fetch(
      preset: AIProviderPreset.byId('custom_anthropic'),
      endpoint: 'http://127.0.0.1:${server.port}',
      apiKey: key,
      abort: abort,
    );

    test('a redirect is not followed', () async {
      server.listen((request) {
        seen.add(request);
        request.response.redirect(Uri.parse('http://127.0.0.1:${server.port}/elsewhere'));
      });
      await expectLater(ask(), fails('API error: HTTP 302'));
      expect([for (final r in seen) r.uri.path], ['/v1/models']);
    });

    test('cancelling ends the request while it waits for the answer', () async {
      final asked = Completer<void>(), cancel = Completer<void>();
      server.listen((request) {
        seen.add(request);
        asked.complete();
      });
      final lines = await logLines(() async {
        final answer = expectLater(ask(abort: cancel.future), throwsA(isA<AIException>()));
        await asked.future;
        cancel.complete();
        await answer;
      });
      expect(lines, ['[AI] models of custom_anthropic: cancelled']);
    });
  });
}
