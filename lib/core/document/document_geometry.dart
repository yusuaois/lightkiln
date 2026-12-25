import 'package:flutter/foundation.dart';

import '../geometry/geometry_chain.dart';
import '../geometry/vec.dart';
import '../models/lens_correction_params.dart';
import '../models/perspective_params.dart';
import 'raw_json.dart';

/// 文档里的几何参数（§3.1.4 的 `geometry`）：镜头 / 透视 / 方向 / 裁剪框
///
/// 持久化的是完整的设置（关掉畸变时系数仍保留、镜头的色差和暗角也在这里），
/// 交给 [GeometryChain] 的是 [params]（只含改变坐标的部分）。
/// 镜头、透视沿用 v1 的值类型（迁移原样复制），编码由 codec_v2 负责
@immutable
final class DocumentGeometry {
  final LensCorrectionParams lens;
  final PerspectiveParams perspective;
  final OrientGeometry orient;
  final CropBox crop;

  /// 读不懂的键（含 lens / perspective / orient / crop 子对象里的）
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const DocumentGeometry({
    this.lens = LensCorrectionParams.neutral,
    this.perspective = PerspectiveParams.identity,
    this.orient = OrientGeometry.none,
    this.crop = CropBox.full,
    JsonExtras? extras,
  }) : _extras = extras;

  static const identity = DocumentGeometry();

  /// 交给 [GeometryChain] 的几何参数。畸变关闭时系数为 0、不缩放；
  /// 色差 / 暗角不改变坐标
  GeometryParams get params => GeometryParams(
    lens: lens.distortionEnabled
        ? LensGeometry(
            k1: lens.distortionK1,
            k2: lens.distortionK2,
            k3: lens.distortionK3,
            k4: lens.distortionK4,
            k5: lens.distortionK5,
            centerX: lens.opticalCenterX,
            centerY: lens.opticalCenterY,
            scale: lens.distortionScale,
          )
        : LensGeometry.none,
    perspective: perspective.isIdentity
        ? PerspectiveGeometry.none
        : PerspectiveGeometry([
            for (final q in perspective.sourceQuad) Vec2(q.x, q.y),
          ]),
    orient: orient,
    crop: crop,
  );

  /// 在 [source] 的网格上构建几何链
  GeometryChain chainFor(SourceInfo source) => GeometryChain.of(source, params);

  DocumentGeometry copyWith({
    LensCorrectionParams? lens,
    PerspectiveParams? perspective,
    OrientGeometry? orient,
    CropBox? crop,
  }) => DocumentGeometry(
    lens: lens ?? this.lens,
    perspective: perspective ?? this.perspective,
    orient: orient ?? this.orient,
    crop: crop ?? this.crop,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is DocumentGeometry &&
          lens == other.lens &&
          perspective == other.perspective &&
          orient == other.orient &&
          crop == other.crop &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(lens, perspective, orient, crop, extras);
}
