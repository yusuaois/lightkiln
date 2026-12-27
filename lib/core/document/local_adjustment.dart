import 'package:flutter/foundation.dart';

import 'mask_component.dart';
import 'node_id.dart';
import 'raw_json.dart';

/// Values of the local parameters. Keys come from `localParamDefs`; only values that are not
/// neutral are stored.
@immutable
final class LocalParamValues {
  /// Values by parameter key, without neutral ones.
  final Map<String, double> values;

  /// Unknown keys (local parameters of a newer version): kept verbatim, ignored when rendering.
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

/// Effect of a local adjustment: parameters (`local_apply`) or a history restore.
sealed class LocalEffect {
  const LocalEffect();
}

/// Develop parameters given by [LocalParamValues]. All v1 local adjustments migrate to this.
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

/// Replaces the picture by snapshot [snapshotId], rendered in the current geometry up to
/// `Tap.localsApplied`.
///
/// Disabled when the snapshot does not exist or, inside a snapshot, is not earlier than that one.
/// The data is kept.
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

/// An unknown effect: the local adjustment is disabled when rendering and written back verbatim.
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

/// A local adjustment: mask components combined in order, and one effect.
@immutable
final class LocalAdjustment {
  final NodeId id;
  final String name;
  final bool enabled;

  /// Amount of the mask, 0–1.
  final double amount;
  final bool invert;
  final List<MaskComponent> components;
  final LocalEffect effect;

  /// Brush preset it was made with (dodge, burn, sponge), for the UI only.
  final String? presetId;

  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  /// Original JSON of an unreadable item (not an object, no id, components not a list).
  ///
  /// When set, the item is a placeholder: it has no effect and is written back verbatim.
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

  /// Placeholder for the unreadable local adjustment at [index].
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
    assert(unparsed == null, 'a placeholder cannot be changed');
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
