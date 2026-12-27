import 'dart:convert';

import 'package:flutter/foundation.dart';

/// A piece of unreadable JSON that is written back verbatim. Do not modify the value.
///
/// Equality and hash use the canonical encoding (`jsonEncode`, key order kept).
@immutable
final class RawJson {
  final Object? value;

  /// Why it is unreadable. For logs and the UI only, not part of equality.
  final String reason;

  final String _encoded;

  RawJson(this.value, {this.reason = ''}) : _encoded = jsonEncode(value);

  /// Canonical encoding, which is also what is written back.
  String get encoded => _encoded;

  /// Reads a field when [value] is an object.
  Object? operator [](String key) {
    final v = value;
    return v is Map ? v[key] : null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is RawJson && _encoded == other._encoded);

  @override
  int get hashCode => _encoded.hashCode;

  @override
  String toString() => 'RawJson($reason: $_encoded)';
}

/// Unknown keys of an object. They are written back after the known keys, in their original order.
///
/// [nested] holds the unknown keys of child objects whose value type has no extras field (such as
/// `grain` in develop), grouped by the key of the child.
@immutable
final class JsonExtras {
  final Map<String, Object?> keys;
  final Map<String, JsonExtras> nested;
  final String _encoded;

  JsonExtras._(this.keys, this.nested) : _encoded = _encode(keys, nested);

  /// Empty nested extras are dropped, so they equal having read no extra keys.
  factory JsonExtras([
    Map<String, Object?> keys = const {},
    Map<String, JsonExtras> nested = const {},
  ]) => JsonExtras._(
    Map.unmodifiable(keys),
    Map.unmodifiable({
      for (final e in nested.entries)
        if (!e.value.isEmpty) e.key: e.value,
    }),
  );

  static final empty = JsonExtras();

  bool get isEmpty => keys.isEmpty && nested.isEmpty;

  JsonExtras nestedOf(String key) => nested[key] ?? empty;

  static String _encode(Map<String, Object?> k, Map<String, JsonExtras> n) =>
      jsonEncode({
        'k': k,
        'n': {for (final e in n.entries) e.key: e.value._encoded},
      });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is JsonExtras && _encoded == other._encoded);

  @override
  int get hashCode => _encoded.hashCode;

  @override
  String toString() => 'JsonExtras($_encoded)';
}
