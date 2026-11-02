import 'package:flutter/foundation.dart';

import 'mask_component.dart';
import 'node_id.dart';
import 'raw_json.dart';

/// 局部参数的取值（§3.1.5 ①）：键由 `localParamDefs` 定义，只存非中性值
@immutable
final class LocalParamValues {
  /// 参数键 → 值。不含等于中性值的项
  final Map<String, double> values;

  /// 读不懂的键（较新版本加的局部参数）：原样保留，渲染时忽略
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  LocalParamValues(Map<String, double> values, {JsonExtras? extras})
    : values = Map.unmodifiable(values),
      _extras = extras;

  static final neutral = LocalParamValues(const {});

  double valueOf(String key, {double neutral = 0}) => values[key] ?? neutral;

  bool get isNeutral => values.isEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LocalParamValues &&
          mapEquals(values, other.values) &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(
    Object.hashAll(values.entries.map((e) => Object.hash(e.key, e.value))),
    extras,
  );
}

/// 局部调整的效果（§3.5.2）：参数效果（`local_apply`），或 H2「恢复历史画面」
sealed class LocalEffect {
  const LocalEffect();
}

/// 由 [LocalParamValues] 描述的调色（v1 的局部调整全部迁移成它）
@immutable
final class ParamsEffect extends LocalEffect {
  final LocalParamValues params;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const ParamsEffect(this.params, {JsonExtras? extras}) : _extras = extras;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ParamsEffect && params == other.params && extras == other.extras);

  @override
  int get hashCode => Object.hash(params, extras);
}

/// H2：用快照 [snapshotId] 在当前几何下渲染到 `Tap.localsApplied` 的画面替换（§3.5.2）。
/// 快照不存在、或（在快照里时）引用了不早于所在快照的快照：渲染时禁用，数据原样保留
@immutable
final class HistoryRestoreEffect extends LocalEffect {
  final NodeId snapshotId;
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const HistoryRestoreEffect(this.snapshotId, {JsonExtras? extras})
    : _extras = extras;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is HistoryRestoreEffect &&
          snapshotId == other.snapshotId &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(snapshotId, extras);
}

/// 读不懂的效果（未知类型、更新的版本）：渲染时禁用这个局部调整，写回时原样输出
@immutable
final class UnknownEffect extends LocalEffect {
  final RawJson raw;
  const UnknownEffect(this.raw);

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is UnknownEffect && raw == other.raw);

  @override
  int get hashCode => raw.hashCode;
}

/// 局部调整（§3.1.4）：按顺序组合的蒙版组件 + 一种效果
@immutable
final class LocalAdjustment {
  final NodeId id;
  final String name;
  final bool enabled;

  /// 0..1，蒙版「数量」
  final double amount;
  final bool invert;
  final List<MaskComponent> components;
  final LocalEffect effect;

  /// 来自哪个画笔预设（dodge / burn / sponge…），只供 UI 使用
  final String? presetId;

  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  /// 整项读不懂（不是对象、缺 id、components 不是列表……）时的原始 JSON。
  /// 非 null 时这一项是占位：渲染时不生效，写回时原样输出
  final RawJson? unparsed;

  const LocalAdjustment({
    required this.id,
    this.name = '',
    this.enabled = true,
    this.amount = 1.0,
    this.invert = false,
    this.components = const [],
    required this.effect,
    this.presetId,
    JsonExtras? extras,
  }) : _extras = extras,
       unparsed = null;

  /// 读不懂的第 [index] 项局部调整的占位
  LocalAdjustment.unparsedItem(RawJson raw, int index)
    : id = NodeId(raw['id'] is String ? raw['id'] as String : 'l_unknown$index'),
      name = raw['name'] is String ? raw['name'] as String : '',
      enabled = false,
      amount = 0,
      invert = false,
      components = const [],
      effect = UnknownEffect(raw),
      presetId = null,
      _extras = null,
      unparsed = raw;

  bool get isPlaceholder => unparsed != null;

  LocalAdjustment copyWith({
    String? name,
    bool? enabled,
    double? amount,
    bool? invert,
    List<MaskComponent>? components,
    LocalEffect? effect,
  }) {
    assert(unparsed == null, '占位项不能修改');
    return LocalAdjustment(
      id: id,
      name: name ?? this.name,
      enabled: enabled ?? this.enabled,
      amount: amount ?? this.amount,
      invert: invert ?? this.invert,
      components: components ?? this.components,
      effect: effect ?? this.effect,
      presetId: presetId,
      extras: _extras,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LocalAdjustment &&
          id == other.id &&
          name == other.name &&
          enabled == other.enabled &&
          amount == other.amount &&
          invert == other.invert &&
          effect == other.effect &&
          presetId == other.presetId &&
          extras == other.extras &&
          unparsed == other.unparsed &&
          listEquals(components, other.components));

  @override
  int get hashCode => Object.hash(
    id,
    name,
    enabled,
    amount,
    invert,
    effect,
    presetId,
    extras,
    unparsed,
    Object.hashAll(components),
  );
}
