import 'package:flutter/foundation.dart';

/// Perspective correction by four corner offsets.
///
/// Only the offsets [topLeft] to [bottomLeft] are stored, normalized and relative to the original
/// corners. The horizontal and vertical sliders ([fromKeystone]) make trapezoids; other shapes,
/// such as those of older versions, count as custom corners and are rendered as they are.
@immutable
class PerspectiveParams {
  /// Corner offsets, normalized: top left, top right, bottom right, bottom left.
  final double topLeftX;
  final double topLeftY;
  final double topRightX;
  final double topRightY;
  final double bottomRightX;
  final double bottomRightY;
  final double bottomLeftX;
  final double bottomLeftY;

  const PerspectiveParams({
    this.topLeftX = 0.0,
    this.topLeftY = 0.0,
    this.topRightX = 0.0,
    this.topRightY = 0.0,
    this.bottomRightX = 0.0,
    this.bottomRightY = 0.0,
    this.bottomLeftX = 0.0,
    this.bottomLeftY = 0.0,
  });

  static const identity = PerspectiveParams();

  bool get isIdentity =>
      topLeftX == 0.0 &&
      topLeftY == 0.0 &&
      topRightX == 0.0 &&
      topRightY == 0.0 &&
      bottomRightX == 0.0 &&
      bottomRightY == 0.0 &&
      bottomLeftX == 0.0 &&
      bottomLeftY == 0.0;

  /// The four source points, normalized.
  List<({double x, double y})> get sourceQuad => [
    (x: 0.0 + topLeftX, y: 0.0 + topLeftY),
    (x: 1.0 + topRightX, y: 0.0 + topRightY),
    (x: 1.0 + bottomRightX, y: 1.0 + bottomRightY),
    (x: 0.0 + bottomLeftX, y: 1.0 + bottomLeftY),
  ];

  /// The four target points, normalized: the unit square.
  static const destQuad = [
    (x: 0.0, y: 0.0),
    (x: 1.0, y: 0.0),
    (x: 1.0, y: 1.0),
    (x: 0.0, y: 1.0),
  ];

  /// Inset of each end of the narrowed edge at slider value ±60, normalized. The edge then has half
  /// its length.
  static const double _maxInset = 0.25;
  static const double _sliderMax = 60.0;

  /// Makes the trapezoid of the horizontal and vertical sliders, each −60 to 60.
  ///
  /// - vertical > 0 insets the top corners, which widens the top of the output and corrects lines
  ///   that converge upward; < 0 insets the bottom corners
  /// - horizontal > 0 insets the right corners, < 0 the left ones
  ///
  /// Edges only move inward, so nothing outside the photo is sampled.
  factory PerspectiveParams.fromKeystone({
    double horizontal = 0.0,
    double vertical = 0.0,
  }) {
    double inset(double v) =>
        (v / _sliderMax).clamp(-1.0, 1.0) * _maxInset;
    final v = inset(vertical), h = inset(horizontal);
    final top = v > 0 ? v : 0.0, bottom = v < 0 ? -v : 0.0;
    final right = h > 0 ? h : 0.0, left = h < 0 ? -h : 0.0;
    // Avoid writing -0.0 to sidecars.
    double neg(double x) => x == 0 ? 0.0 : -x;
    return PerspectiveParams(
      topLeftX: top,
      topRightX: neg(top),
      bottomLeftX: bottom,
      bottomRightX: neg(bottom),
      topLeftY: left,
      bottomLeftY: neg(left),
      topRightY: right,
      bottomRightY: neg(right),
    );
  }

