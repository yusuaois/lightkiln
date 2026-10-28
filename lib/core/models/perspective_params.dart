import 'package:flutter/foundation.dart';

/// 透视/梯形校正参数
///
/// 持久化的只有四角偏移：[topLeft]～[bottomLeft] 为归一化坐标偏移（相对原始角）。
/// 「水平 / 垂直」滑块（[fromKeystone]）生成真正的梯形；四角不是这种形状时
/// （例如旧版本滑块的「按轴缩放」，或以后的四角编辑）视为自定义四角，照原样渲染
@immutable
class PerspectiveParams {
  /// 四角偏移（归一化，相对原始角的偏移）
  /// 顺序：左上，右上，右下，左下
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

  /// 四个源点（归一化坐标）
  List<({double x, double y})> get sourceQuad => [
    (x: 0.0 + topLeftX, y: 0.0 + topLeftY),
    (x: 1.0 + topRightX, y: 0.0 + topRightY),
    (x: 1.0 + bottomRightX, y: 1.0 + bottomRightY),
    (x: 0.0 + bottomLeftX, y: 1.0 + bottomLeftY),
  ];

  /// 四个目标点（归一化，矩形）
  static const destQuad = [
    (x: 0.0, y: 0.0),
    (x: 1.0, y: 0.0),
    (x: 1.0, y: 1.0),
    (x: 0.0, y: 1.0),
  ];

  /// 滑块 ±60 对应的单边内收量（归一化）：被收窄的那条边两端各内收这么多，
  /// 到头时该边只剩原长的一半
  static const double _maxInset = 0.25;
  static const double _sliderMax = 60.0;

  /// 由「水平 / 垂直」滑块生成梯形四角，[horizontal] / [vertical] 范围 [-60, 60]
  ///
  /// - 垂直 > 0：上边两角内收，输出的上部被拉宽（矫正仰拍时向上收拢的竖线）；
  ///   < 0：下边两角内收
  /// - 水平 > 0：右边两角内收，输出的右侧被拉高；< 0：左边两角内收
  ///
  /// 只把一条边往里收，源四边形始终在原图内，不会采样到原图以外
  factory PerspectiveParams.fromKeystone({
    double horizontal = 0.0,
    double vertical = 0.0,
  }) {
    double inset(double v) =>
        (v / _sliderMax).clamp(-1.0, 1.0) * _maxInset;
    final v = inset(vertical), h = inset(horizontal);
    final top = v > 0 ? v : 0.0, bottom = v < 0 ? -v : 0.0;
    final right = h > 0 ? h : 0.0, left = h < 0 ? -h : 0.0;
    // 不写出 -0.0（sidecar 里会多出一个负号）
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

  /// 四角能由滑块表示时返回滑块值，否则（自定义四角）返回 null。恒等时为 (0, 0)
  ({double horizontal, double vertical})? get keystone {
    const eps = 1e-9;
    bool zero(double v) => v.abs() < eps;
    // 每条边两端对称内收
    if (!zero(topLeftX + topRightX) ||
        !zero(bottomLeftX + bottomRightX) ||
        !zero(topLeftY + bottomLeftY) ||
        !zero(topRightY + bottomRightY)) {
      return null;
    }
    final top = topLeftX, bottom = bottomLeftX;
    final left = topLeftY, right = topRightY;
    // 只能往里收，且上下、左右各只有一条边收
    if (top < -eps || bottom < -eps || left < -eps || right < -eps) return null;
    if (!zero(top) && !zero(bottom)) return null;
    if (!zero(left) && !zero(right)) return null;
    final v = (zero(top) ? -bottom : top) / _maxInset * _sliderMax;
    final h = (zero(right) ? -left : right) / _maxInset * _sliderMax;
    if (v.abs() > _sliderMax + 1e-6 || h.abs() > _sliderMax + 1e-6) return null;
    return (horizontal: h, vertical: v);
  }

  /// 非恒等、又不能由「水平 / 垂直」滑块表示的四角
  ///
  /// 旧版本的滑块生成的是「按轴缩放」形状，读回时就是这种情况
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

  /// 改水平滑块；当前是自定义四角时，另一个滑块从 0 开始（自定义四角被替换）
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

  /// 水平滑块的值；自定义四角时为 0
  double currentHorizontal() => keystone?.horizontal ?? 0.0;

  /// 垂直滑块的值；自定义四角时为 0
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
