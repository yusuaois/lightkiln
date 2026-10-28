import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import 'vec.dart';

/// 像素索引 → 连续坐标：像素 i 覆盖 [i, i+1)，中心在 i + 0.5
///
/// 全项目只允许这一处写「+ 0.5」（§3.1.3「像素中心与归一化」）。S1 确认
/// `FlutterFragCoord()` 和 `texture()` 的纹素中心都遵守同一约定，shader 侧不需要补偿
double pixelCenter(int i) => i + 0.5;

/// 一张位图在某个连续坐标空间里覆盖的区域
///
/// [extent] 是该空间里的轴对齐矩形，位图有 [width]×[height] 个像素。映射只有一种写法：
/// `u = (x − x0) · w / (x1 − x0)`，两个轴的比例各自独立，吸收了尺寸取整
/// （例如代理图 `extent = [0, W] × [0, H]`、像素数 `Wp × Hp`）
@immutable
final class RasterFrame {
  final Rect extent;
  final int width;
  final int height;

  const RasterFrame(this.extent, this.width, this.height);

  /// 覆盖 `[0, spaceW] × [0, spaceH]` 的 [width]×[height] 位图
  factory RasterFrame.covering(
    double spaceW,
    double spaceH,
    int width,
    int height,
  ) => RasterFrame(Rect.fromLTWH(0, 0, spaceW, spaceH), width, height);

  double get _sx => width / extent.width;
  double get _sy => height / extent.height;

  /// 空间坐标 → 位图连续像素坐标（像素 i 覆盖 [i, i+1)）
  Vec2 toPixel(Vec2 p) =>
      Vec2((p.x - extent.left) * _sx, (p.y - extent.top) * _sy);

  /// [toPixel] 的分量版本（逐像素循环里避免分配）
  double toPixelX(double x) => (x - extent.left) * _sx;
  double toPixelY(double y) => (y - extent.top) * _sy;

  /// 像素中心 i 在空间里的 x / y 坐标（逐像素循环里避免分配）
  double centerX(int i) => extent.left + pixelCenter(i) / _sx;
  double centerY(int j) => extent.top + pixelCenter(j) / _sy;

  /// 以「像素中心 = 整数索引」为坐标的采样位置（双线性插值的输入），分量版本
  double sampleIndexX(double x) => toPixelX(x) - pixelCenter(0);
  double sampleIndexY(double y) => toPixelY(y) - pixelCenter(0);

  /// 位图连续像素坐标 → 空间坐标
  Vec2 fromPixel(Vec2 u) =>
      Vec2(extent.left + u.x / _sx, extent.top + u.y / _sy);

  /// 像素 (i, j) 的中心在空间里的位置
  Vec2 centerOf(int i, int j) => fromPixel(Vec2(pixelCenter(i), pixelCenter(j)));

  /// 同 [centerOf]，索引可以是小数（旧接口里用 double 传像素索引）
  Vec2 centerOfIndex(double i, double j) =>
      fromPixel(Vec2(i + pixelCenter(0), j + pixelCenter(0)));

  /// 空间坐标 → 以「像素中心 = 整数索引」为坐标的采样位置（双线性插值的输入）
  Vec2 toSampleIndex(Vec2 p) {
    final u = toPixel(p);
    return Vec2(u.x - pixelCenter(0), u.y - pixelCenter(0));
  }

  /// 包含空间点 [p] 的像素索引；落在位图外返回 null
  (int, int)? pixelAt(Vec2 p) {
    final u = toPixel(p);
    final i = u.x.floor(), j = u.y.floor();
    if (i < 0 || j < 0 || i >= width || j >= height) return null;
    return (i, j);
  }

  /// 空间里的长度 → 位图像素长度（按 x 轴比例）
  double lengthToPixels(double l) => l * _sx;

  @override
  bool operator ==(Object other) =>
      other is RasterFrame &&
      other.extent == extent &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(extent, width, height);

  @override
  String toString() => 'RasterFrame($extent → $width×$height)';
}
