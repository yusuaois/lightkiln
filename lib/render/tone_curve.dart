import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// The tone curve: a 1D luminance curve that combines the sliders contrast, highlights, shadows,
/// whites and blacks. Global develop (develop.frag) and local adjustments (local_apply.frag) use
/// the same function and table.
///
/// Both axes are perceived luminance v = P(Y), where P is the sRGB encoding function, extended by
/// the same power function for Y > 1, and Y is BT.709 luminance in linear light. The shader applies
/// `rgb *= P⁻¹(F(P(Y))) / Y`, which keeps hue and chroma ratios.
///
/// F composes these steps in order, each monotonic:
/// - Blacks b: positive lifts by v + b·A·bump(v / L) with bump(0) = 0. Negative crushes by v −
///   |b|·A′·(1 − v/L)², which joins 0 smoothly.
/// - Whites w: v + w·A·smoothstep(w0, 1, v), a constant shift for v ≥ 1.
/// - Shadows s: v + s·A±·bump(v / L), with its peak at L/3.
/// - Highlights h: v + h·A·smoothstep(h0, 1, v), a constant shift for v ≥ 1.
/// - Contrast c: an S-curve around middle gray P(0.18) that keeps 0 and 1, with slope 2^c at the
///   pivot and 2^−c at both ends, extended as a straight line for v > 1. Each half is a Schlick
///   gain.
/// Negative amplitudes keep the slope of each step at 0.25 or more, so F is monotonic. F(0) = 0,
/// and T(Y)/Y stays finite for Y → 0.
///
/// The table has [samples] points on [0, [vMax]], evenly spaced in u = ln(1 + v/[knee]), which is
/// denser in the dark tones, and the shader interpolates linearly in u. Above [vMax], F is affine
/// and continues with [tailSlope].
///
/// For wide-range photos ([wide], `core/wide.frag`) the table extends to [wideTop], and negative
/// highlights use a curve that compresses everything up to there ([ToneParams.wide]).
@immutable
final class ToneCurve {
  /// Number of table points (`uniform vec4 uTone[32]` in the shader).
  static const int samples = 128;

  /// Upper end of the table in perceived luminance, about 2.65 in linear light. Every step is
  /// affine from there on, because whites and highlights shift by at most −0.17 and −0.22 and
  /// contrast is a straight line for v ≥ 1.
  static const double vMax = 1.5;

  /// Upper end of the table for wide-range photos: 16 times white in linear light (TOP in
  /// `core/wide.frag`).
  static final double wideTop = encodePerceptual(16);

  /// Knee of the table axis u = ln(1 + v / knee) (TONE_KNEE in the shader).
  static const double knee = 0.1;

  /// Upper end of this table in perceived luminance: [vMax], or [wideTop] for wide-range photos.
  final double top;

  /// F(vᵢ) for the v of each point i.
  final Float32List table;

  /// Slope for v > top.
  final double tailSlope;

  /// Whether all five sliders are 0. The shader then skips the curve, which keeps the pixels
  /// bit-identical.
  final bool isIdentity;

  const ToneCurve._(this.top, this.table, this.tailSlope, this.isIdentity);

  /// Slider values are −100..100. [wide] is for the shaders of wide-range photos.
  factory ToneCurve.of({
    double contrast = 0,
    double highlights = 0,
    double shadows = 0,
    double whites = 0,
    double blacks = 0,
    bool wide = false,
  }) {
    final top = wide ? wideTop : vMax;
    final p = ToneParams(
      contrast: contrast / 100,
      highlights: highlights / 100,
      shadows: shadows / 100,
      whites: whites / 100,
      blacks: blacks / 100,
      wide: wide,
    );
    final t = Float32List(samples);
    for (var i = 0; i < samples; i++) {
      t[i] = p.map(i == samples - 1 ? top : knee * (math.exp(i / (samples - 1) * math.log(1 + top / knee)) - 1));
    }
    final h = 1e-3;
    final slope = (p.map(top + 2 * h) - p.map(top + h)) / h;
    return ToneCurve._(top, t, slope, p.isIdentity);
  }

  static final identity = ToneCurve.of();

  /// Looks up v ≥ 0 with the same interpolation as the shader.
  double lookup(double v) {
    final x = math.log(1 + v.clamp(0.0, top) / knee) / math.log(1 + top / knee) * (samples - 1);
    final i = math.min(x.floor(), samples - 2);
    final f = x - i;
    var out = table[i] * (1 - f) + table[i + 1] * f;
    if (v > top) out += (v - top) * tailSlope;
    return out;
  }

