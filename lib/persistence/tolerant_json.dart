import 'dart:convert';

import 'package:flutter/foundation.dart';

/// A piece of unreadable JSON that must be written back verbatim: a mask of unknown type, marks of
/// an unknown brush, a list item that failed to parse.
///
/// Equality and hash use the canonical encoding (`jsonEncode`). [value] comes from `jsonDecode`; do
/// not modify it.
@immutable
class UnknownJson {
  final Object? value;

  /// Why it is unreadable. For logs and the UI only, not part of equality.
  final String reason;

  final String _encoded;

  UnknownJson(this.value, {this.reason = ''}) : _encoded = jsonEncode(value);

  /// Canonical encoding that is written back.
  String get encoded => _encoded;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is UnknownJson && _encoded == other._encoded);

  @override
  int get hashCode => _encoded.hashCode;

  @override
  String toString() => 'UnknownJson($reason: $_encoded)';
}

/// Parses a JSON list item by item. An item that throws goes to [onUnknown], which makes a
/// placeholder.
///
/// Null gives an empty list. Anything else that is not a list throws [FormatException]: it must not
/// be written back as an empty list.
List<T> parseListTolerant<T>(
  Object? raw,
  T Function(Object? item, int index) parse,
  T Function(UnknownJson item, int index) onUnknown,
) {
  if (raw == null) return <T>[];
  if (raw is! List) throw FormatException('should be a list: ${raw.runtimeType}');
  final out = <T>[];
  for (var i = 0; i < raw.length; i++) {
    final item = raw[i];
    try {
      out.add(parse(item, i));
    } catch (e) {
      out.add(onUnknown(UnknownJson(item, reason: '$e'), i));
    }
  }
  return out;
}

/// The keys of [json] that are not in [knownKeys], in their original order, to be written back at
/// the same level.
Map<String, dynamic> extraKeys(
  Map<String, dynamic> json,
  Iterable<String> knownKeys,
) {
  final known = knownKeys.toSet();
  return {
    for (final e in json.entries)
      if (!known.contains(e.key)) e.key: e.value,
  };
}
