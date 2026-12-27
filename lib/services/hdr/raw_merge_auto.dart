import 'dart:math' as math;

import '../../core/document/document.dart';
import '../../render/tone_curve.dart';

/// Auto settings for a merged photo: exposure, highlights and shadows from its luminance histogram
/// (`RawMergeResult.histogram`). Everything else stays at its default.
///
/// Each step takes the previous ones into account:
/// - Exposure moves the median to middle gray (0.18 linear), by at most ±[kAutoMaxExposure] EV.
///   When darkening, the [kAutoHighlightShare] percentile stays at or above [kAutoHighlight], so
///   snow does not turn gray.
/// - Highlights lower the [kAutoHighlightShare] percentile to [kAutoHighlight] when it is above.
/// - Shadows raise the [kAutoShadowShare] percentile to [kAutoShadow] when it is below, by at most
///   [kAutoMaxShadows].
///
/// The fractional part of [baselineExposure] (`RawMergeResult.baselineExposure`) is how much
/// brighter the photo looks than the histogram; the whole part is the 2ⁿ divided out before saving.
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

/// Largest change of the exposure in EV, and largest shadow lift.
const double kAutoMaxExposure = 1.5, kAutoMaxShadows = 60;

/// The two percentiles and their target perceived brightness, 1 = white.
const double kAutoHighlightShare = 0.99, kAutoHighlight = 0.95;
const double kAutoShadowShare = 0.01, kAutoShadow = 0.1;

/// Bins of the histogram: bin 0 is below 2^[_minLog2], then [_perStop] bins per stop.
const double _minLog2 = -16, _perStop = 8;

/// log2 luminance of item [rank], counted from the dark end and interpolated within a bin.
///
/// The first and the last bin have no outer end and count as their inner one.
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
