import 'package:flutter/foundation.dart';

import 'purpose_table.dart';
import 'render_graph.dart';

/// 清单里的一个节点
@immutable
class ManifestNode {
  final String id;
  final NodeKind kind;
  final int fp;
  const ManifestNode(this.id, this.kind, this.fp);

  @override
  bool operator ==(Object other) =>
      other is ManifestNode &&
      id == other.id &&
      kind == other.kind &&
      fp == other.fp;

  @override
  int get hashCode => Object.hash(id, kind, fp);

  @override
  String toString() => '$kind($id, fp=$fp)';
}

/// 一次渲染实际执行了哪些节点（每次渲染都返回）
///
/// 契约：同一份文档在 viewport / export / histogram / colorPicker / thumbnail / aiInput
/// 下，除 [lod]、[region]（以及导出独有的 [outputStages]）外完全相同，见 [sameGraphAs]
@immutable
class PassManifest {
  final Purpose purpose;

  /// 渲染图（截断之前）的指纹
  final int graphFp;
  final List<ManifestNode> nodes;
  final Tap tap;

  /// 渲染分辨率（几何之前的工作尺寸）
  final ({int width, int height}) lod;

  /// 区域：阶段 4 只有整图
  final String region;

  /// 导出阶段（不属于渲染图）：例如 `['superResolution', 'watermark', 'encode:png']`
  final List<String> outputStages;

  const PassManifest({
    required this.purpose,
    required this.graphFp,
    required this.nodes,
    required this.tap,
    required this.lod,
    this.region = 'whole',
    this.outputStages = const [],
  });

  /// 结构是否一致：只比渲染图、节点和截断点
  bool sameGraphAs(PassManifest other) =>
      graphFp == other.graphFp &&
      tap == other.tap &&
      listEquals(nodes, other.nodes);

  PassManifest withOutputStages(List<String> stages) => PassManifest(
    purpose: purpose,
    graphFp: graphFp,
    nodes: nodes,
    tap: tap,
    lod: lod,
    region: region,
    outputStages: List.unmodifiable(stages),
  );

  @override
  String toString() =>
      'PassManifest($purpose, tap=$tap, lod=${lod.width}x${lod.height}, '
      'nodes=$nodes${outputStages.isEmpty ? '' : ', output=$outputStages'})';
}
