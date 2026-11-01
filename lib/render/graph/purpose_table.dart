import 'package:flutter/foundation.dart';

import '../../brushes/brush_manifest.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/crop_params.dart';
import '../../core/models/lens_correction_params.dart';

/// 截断点：一个用途只能截掉渲染图末尾的一段，不能挖掉中间的 pass
enum Tap {
  /// 像素画笔合成之后、透视之前（旧顺序；阶段 5b 起换成 `retouched`）
  composed,

  /// 整条管线的结果
  full,
}

/// 一次渲染为谁服务。用途决定截断点、渲染哪份文档、LOD 规则和缓存，调用方不能改；
/// 调用方只能选区域和（规则允许时）LOD
enum Purpose {
  viewport,
  export,
  thumbnail,
  histogram,
  colorPicker,
  aiInput,
  samGuide,
  smartRegionGuide,
  historySnapshot,
  cropEditor,
  compareBefore,
}

/// LOD 规则
sealed class LodRule {
  const LodRule();
}

/// 源图全尺寸
final class LodFull extends LodRule {
  const LodFull();
}

/// 长边不超过 [maxEdge]（源图更小时用源图尺寸）
final class LodMaxEdge extends LodRule {
  final int maxEdge;
  const LodMaxEdge(this.maxEdge);
}

/// 由调用方给出（显示尺寸、缩略图尺寸、读回尺寸等）
final class LodByCaller extends LodRule {
  const LodByCaller();
}

enum CachePolicy {
  /// 调用方持有的执行器缓存跨次复用
  shared,

  /// 每次渲染都从头算，不读写任何缓存
  none,
}

@immutable
class PurposeSpec {
  final Tap tap;

  /// 渲染哪份文档：同一份文档、或由它派生的「另一份文档」（裁剪编辑、对比原图……）
  final AdjustmentParams Function(AdjustmentParams doc) document;

  /// 结果所在的空间（按派生之后的文档）
  final GeoSpace Function(AdjustmentParams doc) space;
  final LodRule lod;
  final CachePolicy cache;

  /// 渲染之后还有导出阶段（超分 → 水印 → 编码），写进清单
  final bool exportStages;

  const PurposeSpec({
    required this.tap,
    required this.document,
    required this.space,
    required this.lod,
    required this.cache,
    this.exportStages = false,
  });
}

AdjustmentParams _same(AdjustmentParams doc) => doc;
GeoSpace _output(AdjustmentParams doc) => GeoSpace.output;

/// 裁剪编辑：去掉整个 crop（方向 / 拉直 / 翻转由显示矩阵完成，裁剪框由 overlay 画），
/// 镜头和透视照常渲染：裁剪框在透视之后的空间，画面也必须是透视之后的
AdjustmentParams _withoutCrop(AdjustmentParams doc) =>
    doc.copyWith(crop: CropParams.identity);
GeoSpace _perspectiveCorrected(AdjustmentParams doc) =>
    GeoSpace.perspectiveCorrected;

AdjustmentParams _original(AdjustmentParams doc) => AdjustmentParams.neutral;
GeoSpace _canonical(AdjustmentParams doc) => GeoSpace.canonical;

bool _hasPixelMarks(AdjustmentParams doc) =>
    brushManifests.any((m) => m.hasMarks(doc));

/// SAM / 智能选区的 guide（旧顺序下的过渡定义，阶段 5b 换成 `retouched`）：
/// - 有像素画笔：整份文档截到 [Tap.composed]，在镜头校正之后的空间（画笔在那里合成）；
/// - 没有：只做 develop（不降噪、不做镜头），在 C 中，选区跟着内容走
AdjustmentParams _guideDocument(AdjustmentParams doc) => _hasPixelMarks(doc)
    ? doc
    : doc.copyWith(
        denoiseLuma: 0,
        denoiseColor: 0,
        lensCorrection: const LensCorrectionParams(),
      );
GeoSpace _guideSpace(AdjustmentParams doc) =>
    _hasPixelMarks(doc) ? GeoSpace.lensCorrected : GeoSpace.canonical;

/// 历史画笔的取样源：完整管线，但不裁剪
AdjustmentParams _historySnapshotDocument(AdjustmentParams doc) =>
    doc.copyWith(crop: CropParams.identity);

/// 用途表：写死，调用方不能改
const Map<Purpose, PurposeSpec> purposeTable = {
  Purpose.viewport: PurposeSpec(
    tap: Tap.full,
    document: _same,
    space: _output,
    lod: LodByCaller(),
    cache: CachePolicy.shared,
  ),
  Purpose.export: PurposeSpec(
    tap: Tap.full,
    document: _same,
    space: _output,
    lod: LodFull(),
    cache: CachePolicy.none,
    exportStages: true,
  ),
  Purpose.thumbnail: PurposeSpec(
    tap: Tap.full,
    document: _same,
    space: _output,
    lod: LodByCaller(),
    cache: CachePolicy.shared,
  ),
  Purpose.histogram: PurposeSpec(
    tap: Tap.full,
    document: _same,
    space: _output,
    lod: LodByCaller(),
    cache: CachePolicy.shared,
  ),
  Purpose.colorPicker: PurposeSpec(
    tap: Tap.full,
    document: _same,
    space: _output,
    lod: LodByCaller(),
    cache: CachePolicy.shared,
  ),
  Purpose.aiInput: PurposeSpec(
    tap: Tap.full,
    document: _same,
    space: _output,
    lod: LodFull(),
    cache: CachePolicy.none,
  ),
  Purpose.samGuide: PurposeSpec(
    tap: Tap.composed,
    document: _guideDocument,
    space: _guideSpace,
    lod: LodMaxEdge(1024),
    cache: CachePolicy.none,
  ),
  Purpose.smartRegionGuide: PurposeSpec(
    tap: Tap.composed,
    document: _guideDocument,
    space: _guideSpace,
    lod: LodMaxEdge(1280),
    cache: CachePolicy.none,
  ),
  Purpose.historySnapshot: PurposeSpec(
    tap: Tap.full,
    document: _historySnapshotDocument,
    space: _perspectiveCorrected,
    lod: LodFull(),
    cache: CachePolicy.none,
  ),
  Purpose.cropEditor: PurposeSpec(
    tap: Tap.full,
    document: _withoutCrop,
    space: _perspectiveCorrected,
    lod: LodByCaller(),
    cache: CachePolicy.shared,
  ),
  Purpose.compareBefore: PurposeSpec(
    tap: Tap.full,
    document: _original,
    space: _canonical,
    lod: LodByCaller(),
    cache: CachePolicy.shared,
  ),
};

extension PurposeSpecOf on Purpose {
  PurposeSpec get spec => purposeTable[this]!;
}
