import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import 'node_id.dart';
import 'raw_json.dart';
import 'stroke.dart';

/// 修饰工具插件自己的数据（仿制的 offset、历史画笔的快照 id……），由 `RetouchTool` 解释
/// （`lib/core/registry/retouch_tools.dart`）。实现必须是不可变的值类型（参与 `==`）
abstract class ToolData {
  const ToolData();
}

/// 修饰层里的一项：一笔，或读不懂的占位
sealed class RetouchItem {
  const RetouchItem();
  NodeId get id;
}

/// 修饰笔画（§3.1.4）：几何与笔刷动态复用 [Stroke]，工具和工具数据由插件解释
@immutable
final class RetouchStroke extends RetouchItem {
  final Stroke stroke;

  /// `clone` | `heal` | `spotHeal` | `history` | 以后的插件
  final String toolId;
  final int toolVersion;
  final ToolData data;

  const RetouchStroke({
    required this.stroke,
    required this.toolId,
    required this.toolVersion,
    required this.data,
  });

  @override
  NodeId get id => stroke.id;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RetouchStroke &&
          stroke == other.stroke &&
          toolId == other.toolId &&
          toolVersion == other.toolVersion &&
          data == other.data);

  @override
  int get hashCode => Object.hash(stroke, toolId, toolVersion, data);
}

/// 读不懂的修饰笔画（未知工具、更新的工具版本、缺字段……）：渲染时跳过，写回时原样输出
@immutable
final class UnknownRetouchStroke extends RetouchItem {
  final RawJson raw;
  const UnknownRetouchStroke(this.raw);

  @override
  NodeId get id {
    final v = raw['id'];
    return v is String ? NodeId(v) : const NodeId('');
  }

  String? get toolId => raw['tool'] is String ? raw['tool'] as String : null;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is UnknownRetouchStroke && raw == other.raw);

  @override
  int get hashCode => raw.hashCode;
}

/// 修饰层：一层里可以混用不同工具，顺序即语义（§3.1.8：后面的笔画能取样前面笔画的结果）
@immutable
final class RetouchLayer {
  final NodeId id;
  final String name;
  final bool enabled;
  final double opacity;
  final List<RetouchItem> strokes;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  /// 整层读不懂时的原始 JSON（占位，渲染时跳过，写回时原样输出）
  final RawJson? unparsed;

  const RetouchLayer({
    required this.id,
    this.name = '',
    this.enabled = true,
    this.opacity = 1.0,
    this.strokes = const [],
    JsonExtras? extras,
  }) : _extras = extras,
       unparsed = null;

  RetouchLayer.unparsedItem(RawJson raw, int index)
    : id = NodeId(raw['id'] is String ? raw['id'] as String : 'r_unknown$index'),
      name = raw['name'] is String ? raw['name'] as String : '',
      enabled = false,
      opacity = 0,
      strokes = const [],
      _extras = null,
      unparsed = raw;

  bool get isPlaceholder => unparsed != null;

  /// 所有能读懂的笔画的外包（C 像素）
  Rect? get bounds {
    Rect? r;
    for (final s in strokes) {
      if (s is! RetouchStroke) continue;
      final b = s.stroke.bounds;
      if (b == null) continue;
      r = r == null ? b : r.expandToInclude(b);
    }
    return r;
  }

  RetouchLayer copyWith({
    String? name,
    bool? enabled,
    double? opacity,
    List<RetouchItem>? strokes,
  }) {
    assert(unparsed == null, '占位项不能修改');
    return RetouchLayer(
      id: id,
      name: name ?? this.name,
      enabled: enabled ?? this.enabled,
      opacity: opacity ?? this.opacity,
      strokes: strokes ?? this.strokes,
      extras: _extras,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RetouchLayer &&
          id == other.id &&
          name == other.name &&
          enabled == other.enabled &&
          opacity == other.opacity &&
          extras == other.extras &&
          unparsed == other.unparsed &&
          listEquals(strokes, other.strokes));

  @override
  int get hashCode => Object.hash(
    id,
    name,
    enabled,
    opacity,
    extras,
    unparsed,
    Object.hashAll(strokes),
  );
}

/// 有序修饰层（develop 之前，§3.1.6）
@immutable
final class RetouchStack {
  final List<RetouchLayer> layers;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const RetouchStack({this.layers = const [], JsonExtras? extras})
    : _extras = extras;

  static const empty = RetouchStack();

  bool get isEmpty => layers.isEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is RetouchStack &&
          extras == other.extras &&
          listEquals(layers, other.layers));

  @override
  int get hashCode => Object.hash(extras, Object.hashAll(layers));
}
