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

/// The provider found a mistake in the request, such as a field that the model doesn't know.
class AIRequestRejected extends AIException {
  AIRequestRejected(super.message, [super.cause]);
}

/// The address of requests in the format [protocol], from the one that the user typed. That may be the base URL that
/// providers name, such as `https://api.example.com/v1`. An address with any other path is complete.
Uri requestAddress(Uri typed, AIProtocol protocol) {
  final path = typed.path.replaceFirst(RegExp(r'/+$'), '');
  final name = protocol == AIProtocol.anthropic ? 'messages' : 'chat/completions';
  if (path.isEmpty || path.endsWith('/anthropic')) return typed.replace(path: '$path/v1/$name');
  if (RegExp(r'/(v\d\w*|openai)$').hasMatch(path)) return typed.replace(path: '$path/$name');
  return typed;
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
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    // Gemini puts an error into a list.
    json = (decoded is List ? decoded.first : decoded) as Map;
  } catch (_) {
    // Not from the provider, or cut off.
  }
  // A provider that passes requests on may report a failure with status 200.
  if (res.statusCode == 200 && json != null && json['error'] == null) return json;
  final msg = switch (json) {
    {'error': {'message': final Object message}} || {'message': final Object message} => '$message',
    _ => 'HTTP ${res.statusCode}',
  };
  // Some servers repeat the whole request in the message.
  final cause = json == null ? 'the answer is no JSON' : msg.substring(0, min(msg.length, 300));
  final message = tr("aiColorSuggestionApiKeyError", args: [msg]);
  throw switch (res.statusCode) {
    400 || 422 => AIRequestRejected(message, cause),
    _ => AIException(message, cause),
  };
}
