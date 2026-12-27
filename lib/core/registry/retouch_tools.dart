import 'package:flutter/foundation.dart';

import '../document/edit_document.dart' show ScalableToolData;
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../geometry/vec.dart';
import 'json_support.dart';

/// What a retouch stroke reads.
enum RetouchInput {
  /// The result of all earlier strokes of this layer and the layers below, like "Current & Below"
  /// in Photoshop.
  layerBelow,

  /// `Tap.retouched` of the snapshot document (history brush).
  snapshot,
}

/// Clone and heal: offset from the target to the sampled source, in canonical pixels.
@immutable
final class OffsetToolData extends ToolData implements ScalableToolData {
  final Vec2 offset;
  const OffsetToolData(this.offset);

  @override
  ToolData scaled(double sx, double sy) =>
      OffsetToolData(Vec2(offset.x * sx, offset.y * sy));

  @override
  bool operator ==(Object other) =>
      other is OffsetToolData && other.offset == offset;

  @override
  int get hashCode => offset.hashCode;
}

/// Spot heal: the source is searched after the stroke is committed, then written back.
///
/// A null [offset] means not found yet, as in strokes migrated from v1.
@immutable
final class SpotHealData extends ToolData implements ScalableToolData {
  final Vec2? offset;
  const SpotHealData({this.offset});

  static const pending = SpotHealData();

  bool get isPending => offset == null;

  @override
  ToolData scaled(double sx, double sy) => offset == null
      ? this
      : SpotHealData(offset: Vec2(offset!.x * sx, offset!.y * sy));

  @override
  bool operator ==(Object other) =>
      other is SpotHealData && other.offset == offset;

  @override
  int get hashCode => offset.hashCode;
}

/// History brush: reads snapshot [snapshotId] at the same position.
///
/// Null means the snapshot is missing, as in strokes migrated from v1, which never saved any. The
/// stroke then has no effect, and the UI reports the missing snapshot.
@immutable
final class HistoryToolData extends ToolData {
  final NodeId? snapshotId;
  const HistoryToolData({this.snapshotId});

  @override
  bool operator ==(Object other) =>
      other is HistoryToolData && other.snapshotId == snapshotId;

  @override
  int get hashCode => snapshotId.hashCode;
}

/// Data side of a retouch tool that copies content: tool id, version, input, codec of the tool
/// data.
abstract class RetouchTool {
  const RetouchTool();

  String get toolId;

  /// The `toolV` in files. A stroke with a higher version becomes [UnknownRetouchStroke] and is
  /// kept verbatim.
  int get version;
  RetouchInput get input;

  /// Reads the `data` object. Throws [FormatException] when it is unreadable.
  ToolData decodeData(JsonReader r);

  Map<String, Object?> encodeData(ToolData d);
}

abstract class _OffsetTool extends RetouchTool {
  const _OffsetTool();
  @override
  int get version => 1;
  @override
  RetouchInput get input => RetouchInput.layerBelow;

  @override
  ToolData decodeData(JsonReader r) => OffsetToolData(r.vec2('offset'));

  @override
  Map<String, Object?> encodeData(ToolData d) => {
    'offset': vec2Json((d as OffsetToolData).offset),
  };
}

final class CloneTool extends _OffsetTool {
  const CloneTool();
  @override
  String get toolId => 'clone';
}

final class HealTool extends _OffsetTool {
  const HealTool();
  @override
  String get toolId => 'heal';
}

final class SpotHealTool extends RetouchTool {
  const SpotHealTool();
  @override
  String get toolId => 'spotHeal';
  @override
  int get version => 1;
  @override
  RetouchInput get input => RetouchInput.layerBelow;

  @override
  ToolData decodeData(JsonReader r) {
    final state = r.str('autoSource');
    return switch (state) {
      'pending' => SpotHealData.pending,
      'resolved' => SpotHealData(offset: r.vec2('offset')),
      _ => throw FormatException('autoSource has an unknown value: $state'),
    };
  }

  @override
  Map<String, Object?> encodeData(ToolData d) {
    final o = (d as SpotHealData).offset;
    return o == null
        ? {'autoSource': 'pending'}
        : {'autoSource': 'resolved', 'offset': vec2Json(o)};
  }
}

final class HistoryTool extends RetouchTool {
  const HistoryTool();
  @override
  String get toolId => 'history';
  @override
  int get version => 1;
  @override
  RetouchInput get input => RetouchInput.snapshot;

  @override
  ToolData decodeData(JsonReader r) {
    final s = r.strOrNull('snapshot');
    if (s == null) return const HistoryToolData();
    final id = NodeId(s);
    if (!id.isValid || id.prefix != NodeId.snapshot) {
      throw FormatException('invalid snapshot id: $s');
    }
    return HistoryToolData(snapshotId: id);
  }

  @override
  Map<String, Object?> encodeData(ToolData d) {
    final id = (d as HistoryToolData).snapshotId;
    return {if (id != null) 'snapshot': id.value};
  }
}

const retouchTools = <RetouchTool>[
  CloneTool(),
  HealTool(),
  SpotHealTool(),
  HistoryTool(),
];

RetouchTool? retouchToolById(String toolId) {
  for (final t in retouchTools) {
    if (t.toolId == toolId) return t;
  }
  return null;
}
