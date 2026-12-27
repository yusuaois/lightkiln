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

  /// Original JSON of an unreadable item (no id or name, wrong params type, not an object).
  ///
  /// When set, the item is a placeholder with neutral params and an [UnknownMask]. It has no effect
  /// and is written back verbatim; renaming or switching it is not saved.
  final UnknownJson? unparsed;

  const LocalAdjustment({
    required this.id,
    required this.name,
    required this.mask,
    this.params = LocalParams.neutral,
    this.enabled = true,
    this.unparsed,
  });

  /// Placeholder for the unreadable local adjustment at [index].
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

  /// JSON for the sidecar. A placeholder returns its original JSON, which may not be an object.
  Object? toJsonValue() => unparsed != null ? unparsed!.value : toJson();

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'mask': mask.toJson(),
        'params': params.toJson(),
        'enabled': enabled,
      };

  /// Parses an item. An unreadable mask becomes [UnknownMask].
  ///
  /// Other unreadable fields throw, and the sidecar reader uses [LocalAdjustment.unparsedItem]
  /// instead.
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
