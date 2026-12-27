import 'dart:math' as math;

import '../../core/document/document.dart';
import '../../render/tone_curve.dart';

/// 「自动设置」：照合成结果的亮度直方图（`RawMergeResult.histogram`）定曝光、高光、阴影，别的都是默认。
///
/// 三样依次定，后面的按前面的已经调过算：
/// - 曝光：中位数落到中灰（线性 0.18），最多 ±[kAutoMaxExposure] EV；往暗调时，[kAutoHighlightShare] 分位不低于
///   [kAutoHighlight]（雪地这样本来就亮的，不压成灰的）；
/// - 高光：[kAutoHighlightShare] 分位的亮度压到 [kAutoHighlight]，本来就不到的不动；
/// - 阴影：[kAutoShadowShare] 分位的亮度提到 [kAutoShadow]，最多 +[kAutoMaxShadows]，本来就够亮的不动。
///
/// [baselineExposure]：`RawMergeResult.baselineExposure`。它的小数部分是第一眼比直方图亮的那一截（整数部分是存之前
/// 除掉的 2ⁿ）
DevelopParams rawMergeAuto(List<int> histogram, {double baselineExposure = 0}) {
  final total = histogram.fold(0, (sum, n) => sum + n);
  if (total == 0) return DevelopParams.neutral;
  final look = baselineExposure - baselineExposure.floorToDouble();
  double level(double share) => _percentile(histogram, share * total) + look;

  final highlight = level(kAutoHighlightShare);
  final darkest = math.min<double>(_log2(decodePerceptual(kAutoHighlight)) - highlight, 0);
  final exposure = (_log2(0.18) - level(0.5)).clamp(math.max(-kAutoMaxExposure, darkest), kAutoMaxExposure);
  double seen(double level) => encodePerceptual(math.pow(2, level + exposure).toDouble());

  var highlights = 0.0;
  final over = seen(highlight) - ToneParams.highlightFrom;
  const room = kAutoHighlight - ToneParams.highlightFrom;
  if (over > room) highlights = math.min((1 / room - 1 / over) / ToneParams.wideHighlight, 1);

  var shadows = 0.0;
  final dark = seen(level(kAutoShadowShare));
  if (dark < kAutoShadow) {
    final lift = const ToneParams(shadows: 1).map(dark) - dark;
    shadows = lift > 0 ? math.min((kAutoShadow - dark) / lift, kAutoMaxShadows / 100) : kAutoMaxShadows / 100;
  }

  return DevelopParams(
    exposure: (exposure * 20).round() / 20,
    highlights: -(highlights * 100).round() + 0.0,
    shadows: (shadows * 100).roundToDouble(),
  );
}

/// 曝光最多动多少（EV）；阴影最多提多少
const double kAutoMaxExposure = 1.5, kAutoMaxShadows = 60;

/// 看哪两个分位，和它们要落到的感知亮度（1 是白）
const double kAutoHighlightShare = 0.99, kAutoHighlight = 0.95;
const double kAutoShadowShare = 0.01, kAutoShadow = 0.1;

/// 直方图的分格：第 0 格是比 2^[_minLog2] 暗的，之后每档 [_perStop] 格
const double _minLog2 = -16, _perStop = 8;

/// 从暗往亮数到第 [rank] 个的 log2 亮度，一格里按直线分；最暗、最亮的两格没有另一头，按它们挨着的那一头算
double _percentile(List<int> histogram, double rank) {
  var i = 0;
  while (i < histogram.length - 1 && histogram[i] < rank) {
    rank -= histogram[i++];
  }
  if (i == 0) return _minLog2;
  final part = i < histogram.length - 1 ? rank / histogram[i] : 0;
  return _minLog2 + (i - 1 + part) / _perStop;
}

double _log2(double x) => math.log(x) / math.ln2;
