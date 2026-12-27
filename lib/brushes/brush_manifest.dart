import 'shared/stamp/stamp_mark.dart';
import 'clone_stamp/clone_stamp_model.dart';
import 'healing/healing_model.dart';
import 'spot_heal/spot_heal_model.dart';
import 'dodge_burn/dodge_burn_model.dart';
import 'sponge/sponge_model.dart';
import 'history_brush/history_brush_model.dart';

/// Parses the marks of one v1 pixel brush.
///
/// `SidecarService` looks up the parser by brush id when it reads v1 edit files. The v1 format is
/// frozen: do not add brushes.
class BrushManifest {
  final String id;

  /// Deserializes the marks from a JSON list.
  final List<StampMark> Function(List<Map<String, dynamic>> json) marksFromJson;

  const BrushManifest({required this.id, required this.marksFromJson});
}

/// All v1 brushes.
final brushManifests = <BrushManifest>[
  BrushManifest(
    id: 'spot_removal',
    marksFromJson: (list) => list.map((j) => SpotMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'healing',
    marksFromJson: (list) => list.map((j) => HealingMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'spot_heal',
    marksFromJson: (list) => list.map((j) => SpotHealMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'dodge_burn',
    marksFromJson: (list) => list.map((j) => DodgeBurnMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'sponge',
    marksFromJson: (list) => list.map((j) => SpongeMark.fromJson(j)).toList(),
  ),
  BrushManifest(
    id: 'history_brush',
    marksFromJson: (list) => list.map((j) => HistoryMark.fromJson(j)).toList(),
  ),
];

/// Finds a [BrushManifest] by brush id.
BrushManifest? manifestForId(String id) {
  for (final m in brushManifests) {
    if (m.id == id) return m;
  }
  return null;
}
