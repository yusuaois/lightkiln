import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../geometry/geometry_chain.dart';
import '../geometry/vec.dart';
import 'geometry_adapter.dart';

@immutable
class CropParams {
  /// 裁剪框 归一化坐标 [0..1]
  final double x;
  final double y;
  final double width;
  final double height;

  /// 90° 增量旋转 0/1/2/3 -> 0°/90° CW/180°/270° CW
  final int orientation;

  /// 拉直微调 [-45..+45]
  final double straighten;

  /// 翻转
  final bool flipH;
  final bool flipV;

  const CropParams({
    this.x = 0.0,
    this.y = 0.0,
    this.width = 1.0,
    this.height = 1.0,
    this.orientation = 0,
    this.straighten = 0.0,
    this.flipH = false,
    this.flipV = false,
  });

  static const identity = CropParams();

  bool get isIdentity =>
      x == 0.0 &&
      y == 0.0 &&
      width == 1.0 &&
      height == 1.0 &&
      orientation == 0 &&
      straighten == 0.0 &&
      !flipH &&
      !flipV;

  /// "源图像被 orientation 转过之后" 的纵横比相对于原始的关系
  /// 0/2 = 横竖比不变；1/3 = 倒置
  bool get orientationSwapsAxes => orientation % 2 == 1;

  // ── 以下换算函数是转调 GeometryChain 的 shim（只含方向和裁剪框，不含镜头、透视），
  // 保留签名供旧代码和旧测试使用，阶段 5c 删除。新代码直接用 GeometryChain ──

  GeometryChain _chain(int srcW, int srcH) =>
      GeometryChain.of(SourceInfo(srcW, srcH), geometry);

  /// 逆裁剪：输出像素索引 → 全图连续坐标（像素中心约定，双线性插值用）
  ///
  /// [ox]/[oy] 输出像素索引，[outW]/[outH] 输出位图尺寸
  /// [srcW]/[srcH] 原始全图尺寸
  (double, double) inverseMap(
    double ox,
    double oy,
    int outW,
    int outH,
    int srcW,
    int srcH,
  ) {
    final chain = _chain(srcW, srcH);
    final o = chain.frameOf(GeoSpace.output, outW, outH).centerOfIndex(ox, oy);
    final c = chain.map(o, from: GeoSpace.output, to: GeoSpace.canonical)!;
    return (c.x, c.y);
  }

  /// 输出归一化坐标 [0..1] → 全图归一化坐标 [0..1]
  (double, double) outputToSourceNorm(
    double nx,
    double ny,
    int srcW,
    int srcH,
  ) {
    if (isIdentity) return (nx, ny);
    final c = _chain(srcW, srcH).mapNorm(
      Vec2(nx, ny),
      from: GeoSpace.output,
      to: GeoSpace.canonical,
    )!;
    return (c.x, c.y);
  }

  /// [outputToSourceNorm] 的 Offset 便捷版本
  ui.Offset outputToSourceOffset(ui.Offset seed, int srcW, int srcH) {
    final (sx, sy) = outputToSourceNorm(seed.dx, seed.dy, srcW, srcH);
    return ui.Offset(sx, sy);
  }

  /// 正向变换：归一化源图坐标 [0..1] → 归一化输出坐标 [0..1]
  (double, double) forwardToOutputNorm(
    double sx,
    double sy,
    int srcW,
    int srcH,
  ) {
    if (isIdentity) return (sx, sy);
    final o = _chain(srcW, srcH).mapNorm(
      Vec2(sx, sy),
      from: GeoSpace.canonical,
      to: GeoSpace.output,
    )!;
    return (o.x, o.y);
  }

  /// 在裁剪下，输出画面的布局纵横比（取自 GeometryChain 的输出尺寸）
  double outAspectFor(double srcW, double srcH) {
    final out = _chain(srcW.round(), srcH.round()).outputSize;
    return out.width / out.height;
  }

  CropParams copyWith({
    double? x,
    double? y,
    double? width,
    double? height,
    int? orientation,
    double? straighten,
    bool? flipH,
    bool? flipV,
  }) => CropParams(
    x: x ?? this.x,
    y: y ?? this.y,
    width: width ?? this.width,
    height: height ?? this.height,
    orientation: orientation ?? this.orientation,
    straighten: straighten ?? this.straighten,
    flipH: flipH ?? this.flipH,
    flipV: flipV ?? this.flipV,
  );

  /// 锁定纵横比时围绕中心
  CropParams resizeKeepingAspectRatio(
    double sourceAspectRatio, {
    required double newWidth,
    required double targetAspect,
  }) {
    final newHeight = (newWidth * sourceAspectRatio) / targetAspect;
    final cx = x + width / 2;
    final cy = y + height / 2;
    var nx = cx - newWidth / 2;
    var ny = cy - newHeight / 2;
    nx = nx.clamp(0.0, 1.0 - newWidth);
    ny = ny.clamp(0.0, 1.0 - newHeight);
    return CropParams(x: nx, y: ny, width: newWidth, height: newHeight);
  }

  Map<String, dynamic> toJson() => {
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'orientation': orientation,
    'straighten': straighten,
    'flipH': flipH,
    'flipV': flipV,
  };

  factory CropParams.fromJson(Map<String, dynamic> j) => CropParams(
    x: (j['x'] as num?)?.toDouble() ?? 0.0,
    y: (j['y'] as num?)?.toDouble() ?? 0.0,
    width: (j['width'] as num?)?.toDouble() ?? 1.0,
    height: (j['height'] as num?)?.toDouble() ?? 1.0,
    orientation: (j['orientation'] as num?)?.toInt() ?? 0,
    straighten: (j['straighten'] as num?)?.toDouble() ?? 0.0,
    flipH: j['flipH'] as bool? ?? false,
    flipV: j['flipV'] as bool? ?? false,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is CropParams &&
          x == other.x &&
          y == other.y &&
          width == other.width &&
          height == other.height &&
          orientation == other.orientation &&
          straighten == other.straighten &&
          flipH == other.flipH &&
          flipV == other.flipV);

  @override
  int get hashCode =>
      Object.hash(x, y, width, height, orientation, straighten, flipH, flipV);
}
