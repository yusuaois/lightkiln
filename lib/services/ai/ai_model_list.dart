import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'ai_api.dart';
import 'ai_providers.dart';

/// Asks a provider which models it offers.
class AIModelList {
  static const _timeout = Duration(seconds: 30);

  /// Words in the names of models that do something other than answer in text.
  static final _otherUse = RegExp(
    r'(?<![a-z])(embed(ding)?s?|rerank(er)?|moderation|image|imagen|dall|banana|video|veo|sora|audio|speech|tts|asr|'
    r'whisper|transcribe|lyria|realtime|live)(?![a-z])',
    caseSensitive: false,
  );

  /// The models of [preset], or of the custom provider at the address [endpoint]. Those that the app recommends come
  /// first, then the newest. When [abort] completes, a request that is still waiting ends.
  static Future<List<AIModelOption>> fetch({
    required AIProviderPreset preset,
    required String endpoint,
    required String apiKey,
    Future<void>? abort,
  }) async {
    final list = preset.modelList;
    final protocol = list?.protocol ?? preset.protocol;
    final address = list == null ? _besideRequests(Uri.parse(endpoint), protocol) : Uri.parse(list.url);
    final client = http.Client();
    // An address or key that is not saved can't be found and removed when the log is exported. So the line has neither
    // them nor the message of the provider, which may repeat a part of the key.
    var outcome = '';
    try {
      final listed = <dynamic>[];
      Uri? page = address;
      while (page != null) {
        final request = http.AbortableRequest('GET', page, abortTrigger: abort)
          ..headers.addAll(authHeaders(protocol, apiKey))
          // The headers would go along, with the key.
          ..followRedirects = false;
        final http.Response res;
        try {
          res = await client.send(request).then(http.Response.fromStream).timeout(_timeout);
        } catch (e) {
          outcome = switch (e) {
            http.RequestAbortedException() => 'cancelled',
            SocketException(:final osError?) => 'no answer, $osError',
            _ => 'no answer, ${e.runtimeType}',
          };
          throw AIException(tr("aiColorSuggestionNoConnection", args: [address.host]));
        }
        outcome = 'HTTP ${res.statusCode}';
        final (entries, total) = _entries(readAnswer(res));
        listed.addAll(entries);
        page = entries.isEmpty || listed.length >= total ? null : _pageAfter(page);
      }
      final models = _read(listed, preset);
      outcome = '$outcome, ${models.length} models';
      if (models.isEmpty) throw AIException(tr("aiNoModels"));
      return models;
    } finally {
      client.close();
      debugPrint('[AI] models of ${preset.id}: $outcome');
    }
  }

  static Uri _besideRequests(Uri typed, AIProtocol protocol) {
    final requests = requestAddress(typed, protocol);
    return requests.replace(
      path: '${requests.path.replaceFirst(RegExp(r'/(chat/completions|messages)/?$'), '')}/models',
      // The list has 20 models otherwise.
      queryParameters: protocol == AIProtocol.anthropic ? {...requests.queryParameters, 'limit': '1000'} : null,
    );
  }

  /// The models in one answer, and how many the provider has.
  static (List<dynamic>, int) _entries(Map<dynamic, dynamic> answer) => switch (answer) {
    {'data': final List<dynamic> models} => (models, models.length),
    // Qwen sends its list in pages.
    {'output': {'models': final List<dynamic> models, 'total': final int total}} => (models, total),
    _ => (const [], 0),
  };

  static Uri _pageAfter(Uri page) {
    final number = int.tryParse(page.queryParameters['page_no'] ?? '') ?? 1;
    return page.replace(queryParameters: {...page.queryParameters, 'page_no': '${number + 1}'});
  }

  static List<AIModelOption> _read(List<dynamic> models, AIProviderPreset preset) {
    final found = [
      for (final model in models)
        if (_idOf(model) case final id? when _seesPhotos(model, id) && !preset.replacedModels.contains(id))
          (
            option: AIModelOption(id, switch (model) {
              {'display_name': final String name} || {'name': final String name} => name,
              _ => id,
            }),
            created: switch (model) {
              {'created': final num seconds} => seconds,
              {'published_time': final String time} => DateTime.tryParse(time)?.millisecondsSinceEpoch ?? 0,
              _ => 0,
            },
          ),
    ];
    // Keeps the order of the provider where the times are equal.
    mergeSort(found, compare: (a, b) => b.created.compareTo(a.created));
    final ids = {for (final m in found) m.option.id};
    final recommended = {
      for (final m in preset.preconfiguredModels)
        if (ids.contains(m.id)) m.id: m,
    };
    return [
      ...recommended.values,
      for (final m in found)
        if (!recommended.containsKey(m.option.id)) m.option,
    ];
  }

  /// The name of the model in a request, or null if there is none.
  static String? _idOf(Object? model) => switch (model) {
    // Gemini lists `models/gemini-…`.
    {'id': final String id} || {'model': final String id} => id.replaceFirst(RegExp(r'^models/(?=gem(ini|ma)-)'), ''),
    _ => null,
  };

  /// False if the provider says that the model takes no images, or its name says that it is for something else.
  static bool _seesPhotos(Object? model, String id) => switch (model) {
    _ when _otherUse.hasMatch(id) => false,
    {'capabilities': {'image_input': {'supported': false}}} || {'supports_image_in': false} => false,
    {'architecture': {'input_modalities': final List<dynamic> kinds}} ||
    {'input_modalities': final List<dynamic> kinds} => kinds.contains('image'),
    {'inference_metadata': {'request_modality': final List<dynamic> kinds}} => kinds.contains('Image'),
    _ => true,
  };
}