  /// Slider values of the corners, or null for custom corners. (0, 0) for the identity.
  ({double horizontal, double vertical})? get keystone {
    const eps = 1e-9;
    bool zero(double v) => v.abs() < eps;
    // Both ends of an edge are inset by the same amount.
    if (!zero(topLeftX + topRightX) ||
        !zero(bottomLeftX + bottomRightX) ||
        !zero(topLeftY + bottomLeftY) ||
        !zero(topRightY + bottomRightY)) {
      return null;
    }
    final top = topLeftX, bottom = bottomLeftX;
    final left = topLeftY, right = topRightY;
    // Only inward, and only one edge of each opposite pair.
    if (top < -eps || bottom < -eps || left < -eps || right < -eps) return null;
    if (!zero(top) && !zero(bottom)) return null;
    if (!zero(left) && !zero(right)) return null;
    final v = (zero(top) ? -bottom : top) / _maxInset * _sliderMax;
    final h = (zero(right) ? -left : right) / _maxInset * _sliderMax;
    if (v.abs() > _sliderMax + 1e-6 || h.abs() > _sliderMax + 1e-6) return null;
    return (horizontal: h, vertical: v);
  }

  /// Whether the corners cannot be expressed by the sliders, as in files of older versions.
  bool get isCustom => keystone == null;

  PerspectiveParams copyWith({
    double? topLeftX,
    double? topLeftY,
    double? topRightX,
    double? topRightY,
    double? bottomRightX,
    double? bottomRightY,
    double? bottomLeftX,
    double? bottomLeftY,
  }) =>
      PerspectiveParams(
        topLeftX: topLeftX ?? this.topLeftX,
        topLeftY: topLeftY ?? this.topLeftY,
        topRightX: topRightX ?? this.topRightX,
        topRightY: topRightY ?? this.topRightY,
        bottomRightX: bottomRightX ?? this.bottomRightX,
        bottomRightY: bottomRightY ?? this.bottomRightY,
        bottomLeftX: bottomLeftX ?? this.bottomLeftX,
        bottomLeftY: bottomLeftY ?? this.bottomLeftY,
      );

  /// Changes the horizontal slider. Custom corners are replaced, with the other slider at 0.
  PerspectiveParams withHorizontalKeystone(double degrees) =>
      PerspectiveParams.fromKeystone(
        horizontal: degrees,
        vertical: currentVertical(),
      );

  PerspectiveParams withVerticalKeystone(double degrees) =>
      PerspectiveParams.fromKeystone(
        horizontal: currentHorizontal(),
        vertical: degrees,
      );

  /// Value of the horizontal slider, 0 for custom corners.
  double currentHorizontal() => keystone?.horizontal ?? 0.0;

  /// Value of the vertical slider, 0 for custom corners.
  double currentVertical() => keystone?.vertical ?? 0.0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PerspectiveParams &&
          topLeftX == other.topLeftX &&
          topLeftY == other.topLeftY &&
          topRightX == other.topRightX &&
          topRightY == other.topRightY &&
          bottomRightX == other.bottomRightX &&
          bottomRightY == other.bottomRightY &&
          bottomLeftX == other.bottomLeftX &&
          bottomLeftY == other.bottomLeftY;

  @override
  int get hashCode => Object.hashAll([
    topLeftX,
    topLeftY,
    topRightX,
    topRightY,
    bottomRightX,
    bottomRightY,
    bottomLeftX,
    bottomLeftY,
  ]);

  Map<String, dynamic> toJson() => {
    'topLeftX': topLeftX,
    'topLeftY': topLeftY,
    'topRightX': topRightX,
    'topRightY': topRightY,
    'bottomRightX': bottomRightX,
    'bottomRightY': bottomRightY,
    'bottomLeftX': bottomLeftX,
    'bottomLeftY': bottomLeftY,
  };

  factory PerspectiveParams.fromJson(Map<String, dynamic> j) {
    double d(String k) => (j[k] as num?)?.toDouble() ?? 0.0;
    return PerspectiveParams(
      topLeftX: d('topLeftX'),
      topLeftY: d('topLeftY'),
      topRightX: d('topRightX'),
      topRightY: d('topRightY'),
      bottomRightX: d('bottomRightX'),
      bottomRightY: d('bottomRightY'),
      bottomLeftX: d('bottomLeftX'),
      bottomLeftY: d('bottomLeftY'),
    );
  }
}
