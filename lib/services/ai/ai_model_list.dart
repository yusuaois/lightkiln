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
    r'(?<![a-z])(embed(ding)?s?|rerank(er)?|moderation|image|imagen|dall|video|veo|sora|audio|speech|tts|whisper|'
    r'transcribe|realtime|live)(?![a-z])',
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
      final request = http.AbortableRequest('GET', address, abortTrigger: abort)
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
      final models = _read(readAnswer(res), preset);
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

  static List<AIModelOption> _read(Map<dynamic, dynamic> answer, AIProviderPreset preset) {
    final found = [
      if (answer['data'] case final List<dynamic> models)
        for (final model in models)
          if (model case {'id': final String id} when _seesPhotos(model) && !preset.replacedModels.contains(id))
            (
              option: AIModelOption(id, switch (model) {
                {'display_name': final String name} || {'name': final String name} => name,
                _ => id,
              }),
              created: switch (model) {
                {'created': final num seconds} => seconds,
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

  /// False if the provider says that the model takes no images, or its name says that it is for something else.
  static bool _seesPhotos(Map<dynamic, dynamic> model) => switch (model) {
    {'id': final String id} when _otherUse.hasMatch(id) => false,
    {'capabilities': {'image_input': {'supported': false}}} => false,
    {'architecture': {'input_modalities': final List<dynamic> kinds}} ||
    {'input_modalities': final List<dynamic> kinds} => kinds.contains('image'),
    _ => true,
  };
}
