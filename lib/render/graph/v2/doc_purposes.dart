import 'package:flutter/foundation.dart';

import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import 'doc_graph.dart';

/// 渲染的用途（§3.1.6 用途表）：只决定从图的哪里取（tap）和用哪一层（LOD），算法不分用途
enum DocPurpose {
  viewport,
  export,
  thumbnail,
  histogram,
  colorPicker,
  aiInput,
  maskView,

  /// 取样：局部调整之前的画面（调色之后）
  developedSample,
  samGuide,
  smartRegionGuide,
  historySnapshot,
  historyRestoreSource,
  cropEditor,
  compareBefore,
}

/// LOD 规则
sealed class DocLodRule {
  const DocLodRule();
}

/// 输出 LOD 由调用方给（显示 LOD、读回尺寸……）
final class OutLodByCaller extends DocLodRule {
  const OutLodByCaller();
}

/// 输出 LOD 0（全尺寸）
final class OutLodFull extends DocLodRule {
  const OutLodFull();
}

/// 长边不小于 [minEdge] 的最粗输出 LOD（缩略图、直方图）
final class OutLodCoarsest extends DocLodRule {
  final int minEdge;
  const OutLodCoarsest(this.minEdge);
}

/// 规范空间的整图，长边不超过 [maxEdge]（SAM / 智能选区的 guide）
final class CanonMaxEdge extends DocLodRule {
  final int maxEdge;
  const CanonMaxEdge(this.maxEdge);
}

/// 规范空间，跟随请求方（H1 的快照子图：与请求方同一个 frame）
final class CanonByCaller extends DocLodRule {
  const CanonByCaller();
}

@immutable
class DocPurposeSpec {
  /// 截断点（[DocPurpose.maskView] 的局部调整由请求给出）
  final DocTapKind tap;

  /// 渲染哪份文档：同一份，或由它派生的「另一份文档」（裁剪编辑、对比原图）
  final EditDocument Function(EditDocument doc) document;

  /// 结果所在的空间
  final GeoSpace space;
  final DocLodRule lod;

  /// 渲染之后还有导出阶段（超分 → 水印 → 编码），写进清单
  final bool exportStages;

  /// 区域规则：可以只请求输出层的一部分——若干 tile（`DocRenderExecutor.renderTiles`，超清预览）或分批的
  /// 矩形（`DocRenderExecutor.renderRegions`，导出逐块渲染）。其余用途只有整图
  final bool tiles;

  const DocPurposeSpec({
    required this.tap,
    required this.document,
    required this.space,
    required this.lod,
    this.exportStages = false,
    this.tiles = false,
  });
}

EditDocument _same(EditDocument doc) => doc;

/// 裁剪编辑（§3.5.8 / §3.5.9）：去掉整个 crop（方向 / 拉直 / 翻转由显示矩阵完成，裁剪框由
/// overlay 画），镜头和透视照常渲染
EditDocument _withoutCrop(EditDocument doc) => doc.copyWith(
  geometry: doc.geometry.copyWith(orient: OrientGeometry.none, crop: CropBox.full),
);

/// 对比原图：没有任何编辑（与旧管线的 compareBefore 相同，C 里的源图）
EditDocument _original(EditDocument doc) => EditDocument.original(doc.source);

/// 用途表：写死，调用方不能改
const Map<DocPurpose, DocPurposeSpec> docPurposeTable = {
  DocPurpose.viewport: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.export: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodFull(),
    exportStages: true,
    tiles: true,
  ),
  DocPurpose.thumbnail: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodCoarsest(240),
  ),
  DocPurpose.histogram: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodCoarsest(256),
  ),
  DocPurpose.colorPicker: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
  ),
  DocPurpose.aiInput: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
  ),
  DocPurpose.maskView: DocPurposeSpec(
    tap: DocTapKind.mask,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.developedSample: DocPurposeSpec(
    tap: DocTapKind.developed,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.samGuide: DocPurposeSpec(
    tap: DocTapKind.retouched,
    document: _same,
    space: GeoSpace.canonical,
    lod: CanonMaxEdge(1024),
  ),
  DocPurpose.smartRegionGuide: DocPurposeSpec(
    tap: DocTapKind.retouched,
    document: _same,
    space: GeoSpace.canonical,
    lod: CanonMaxEdge(1280),
  ),
  DocPurpose.historySnapshot: DocPurposeSpec(
    tap: DocTapKind.retouched,
    document: _same,
    space: GeoSpace.canonical,
    lod: CanonByCaller(),
  ),
  // 恢复历史画面的源：快照的子文档截到局部调整之后（锐化之前），区域和 LOD 跟着请求方。执行器在请求它的那次渲染里
  // 按矩形算快照的画面，不另起请求；这一行给参照渲染和键的调试用
  DocPurpose.historyRestoreSource: DocPurposeSpec(
    tap: DocTapKind.localsApplied,
    document: _same,
    space: GeoSpace.output,
    lod: OutLodByCaller(),
    tiles: true,
  ),
  DocPurpose.cropEditor: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _withoutCrop,
    space: GeoSpace.perspectiveCorrected,
    lod: OutLodByCaller(),
  ),
  DocPurpose.compareBefore: DocPurposeSpec(
    tap: DocTapKind.full,
    document: _original,
    space: GeoSpace.canonical,
    lod: OutLodByCaller(),
  ),
};

extension DocPurposeSpecOf on DocPurpose {
  DocPurposeSpec get spec => docPurposeTable[this]!;
}
