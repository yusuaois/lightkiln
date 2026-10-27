import 'package:flutter/foundation.dart';

import '../../persistence/tolerant_json.dart';
import 'local_params.dart';
import 'mask_shape.dart';

@immutable
class LocalAdjustment {
  final String id;
  final String name;
  final MaskShape mask;
  final LocalParams params;
  final bool enabled;

  /// 整项读不懂（缺 id / name、params 类型不对、本身不是对象……）时的原始 JSON。
  /// 非 null 时这一项是占位：params 为中性、蒙版为 [UnknownMask]，渲染时不生效；
  /// 写回时原样输出这段 JSON（对它的改名、开关不会保存）
  final UnknownJson? unparsed;

  const LocalAdjustment({
    required this.id,
    required this.name,
    required this.mask,
    this.params = LocalParams.neutral,
    this.enabled = true,
    this.unparsed,
  });

  /// 读不懂的第 [index] 项局部调整的占位
  factory LocalAdjustment.unparsedItem(UnknownJson raw, int index) {
    final m = raw.value is Map ? raw.value as Map : const {};
    final mask = m['mask'];
    return LocalAdjustment(
      id: m['id'] is String ? m['id'] as String : 'unknown_$index',
      name: m['name'] is String ? m['name'] as String : '',
      mask: UnknownMask(
        UnknownJson(mask is Map<String, dynamic> ? mask : <String, dynamic>{}),
      ),
      enabled: false,
      unparsed: raw,
    );
  }

  LocalAdjustment copyWith({
    String? name,
    MaskShape? mask,
    LocalParams? params,
    bool? enabled,
  }) =>
      LocalAdjustment(
        id: id,
        name: name ?? this.name,
        mask: mask ?? this.mask,
        params: params ?? this.params,
        enabled: enabled ?? this.enabled,
        unparsed: unparsed,
      );

  /// 写回 sidecar 的 JSON。占位项原样输出原始 JSON（可能不是对象，所以返回 Object?）
  Object? toJsonValue() => unparsed != null ? unparsed!.value : toJson();

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'mask': mask.toJson(),
        'params': params.toJson(),
        'enabled': enabled,
      };

  /// 蒙版读不懂时变成 [UnknownMask]，这一项的其他内容照常读出；
  /// 其他字段读不懂时抛异常，由 sidecar 读取换成 [LocalAdjustment.unparsedItem]
  factory LocalAdjustment.fromJson(Map<String, dynamic> j) => LocalAdjustment(
        id: j['id'] as String,
        name: j['name'] as String,
        mask: MaskShape.fromJsonTolerant(j['mask'] as Map<String, dynamic>),
        params: LocalParams.fromJson(j['params'] as Map<String, dynamic>),
        enabled: j['enabled'] as bool? ?? true,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LocalAdjustment &&
          id == other.id &&
          name == other.name &&
          mask == other.mask &&
          params == other.params &&
          enabled == other.enabled &&
          unparsed == other.unparsed);

  @override
  int get hashCode => Object.hash(id, name, mask, params, enabled, unparsed);
}
