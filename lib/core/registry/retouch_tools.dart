import 'package:flutter/foundation.dart';

import '../document/edit_document.dart' show ScalableToolData;
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../geometry/vec.dart';
import 'json_support.dart';

/// 修饰笔画读哪里（§3.1.5 ④）
enum RetouchInput {
  /// 本层之前所有笔画的结果 + 下层（PS 的「当前和下方」，Q6）
  layerBelow,

  /// 快照文档的 `Tap.retouched`（H1）
  snapshot,
}

/// 仿制、修复：取样源相对目标的偏移（C 像素）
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

/// 污点修复：提交时（`resolveOnCommit`）自动选定源点并写回。[offset] 为 null 表示还没选
/// （v1 迁移来的笔画是这样，第一次渲染时选定，下次提交时写回）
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

/// H1 历史修饰画笔：读快照 [snapshotId] 的同一位置。null = 快照缺失（v1 迁移来的笔画，
/// v1 从来没存过快照），渲染时不生效，UI 提示「快照缺失」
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

/// 扩展点 ④（§3.1.5）：复制内容类的修饰工具。阶段 5a 只有数据侧（工具 id、版本、输入、
/// 工具数据的编解码）；取样足迹、halo、shader、绘制、提交时解析、overlay 在 5b 加
abstract class RetouchTool {
  const RetouchTool();

  String get toolId;

  /// 文件里的 `toolV`。读到比它大的版本时这一笔变成 [UnknownRetouchStroke]，原样保留
  int get version;
  RetouchInput get input;

  /// 读 `data` 对象。读不懂时抛 [FormatException]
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
      _ => throw FormatException('autoSource 是未知的值：$state'),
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
      throw FormatException('snapshot id 无效：$s');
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
