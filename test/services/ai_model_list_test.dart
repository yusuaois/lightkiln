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
      ('deepseek', '', 'https://api.deepseek.com/models', 'Authorization'),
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
        for (final other in [
          'text-embedding-3-large', 'nomic-embed-text', 'gpt-image-2.5-flare', 'dall-e-3', 'sora-2', 'tts-1-hd',
          'whisper-1', 'gpt-transcribe', 'gpt-audio-1.5', 'gpt-realtime-2.1-mini', 'gpt-live-1.2',
          'omni-moderation-latest', 'models/imagen-4.0-generate-001', 'BAAI/bge-reranker-v2-m3', 'Qwen-Image',
        ])
          {'id': other},
        // Words that only contain one of those.
        {'id': 'olive-audiophile'},
        // Not an entry.
        'x',
        {'name': 'no id'},
      ]),
      ['unknown', 'claude-seeing', 'deepseek-both', 'olive-audiophile'],
    );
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
