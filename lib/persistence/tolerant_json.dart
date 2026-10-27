import 'dart:convert';

import 'package:flutter/foundation.dart';

/// 读不懂、但必须原样写回的一段 JSON（未知类型的蒙版、未知画笔 id 的 marks、
/// 解析失败的列表项……）。
///
/// 相等比较和哈希用规范编码（`jsonEncode`），所以放进不可变模型里也能参与
/// `==`。[value] 是 `jsonDecode` 出来的原始对象，不要修改它。
@immutable
class UnknownJson {
  final Object? value;

  /// 读不懂的原因，只用于日志和 UI，不参与相等比较
  final String reason;

  final String _encoded;

  UnknownJson(this.value, {this.reason = ''}) : _encoded = jsonEncode(value);

  /// 写回时用的规范编码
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

/// 逐项容错地解析 JSON 列表：某一项解析时抛出任何异常，就交给 [onUnknown]
/// 生成占位项，其余项照常解析。[raw] 为 null 时返回空列表；不是列表时抛
/// [FormatException]（列表本身读不懂没法逐项保留，交给上层整体处理，不能当成空列表写回）
List<T> parseListTolerant<T>(
  Object? raw,
  T Function(Object? item, int index) parse,
  T Function(UnknownJson item, int index) onUnknown,
) {
  if (raw == null) return <T>[];
  if (raw is! List) throw FormatException('应为列表：${raw.runtimeType}');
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

/// [json] 里不在 [knownKeys] 中的键，按原顺序返回。写回时放回同一层，不丢。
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
