import 'dart:math' as math;

/// 颜色范围用哪一种距离。
///
/// 一个名字定下的不只是公式，还有两个权重、「范围」怎么换成阈值和羽化：名字写进文件之后这些都
/// 不能再改，要改就加一个新的名字，旧文件的样子才不变
enum ColorMetric {
  /// RGB 的直线距离，黑到白是 1
  srgb(lumaWeight: 1, follow: 0, thresholdScale: 1.6),

  /// 明暗和两个色差分开算：明暗的差算得轻，要比的颜色跟着像素的明暗缩放
  ycc(lumaWeight: 0.1, follow: 0.5, thresholdScale: 1);

  const ColorMetric({required this.lumaWeight, required this.follow, required this.thresholdScale});

  /// 明暗的差占多少（w）
  final double lumaWeight;

  /// 要比的颜色跟着像素的明暗缩放多少（λ）：0 不缩放，1 是完全按比例
  final double follow;

  /// 同一个「范围」下阈值是 [ycc] 的几倍
  final double thresholdScale;

  static ColorMetric? byName(String name) {
    for (final m in values) {
      if (m.name == name) return m;
    }
    return null;
  }
}

/// 一个颜色里用来比的三个数：明暗 [x] 和颜色 ([u], [v])
typedef ColorFeature = ({double x, double u, double v});

/// 明暗比这个还小的颜色，缩放时当成这么亮：再暗下去比值没有意义
const double kColorFollowFloor = 0.02;

/// 一个颜色范围最多取几个颜色
const int kColorRangeMaxSamples = 4;

/// sRGB 编码值（收进 0–1）换成 [metric] 里比的三个数
ColorFeature colorFeature(ColorMetric metric, double r, double g, double b) {
  r = r.clamp(0.0, 1.0);
  g = g.clamp(0.0, 1.0);
  b = b.clamp(0.0, 1.0);
  switch (metric) {
    case ColorMetric.srgb:
      const k = 0.57735026918962576; // 1 / √3
      return (x: r * k, u: g * k, v: b * k);
    case ColorMetric.ycc:
      // BT.709 的亮度和两个色差
      final y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      return (x: y, u: (b - y) / 1.8556, v: (r - y) / 1.5748);
  }
}

/// 像素 [p] 到取的颜色 [s] 有多远
double colorDistance(ColorMetric metric, ColorFeature p, ColorFeature s) {
  final g = 1 + metric.follow * (p.x / math.max(s.x, kColorFollowFloor) - 1);
  final dx = p.x - s.x, du = p.u - g * s.u, dv = p.v - g * s.v;
  return math.sqrt(metric.lumaWeight * dx * dx + du * du + dv * dv);
}

/// 「范围」（0–1）对应的阈值和羽化：距离不到 [threshold] 的全选上，到 threshold + feather 就不选
({double threshold, double feather}) colorRangeBand(ColorMetric metric, double range) {
  final r = range.clamp(0.0, 1.0);
  final t = 0.0257 * math.pow(r <= 0.5 ? 8.0 : 3.53, 2 * r - 1) * metric.thresholdScale;
  return (threshold: t, feather: t);
}

/// 距离 [d] 选上多少
double colorRangeSelect(double d, ({double threshold, double feather}) band) {
  final k = ((d - band.threshold) * (1 / band.feather)).clamp(0.0, 1.0);
  return 1 - k * k * (3 - 2 * k);
}

/// 颜色范围在一个像素上选上多少：[samples] 是取的颜色（`[r, g, b]`），按最近的一个算。
/// 一个颜色都没有时是 0
double colorRangeCoverage(
  ColorMetric metric,
  List<List<double>> samples,
  double range,
  double r,
  double g,
  double b,
) {
  if (samples.isEmpty) return 0;
  final p = colorFeature(metric, r, g, b);
  var d = double.infinity;
  for (final s in samples) {
    d = math.min(d, colorDistance(metric, p, colorFeature(metric, s[0], s[1], s[2])));
  }
  return colorRangeSelect(d, colorRangeBand(metric, range));
}