  /// Returns the curve applied to linear luminance y, with the same lower limit of 1e-6 as the
  /// shader.
  double apply(double y) {
    if (isIdentity) return y;
    final yc = math.max(y, 1e-6);
    return decodePerceptual(lookup(encodePerceptual(yc)));
  }
}

/// The five sliders in −1..1 and the analytic form of F.
@immutable
final class ToneParams {
  final double contrast, highlights, shadows, whites, blacks;

  /// Whether this is for wide-range photos. Negative highlights then compress everything above
  /// [highlightFrom], and at −1 map 16 times white exactly to white.
  final bool wide;
  const ToneParams({
    this.contrast = 0,
    this.highlights = 0,
    this.shadows = 0,
    this.whites = 0,
    this.blacks = 0,
    this.wide = false,
  });

  bool get isIdentity =>
      contrast == 0 && highlights == 0 && shadows == 0 && whites == 0 && blacks == 0;

  // Shape and amplitude of each step (see [ToneCurve]).
  static const _blackWidth = 0.35, _blackLift = 0.11, _blackCrush = 0.14;
  static const _whiteFrom = 0.65, _whiteAmount = 0.17;
  static const _shadowWidth = 0.65, _shadowLift = 0.16, _shadowDeepen = 0.07;
  static const highlightFrom = 0.40, wideHighlight = 1.32, _highlightAmount = 0.22;

  /// Perceived luminance of middle gray (linear 0.18).
  static final double pivot = encodePerceptual(0.18);

  double map(double v) {
    v = _blacks(v);
    v = v + whites * _whiteAmount * _smooth(_whiteFrom, 1, v);
    v = v + shadows * (shadows >= 0 ? _shadowLift : _shadowDeepen) * _bump(v / _shadowWidth);
    if (wide && highlights < 0) {
      final x = math.max(v - highlightFrom, 0.0);
      v = v - x + x / (1 - highlights * wideHighlight * x);
    } else {
      v = v + highlights * _highlightAmount * _smooth(highlightFrom, 1, v);
    }
    return _contrast(v);
  }

  double _blacks(double v) {
    if (blacks >= 0) return v + blacks * _blackLift * _bump(v / _blackWidth);
    final t = v / _blackWidth;
    final w = t < 1 ? (1 - t) * (1 - t) : 0.0;
    final x = v + blacks * _blackCrush * w;
    // Join 0 with a quadratic within ±e instead of a hard corner (max(0, x)), which is C¹ and
    // monotonic. e is at most half of the crush amount, so at v = 0, x = −amount ≤ −e and F(0)
    // stays 0.
    final e = math.min(0.05, -0.5 * blacks * _blackCrush);
    if (x <= -e) return 0;
    if (x >= e) return x;
    return (x + e) * (x + e) / (4 * e);
  }

  double _contrast(double v) {
    if (contrast == 0) return v;
    final s = math.pow(2.0, contrast).toDouble();
    if (v > 1) return 1 + (v - 1) / s;
    final c = s - 1;
    double gain(double t) => t / (c * (1 - t) + 1);
    final p = pivot;
    if (v < p) return p * gain((v / p).clamp(0.0, 1.0));
    final u = ((v - p) / (1 - p)).clamp(0.0, 1.0);
    return p + (1 - p) * (1 - gain(1 - u));
  }

  /// Returns 6.75·t·(1 − t)² for t in [0, 1], otherwise 0. The peak is 1 at t = 1/3, and the
  /// derivative lies in [−2.25, 6.75].
  static double _bump(double t) {
    if (t <= 0 || t >= 1) return 0;
    return 6.75 * t * (1 - t) * (1 - t);
  }

  static double _smooth(double a, double b, double x) {
    final t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    return t * t * (3 - 2 * t);
  }
}

/// Returns the sRGB encoding of y, extended by the same power function above 1.
double encodePerceptual(double y) =>
    y <= 0.0031308 ? 12.92 * y : 1.055 * math.pow(y, 1 / 2.4) - 0.055;

double decodePerceptual(double v) =>
    v <= 0.04045 ? v / 12.92 : math.pow(math.max((v + 0.055) / 1.055, 0.0), 2.4).toDouble();
