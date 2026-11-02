import 'dart:convert';

import 'package:flutter/foundation.dart';

/// 读不懂、必须原样写回的一段 JSON（`jsonDecode` 出来的值，不要修改它）。
///
/// 相等比较和哈希用规范编码（`jsonEncode`，保留键顺序），所以放进不可变模型里也能参与 `==`
@immutable
final class RawJson {
  final Object? value;

  /// 读不懂的原因，只用于日志和 UI，不参与相等比较
  final String reason;

  final String _encoded;

  RawJson(this.value, {this.reason = ''}) : _encoded = jsonEncode(value);

  /// 规范编码（写回时就是它）
  String get encoded => _encoded;

  /// [value] 是对象时取一个字段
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

/// 一个对象里读不懂的键（T3 规则 1）：写回时放回原位置（已知键之后，按原顺序）。
///
/// [nested] 是这个对象的值类型子对象（例如 develop 里的 `grain`）里读不懂的键：这些子对象
/// 用的是没有 extras 字段的值类型，读不懂的键记在父对象这里，按子对象的键名分组
@immutable
final class JsonExtras {
  final Map<String, Object?> keys;
  final Map<String, JsonExtras> nested;
  final String _encoded;

  JsonExtras._(this.keys, this.nested) : _encoded = _encode(keys, nested);

  /// 空的子对象 extras 不记录（与没有读到任何多余的键相同）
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
