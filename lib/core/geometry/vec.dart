import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';

/// 2D point or vector. Used throughout the geometry code; convert to [Offset] only at the UI.
@immutable
final class Vec2 {
  final double x;
  final double y;

  const Vec2(this.x, this.y);

  static const zero = Vec2(0, 0);

  factory Vec2.fromOffset(Offset o) => Vec2(o.dx, o.dy);

  Offset toOffset() => Offset(x, y);

  Vec2 operator +(Vec2 o) => Vec2(x + o.x, y + o.y);
  Vec2 operator -(Vec2 o) => Vec2(x - o.x, y - o.y);
  Vec2 operator -() => Vec2(-x, -y);
  Vec2 operator *(double s) => Vec2(x * s, y * s);

  double dot(Vec2 o) => x * o.x + y * o.y;
  double get length => math.sqrt(x * x + y * y);
  double distanceTo(Vec2 o) => (this - o).length;
  bool get isFinite => x.isFinite && y.isFinite;

  @override
  bool operator ==(Object other) =>
      other is Vec2 && other.x == x && other.y == y;

  @override
  int get hashCode => Object.hash(x, y);

  @override
  String toString() => 'Vec2(${x.toStringAsFixed(4)}, ${y.toStringAsFixed(4)})';
}

/// Row-major 2×2 matrix (a, b; c, d).
@immutable
final class Mat2 {
  final double a, b, c, d;

  const Mat2(this.a, this.b, this.c, this.d);

  static const identity = Mat2(1, 0, 0, 1);

  /// Outer product u vᵀ.
  factory Mat2.outer(Vec2 u, Vec2 v) =>
      Mat2(u.x * v.x, u.x * v.y, u.y * v.x, u.y * v.y);

  double get det => a * d - b * c;

  Vec2 transform(Vec2 p) => Vec2(a * p.x + b * p.y, c * p.x + d * p.y);

  Mat2 operator *(Mat2 o) => Mat2(
    a * o.a + b * o.c,
    a * o.b + b * o.d,
    c * o.a + d * o.c,
    c * o.b + d * o.d,
  );

  Mat2 operator +(Mat2 o) => Mat2(a + o.a, b + o.b, c + o.c, d + o.d);

  Mat2 scale(double s) => Mat2(a * s, b * s, c * s, d * s);

  /// Null when singular.
  Mat2? inverse() {
    final k = det;
    if (k == 0 || !k.isFinite) return null;
    return Mat2(d / k, -b / k, -c / k, a / k);
  }

  @override
  bool operator ==(Object other) =>
      other is Mat2 &&
      other.a == a &&
      other.b == b &&
      other.c == c &&
      other.d == d;

  @override
  int get hashCode => Object.hash(a, b, c, d);

  @override
  String toString() => 'Mat2($a, $b; $c, $d)';
}

/// Integer size in pixels.
@immutable
final class Size2i {
  final int width;
  final int height;

  const Size2i(this.width, this.height);

  @override
  bool operator ==(Object other) =>
      other is Size2i && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(width, height);

  @override
  String toString() => 'Size2i($width×$height)';
}
