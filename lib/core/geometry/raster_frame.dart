import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import 'vec.dart';

/// Pixel index → continuous coordinate: pixel i covers [i, i + 1) and has its center at i + 0.5.
///
/// The only place that may write "+ 0.5". `FlutterFragCoord()` and the texel centers of `texture()`
/// follow the same convention, so shaders need no correction.
double pixelCenter(int i) => i + 0.5;

/// The area a bitmap covers in a continuous coordinate space.
///
/// [extent] is an axis-aligned rectangle of that space, the bitmap has [width]×[height] pixels, and
/// `u = (x − x0) · w / (x1 − x0)`. Each axis has its own scale, which absorbs rounded sizes, for
/// example of a proxy with `extent = [0, W] × [0, H]` and `Wp × Hp` pixels.
@immutable
final class RasterFrame {
  final Rect extent;
  final int width;
  final int height;

  const RasterFrame(this.extent, this.width, this.height);

  /// A [width]×[height] bitmap that covers `[0, spaceW] × [0, spaceH]`.
  factory RasterFrame.covering(
    double spaceW,
    double spaceH,
    int width,
    int height,
  ) => RasterFrame(Rect.fromLTWH(0, 0, spaceW, spaceH), width, height);

  double get _sx => width / extent.width;
  double get _sy => height / extent.height;

  /// Converts space coordinates to continuous pixel coordinates (pixel i covers [i, i + 1)).
  Vec2 toPixel(Vec2 p) =>
      Vec2((p.x - extent.left) * _sx, (p.y - extent.top) * _sy);

  /// Components of [toPixel], to avoid allocations in pixel loops.
  double toPixelX(double x) => (x - extent.left) * _sx;
  double toPixelY(double y) => (y - extent.top) * _sy;

  /// x or y of the center of pixel i in the space, to avoid allocations in pixel loops.
  double centerX(int i) => extent.left + pixelCenter(i) / _sx;
  double centerY(int j) => extent.top + pixelCenter(j) / _sy;

  /// Sample position for bilinear interpolation, where pixel centers are integers. By component.
  double sampleIndexX(double x) => toPixelX(x) - pixelCenter(0);
  double sampleIndexY(double y) => toPixelY(y) - pixelCenter(0);

  /// Converts continuous pixel coordinates to space coordinates.
  Vec2 fromPixel(Vec2 u) =>
      Vec2(extent.left + u.x / _sx, extent.top + u.y / _sy);

  /// Center of pixel (i, j) in the space.
  Vec2 centerOf(int i, int j) => fromPixel(Vec2(pixelCenter(i), pixelCenter(j)));

  /// Like [centerOf], with fractional indices.
  Vec2 centerOfIndex(double i, double j) =>
      fromPixel(Vec2(i + pixelCenter(0), j + pixelCenter(0)));

  /// Converts space coordinates to a sample position where pixel centers are integers (bilinear
  /// input).
  Vec2 toSampleIndex(Vec2 p) {
    final u = toPixel(p);
    return Vec2(u.x - pixelCenter(0), u.y - pixelCenter(0));
  }

  /// Index of the pixel that contains [p], null outside the bitmap.
  (int, int)? pixelAt(Vec2 p) {
    final u = toPixel(p);
    final i = u.x.floor(), j = u.y.floor();
    if (i < 0 || j < 0 || i >= width || j >= height) return null;
    return (i, j);
  }

  /// Converts a length in the space to pixels, with the scale of the x axis.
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
