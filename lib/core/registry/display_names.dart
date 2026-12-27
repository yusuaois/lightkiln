import 'package:flutter/foundation.dart';

import '../document/local_adjustment.dart';
import '../document/mask_component.dart';
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../document/snapshot.dart';
import 'brush_presets.dart';

/// Name shown in the UI: the user's own, or a translation key with arguments.
///
/// Local adjustments and retouch layers without a name get a translated default from their preset
/// or type, so files hold no text of one language. Pure data: the caller passes its translation
/// function to [resolve].
@immutable
final class DisplayName {
  /// Name given by the user. When it is not null, [key] is empty.
  final String? literal;
  final String key;
  final List<String> args;

  const DisplayName.literal(String this.literal) : key = '', args = const [];
  const DisplayName.key(this.key, [this.args = const []]) : literal = null;

  String resolve(String Function(String key, List<String> args) tr) => literal ?? tr(key, args);

  @override
  bool operator ==(Object other) =>
      other is DisplayName && other.literal == literal && other.key == key && listEquals(other.args, args);

  @override
  int get hashCode => Object.hash(literal, key, Object.hashAll(args));

  @override
  String toString() => literal != null ? 'DisplayName("$literal")' : 'DisplayName($key, $args)';
}

/// Default name of retouch layers, with a number.
const kRetouchLayerNameKey = 'retouchLayerName';

/// Default name of local adjustments without a known preset or component type, with a number.
const kLocalMaskNameKey = 'localMaskName';

/// Name of a moment in the history: its translated labels, or the opened version when it has none.
///
/// [tr] is the caller's translation function.
String historyStateName(Iterable<String> labelKeys, String Function(String key) tr) {
  final keys = labelKeys.where((k) => k.isNotEmpty);
  return keys.isEmpty ? tr('historyInitial') : keys.map((k) => tr(k)).join(', ');
}

/// Name of a snapshot. [HistorySnapshot.label] holds the labels of its history entry, joined with
/// commas.
String snapshotName(HistorySnapshot s, String Function(String key) tr) => historyStateName(s.label.split(','), tr);

BrushToolPreset? _presetById(String? id) {
  if (id == null) return null;
  for (final p in brushToolPresets) {
    if (p.id == id) return p;
  }
  return null;
}

/// Translation key of the default name of a local adjustment.
///
/// A history restore is recognized by its effect. Others use [BrushToolPreset.defaultNameKey], else
/// the first known component type, else [kLocalMaskNameKey].
String localDefaultNameKey(LocalAdjustment l) {
  final preset = _presetById(l.effect is HistoryRestoreEffect ? BrushToolPreset.historyRestoreId : l.presetId);
  if (preset != null) return preset.defaultNameKey;
  for (final c in l.components) {
    switch (c) {
      case LinearGradientComponent():
        return 'localLinearName';
      case RadialGradientComponent():
        return 'localRadialName';
      case BrushComponent():
        return 'localBrushName';
      case ColorRangeComponent():
        return 'localColorRangeName';
      case RasterComponent() || LuminanceRangeComponent() || UnknownComponent():
        continue;
    }
  }
  return kLocalMaskNameKey;
}

/// Name of item [index] of [locals].
///
/// The number counts earlier items with the same default key, named ones included, so renaming one
/// does not renumber the others. A history restore shows the snapshot name from [historyName] (see
/// [snapshotName]) instead of a number, or the name of the tool when that is null.
DisplayName localDisplayName(
  List<LocalAdjustment> locals,
  int index, {
  String? Function(NodeId snapshotId)? historyName,
}) {
  final l = locals[index];
  if (l.name.isNotEmpty) return DisplayName.literal(l.name);
  final key = localDefaultNameKey(l);
  if (l.effect case HistoryRestoreEffect(:final snapshotId)) {
    final name = historyName?.call(snapshotId);
    return name == null
        ? DisplayName.key(_presetById(BrushToolPreset.historyRestoreId)!.titleKey)
        : DisplayName.key(key, [name]);
  }
  var n = 1;
  for (var i = 0; i < index; i++) {
    if (localDefaultNameKey(locals[i]) == key) n++;
  }
  return DisplayName.key(key, ['$n']);
}

/// Name of layer [index] of [layers], numbered index + 1.
DisplayName retouchLayerDisplayName(List<RetouchLayer> layers, int index) {
  final name = layers[index].name;
  return name.isNotEmpty ? DisplayName.literal(name) : DisplayName.key(kRetouchLayerNameKey, ['${index + 1}']);
}
