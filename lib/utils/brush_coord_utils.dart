import 'dart:ui';

import '../core/geometry/geometry_chain.dart';
import '../core/geometry/vec.dart';
import '../core/geometry/view_transform.dart';
import '../core/models/crop_params.dart';
import '../core/models/geometry_adapter.dart';

// 这三个函数是转调 GeometryChain 的 shim，只含方向和裁剪框（不含镜头、透视），
// 保留签名供旧测试使用，阶段 5c 删除。像素画笔 overlay 直接用 [GeometryChain]：
// 它们的 marks 在镜头校正后、透视之前的空间，换算要经过透视的逆

GeometryChain _chain(CropParams crop, int w, int h) =>
    GeometryChain.of(SourceInfo(w, h), crop.geometry);

/// 屏幕坐标（相对 imageDisplaySize）→ 归一化源图坐标 [0..1]
///
/// [screen] 相对 [imageDisplaySize] 的像素坐标；落在显示区外时钳到边缘
Offset screenToSourceNorm({
  required Offset screen,
  required Size imageDisplaySize,
  required CropParams crop,
  required int sourceWidth,
  required int sourceHeight,
}) {
  final chain = _chain(crop, sourceWidth, sourceHeight);
  final view = ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: imageDisplaySize,
  );
  final n = view.displayToOutputNorm(screen);
  final s = chain.mapNorm(
    Vec2(n.dx.clamp(0.0, 1.0), n.dy.clamp(0.0, 1.0)),
    from: GeoSpace.output,
    to: GeoSpace.canonical,
  )!;
  return s.toOffset();
}

/// 归一化源图坐标 [0..1] → 屏幕坐标（相对 imageDisplaySize）
Offset sourceToScreenNorm({
  required Offset src,
  required Size imageDisplaySize,
  required CropParams crop,
  required int sourceWidth,
  required int sourceHeight,
}) {
  final chain = _chain(crop, sourceWidth, sourceHeight);
  final view = ViewTransform(
    outputSize: chain.sizeOf(GeoSpace.output),
    displaySize: imageDisplaySize,
  );
  final o = chain.mapNorm(
    Vec2.fromOffset(src),
    from: GeoSpace.canonical,
    to: GeoSpace.output,
  )!;
  return view.outputNormToDisplay(o.toOffset());
}

/// 源图归一化半径（相对源图宽度）→ 屏幕像素半径
double sourceRadiusToScreen({
  required double r,
  required Offset srcCenter,
  required Size imageDisplaySize,
  required CropParams crop,
  required int sourceWidth,
  required int sourceHeight,
}) {
  final a = sourceToScreenNorm(
    src: srcCenter,
    imageDisplaySize: imageDisplaySize,
    crop: crop,
    sourceWidth: sourceWidth,
    sourceHeight: sourceHeight,
  );
  final b = sourceToScreenNorm(
    src: srcCenter + Offset(r, 0),
    imageDisplaySize: imageDisplaySize,
    crop: crop,
    sourceWidth: sourceWidth,
    sourceHeight: sourceHeight,
  );
  return (b - a).distance;
}
