import 'dart:convert';
import 'dart:math';

import 'package:easy_localization/easy_localization.dart';
import 'package:http/http.dart' as http;

import 'ai_providers.dart';

class AIException implements Exception {
  final String message;

  /// The reason for the log, in English. Never contains the answer, which describes the photo.
  final String? cause;
  AIException(this.message, [this.cause]);
  @override
  String toString() => message;
}

/// The headers that identify the user in requests of the format [protocol].
Map<String, String> authHeaders(AIProtocol protocol, String apiKey) => switch (protocol) {
  AIProtocol.anthropic => {'x-api-key': apiKey, 'anthropic-version': '2023-06-01'},
  AIProtocol.openai => {'Authorization': 'Bearer $apiKey'},
};

/// The JSON object in the answer of a provider. Throws when there is none or it reports an error.
Map<dynamic, dynamic> readAnswer(http.Response res) {
  Map<dynamic, dynamic>? json;
  try {
    json = jsonDecode(utf8.decode(res.bodyBytes)) as Map;
  } catch (_) {
    // Not from the provider, or cut off.
  }
  // A provider that passes requests on may report a failure with status 200.
  if (res.statusCode == 200 && json != null && json['error'] == null) return json;
  final msg = switch (json) {
    {'error': {'message': final Object message}} => '$message',
    _ => 'HTTP ${res.statusCode}',
  };
  // Some servers repeat the whole request in the message.
  final cause = json == null ? 'the answer is no JSON' : msg.substring(0, min(msg.length, 300));
  throw AIException(tr("aiColorSuggestionApiKeyError", args: [msg]), cause);
}
