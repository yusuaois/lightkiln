import 'dart:math' as math;

/// Distance used by a color range.
///
/// A name also fixes the two weights and how the range becomes a threshold and a feather. Names are
/// stored in files, so none of this may change: add a new name instead.
enum ColorMetric {
  /// Euclidean distance in RGB, where black to white is 1.
  srgb(lumaWeight: 1, follow: 0, thresholdScale: 1.6),

  /// Compares lightness and two color differences separately.
  ///
  /// Lightness weighs less, and the reference color is scaled with the lightness of the pixel.
  ycc(lumaWeight: 0.1, follow: 0.5, thresholdScale: 1);

  const ColorMetric({required this.lumaWeight, required this.follow, required this.thresholdScale});

  /// Weight of the lightness difference (w).
  final double lumaWeight;

  /// How much the reference color is scaled with the lightness of the pixel (λ).
  ///
  /// 0 does not scale it, 1 scales it proportionally.
  final double follow;

  /// Threshold relative to that of [ycc] at the same range.
  final double thresholdScale;

  static ColorMetric? byName(String name) {
    for (final m in values) {
      if (m.name == name) return m;
    }
    return null;
  }
}

/// The three compared numbers of a color: lightness [x] and chroma ([u], [v]).
typedef ColorFeature = ({double x, double u, double v});

/// Smallest lightness used for scaling: ratios of darker colors are meaningless.
const double kColorFollowFloor = 0.02;

/// Largest number of colors in one color range.
const int kColorRangeMaxSamples = 4;

/// Converts sRGB-encoded values, clamped to 0–1, to the numbers compared by [metric].
ColorFeature colorFeature(ColorMetric metric, double r, double g, double b) {
  r = r.clamp(0.0, 1.0);
  g = g.clamp(0.0, 1.0);
  b = b.clamp(0.0, 1.0);
  switch (metric) {
    case ColorMetric.srgb:
      const k = 0.57735026918962576; // 1 / √3
      return (x: r * k, u: g * k, v: b * k);
    case ColorMetric.ycc:
      // BT.709 luma and the two color differences.
      final y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
      return (x: y, u: (b - y) / 1.8556, v: (r - y) / 1.5748);
  }
}

/// Distance from pixel [p] to the picked color [s].
double colorDistance(ColorMetric metric, ColorFeature p, ColorFeature s) {
  final g = 1 + metric.follow * (p.x / math.max(s.x, kColorFollowFloor) - 1);
  final dx = p.x - s.x, du = p.u - g * s.u, dv = p.v - g * s.v;
  return math.sqrt(metric.lumaWeight * dx * dx + du * du + dv * dv);
}

/// Threshold and feather for a range of 0–1.
///
/// Distances below [threshold] are fully selected, those above threshold + feather not at all.
({double threshold, double feather}) colorRangeBand(ColorMetric metric, double range) {
  final r = range.clamp(0.0, 1.0);
  final t = 0.0257 * math.pow(r <= 0.5 ? 8.0 : 3.53, 2 * r - 1) * metric.thresholdScale;
  return (threshold: t, feather: t);
}

/// Selection at distance [d], 0–1.
double colorRangeSelect(double d, ({double threshold, double feather}) band) {
  final k = ((d - band.threshold) * (1 / band.feather)).clamp(0.0, 1.0);
  return 1 - k * k * (3 - 2 * k);
}

/// Coverage of a color range at one pixel.
///
/// [samples] are the picked colors as `[r, g, b]`; the nearest one counts. Returns 0 when there are
/// none.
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
