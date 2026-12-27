// Converts Lensfun calibrations to lens correction parameters. Interpolation ported from Lensfun
// (LGPL-3.0, https://lensfun.github.io).
//
// Directions and units:
// - Lensfun distortion: source radius of the content at corrected radius r; half the short side =
//   1.
// - Distortion here (`LensPoly`) is the inverse: the radius where content at source radius x is
//   drawn; half the diagonal = 1.
// - Lensfun vignetting is calibrated by source radius, the renderer divides by the corrected radius
//   before scaling; half the diagonal = 1 for both.
// - Lensfun lateral CA: factors for red and blue; the two terms that depend on the radius use half
//   the short side = 1.

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Model of a quantity calibrated by focal length.
enum FocalModel {
  /// Distortion a, b, c.
  ptlens,

  /// Distortion k1.
  poly3,

  /// Distortion k1, k2.
  poly5,

  /// Lateral CA vr, vb, independent of the radius. The last four are 0.
  tcaLinear,

  /// Lateral CA vr, vb, cr, cb, br, bb.
  tcaPoly3,
}

/// A distortion or lateral CA calibration at one focal length.
@immutable
final class FocalCalibration {
  final FocalModel model;
  final double focal;
  final List<double> k;

  const FocalCalibration(this.model, this.focal, this.k);
}

/// A vignetting calibration at one focal length, aperture and focus distance.
@immutable
final class VignettingCalibration {
  final double focal, aperture, distance;
  final List<double> k;

  const VignettingCalibration(this.focal, this.aperture, this.distance, this.k);
}

// ---- Interpolation between calibrations ----

/// Coefficients at [focal], as in InterpolateDistortion and InterpolateTCA of Lensfun.
///
/// Uses only entries with the model of the first one. An exact match is used as it is, and with
/// entries on one side only the nearest of them. Otherwise it interpolates cubically between the
/// two nearest on each side, with coefficients multiplied by their focal length before and divided
/// after (except the first [plain]).
FocalCalibration? interpolateFocal(List<FocalCalibration> entries, double focal, {int plain = 0}) {
  if (entries.isEmpty) return null;
  final same = [
    for (final e in entries)
      if (e.model == entries.first.model) e,
  ];
  for (final e in same) {
    if (e.focal == focal) return e;
  }
  final (up, up2) = _nearestTwo(same.where((e) => e.focal > focal), focal);
  final (down, down2) = _nearestTwo(same.where((e) => e.focal < focal), focal);
  if (up == null || down == null) return up ?? down;
  final t = (focal - up.focal) / (down.focal - up.focal);
  double at(FocalCalibration e, int i) => i < plain ? e.k[i] : e.k[i] * e.focal;
  return FocalCalibration(up.model, focal, [
    for (var i = 0; i < up.k.length; i++)
      _hermite(up2 == null ? null : at(up2, i), at(up, i), at(down, i), down2 == null ? null : at(down2, i), t) /
          (i < plain ? 1 : focal),
  ]);
}

/// The two entries nearest to [focal], nearest first, and in reading order when equally near.
(FocalCalibration?, FocalCalibration?) _nearestTwo(Iterable<FocalCalibration> entries, double focal) {
  FocalCalibration? a, b;
  double off(FocalCalibration e) => (e.focal - focal).abs();
  for (final e in entries) {
    if (a == null || off(e) < off(a)) {
      (a, b) = (e, a);
    } else if (b == null || off(e) < off(b)) {
      b = e;
    }
  }
  return (a, b);
}

/// Cubic Hermite between y2 and y3, as `_lf_interpolate` in Lensfun. The outer points give the
/// slopes at the ends; without one, the slope of this segment is used.
double _hermite(double? y1, double y2, double y3, double? y4, double t) {
  final a = y1 == null ? y3 - y2 : (y3 - y1) / 2;
  final b = y4 == null ? y3 - y2 : (y4 - y2) / 2;
  final t2 = t * t, t3 = t2 * t;
  return (2 * t3 - 3 * t2 + 1) * y2 + (t3 - 2 * t2 + t) * a + (3 * t2 - 2 * t3) * y3 + (t3 - t2) * b;
}

/// Vignetting coefficients at a focal length and aperture, as in InterpolateVignetting of Lensfun.
///
/// The distance is measured in focal length (in units of [focalSpan], longest − shortest), aperture
/// and the reciprocal of the focus distance; weights are distance^−3.5. Null when the nearest entry
/// is farther than 1 or the aperture is unknown.
List<double>? interpolateVignetting(
  List<VignettingCalibration> entries,
  double focal,
  double aperture, {
  required double focalSpan,
  double distance = 1000,
}) {
  if (entries.isEmpty || !(aperture > 0)) return null;
  final span = focalSpan > 0 ? focalSpan : 1.0;
  var total = 0.0, nearest = double.infinity;
  final sum = [0.0, 0.0, 0.0];
  for (final e in entries) {
    final df = (e.focal - focal) / span;
    final da = 4 / e.aperture - 4 / aperture;
    final dd = 0.1 / e.distance - 0.1 / distance;
    final d = math.sqrt(df * df + da * da + dd * dd);
    if (d < 1e-4) return e.k;
    nearest = math.min(nearest, d);
    final w = math.pow(d, -3.5).toDouble();
    total += w;
    for (var i = 0; i < 3; i++) {
      sum[i] += w * e.k[i];
    }
  }
  if (!(nearest <= 1)) return null;
  return [for (final s in sum) s / total];
}

// ---- Conversion to the parameters used here ----

/// Source radius of the content at corrected radius [r] (half the diagonal of the photo = 1).
///
/// [corner] is half the diagonal of the photo in calibration units.
double lensfunSourceRadius(FocalCalibration cal, double r, double corner) {
  final x = r * corner;
  switch (cal.model) {
    case FocalModel.ptlens:
      final [a, b, c] = cal.k;
      final d = 1 - a - b - c;
      return r * (1 + x * (c / (d * d) + x * (b / (d * d * d) + x * a / (d * d * d * d))));
    case FocalModel.poly3:
      final [k1] = cal.k;
      final d = 1 - k1;
      return r * (1 + x * x * k1 / (d * d * d));
    case FocalModel.poly5:
      final [k1, k2] = cal.k;
      return r * (1 + x * x * (k1 + x * x * k2));
    case FocalModel.tcaLinear || FocalModel.tcaPoly3:
      throw ArgumentError.value(cal.model, 'cal.model', 'not a distortion');
  }
}

/// Converted distortion: content at source radius x is drawn at `scale·x·(1 + k1 x² + … + k5 x¹⁰)`,
/// half the diagonal = 1.
@immutable
final class DistortionFit {
  /// k1 … k5
  final List<double> k;

  /// Scale that exactly fills the frame. Anything smaller shows the outside of the source at the
  /// edges.
  final double scale;

  /// Largest deviation from the calibration inside the frame, half the diagonal = 1.
  final double error;

  /// Monotonic up to this multiple of half the diagonal.
  final double reach;

  const DistortionFit(this.k, this.scale, this.error, this.reach);
}

/// Range of the sliders. k1–k3 are first searched within it.
const double _sliderLimit = 0.5;

/// Error allowed within the slider range; above it the range is dropped. About 1 pixel at 24
/// megapixels.
const double _goodError = 0.0003;

/// Above this error there is no correction: the polynomial cannot express circular fisheyes and the
/// like.
const double _maxError = 0.005;

/// Source radii for the fit.
final Float64List _fitX = Float64List.fromList([for (var i = 1; i <= 64; i++) i / 64]);

/// Source radii for measuring the error.
final Float64List _checkX = Float64List.fromList([for (var i = 1; i <= 400; i++) i / 400]);

/// Penalties on the higher terms, from none to strong.
const List<double> _ridges = [0, 1e-9, 1e-8, 1e-7, 1e-6, 1e-5, 1e-4, 1e-3, 1e-2, 1e-1, 1];

/// Inverts the distortion of Lensfun and fits the polynomial used here. Null when it cannot be
/// expressed.
///
/// [corner] as in [lensfunSourceRadius], [aspect] is long side ÷ short side of the photo.
DistortionFit? fitDistortion(FocalCalibration cal, {required double corner, required double aspect}) {
  // Corrected → source up to twice half the diagonal, or to where it folds back. Interpolated in
  // reverse it gives source → corrected.
  final out = <double>[0], src = <double>[0];
  for (var i = 1; i <= 2000; i++) {
    final r = i * 0.001;
    final s = lensfunSourceRadius(cal, r, corner);
    if (!(s > src.last)) break;
    out.add(r);
    src.add(s);
  }
  if (src.last < 1) return null;
  double corrected(double x) => _interp(x, src, out);

  // Radii along the edge of the frame, from the middle of the short side to the corner.
  final near = 1 / math.sqrt(aspect * aspect + 1);
  final edge = [for (var i = 0; i < 64; i++) near + (1 - near) * i / 64, 1.0];
  var exact = 0.0;
  for (final e in edge) {
    exact = math.max(exact, e / corrected(e));
  }
  final want = [for (final x in _checkX) exact * corrected(x)];

  // Least squares: c0·x + c1·x³ + … + c5·x¹¹ ≈ corrected radius.
  final normal = List.generate(6, (_) => Float64List(6));
  final rhs = Float64List(6);
  final row = Float64List(6);
  for (final x in _fitX) {
    var p = x;
    for (var i = 0; i < 6; i++) {
      row[i] = p;
      p *= x * x;
    }
    final y = corrected(x);
    for (var i = 0; i < 6; i++) {
      rhs[i] += row[i] * y;
      for (var j = 0; j < 6; j++) {
        normal[i][j] += row[i] * row[j];
      }
    }
  }

  /// The fit with the weakest penalty that keeps k1–k3 within [limit] and is monotonic up to
  /// [reach] times half the diagonal.
  DistortionFit? fit(double limit, double reach) {
    for (final ridge in _ridges) {
      final a = [for (final r in normal) Float64List.fromList(r)];
      for (var i = 1; i < 6; i++) {
        a[i][i] += ridge * _fitX.length;
      }
      final q = _solve(a, rhs);
      if (!(q[0] > 0)) continue;
      final k = [for (var i = 1; i < 6; i++) q[i] / q[0]];
      if (k.take(3).any((v) => v.abs() > limit) || !_monotonic(k, reach)) continue;
      var scale = 0.0;
      for (final e in edge) {
        scale = math.max(scale, 1 / _gain(k, e));
      }
      var error = 0.0;
      for (var i = 0; i < want.length; i++) {
        error = math.max(error, (scale * _checkX[i] * _gain(k, _checkX[i]) - want[i]).abs());
      }
      return DistortionFit(k, scale, error, reach);
    }
    return null;
  }

  // Gradient handles and strokes reach outside the frame, so ask for 1.5 times first and fall back
  // to 1.2 for fisheyes and the like.
  for (final reach in const [1.5, 1.2]) {
    var best = fit(_sliderLimit, reach);
    if (best == null || best.error > _goodError) {
      final wide = fit(double.infinity, reach);
      if (wide != null && (best == null || wide.error < best.error)) best = wide;
    }
    if (best != null && best.error <= _maxError) return best;
  }
  return null;
}

/// Converts brightness at source radius x·[corner] to `1 + v1 ρ² + v2 ρ⁴ + v3 ρ⁶`, by which the
/// renderer divides at the corrected radius before scaling.
///
/// [corner] is half the diagonal of the photo ÷ that of the calibration. [lensK] is the distortion
/// k1 … k5 in use, all 0 without one.
List<double> fitVignetting(List<double> v, {required double corner, required List<double> lensK}) {
  final target = [
    for (final x in _fitX)
      math.max(1 + _even(v, x * corner), 0.1),
  ];
  // Nothing to convert.
  if (corner == 1 && lensK.every((k) => k == 0) && target.every((t) => t > 0.1)) return v;
  // Least relative error.
  final normal = List.generate(3, (_) => Float64List(3));
  final rhs = Float64List(3);
  final row = Float64List(3);
  for (var n = 0; n < _fitX.length; n++) {
    final rho = _fitX[n] * _gain(lensK, _fitX[n]), r2 = rho * rho;
    row[0] = r2 / target[n];
    row[1] = row[0] * r2;
    row[2] = row[1] * r2;
    final y = (target[n] - 1) / target[n];
    for (var i = 0; i < 3; i++) {
      rhs[i] += row[i] * y;
      for (var j = 0; j < 3; j++) {
        normal[i][j] += row[i] * row[j];
      }
    }
  }
  return _solve(normal, rhs);
}

/// Reduces lateral CA to one factor each for (red, blue).
///
/// The terms that depend on the radius are averaged over the area: the mean of r is 0.8 times half
/// the diagonal, that of r² is 2/3. [corner] as in [lensfunSourceRadius].
(double, double) averageTca(FocalCalibration cal, double corner) {
  final [vr, vb, cr, cb, br, bb] = cal.k;
  double mean(double v, double c, double b) => v + c * 0.8 * corner + b * (2 / 3) * corner * corner;
  return (mean(vr, cr, br), mean(vb, cb, bb));
}

// ---- Helpers ----

/// k[0]·x² + k[1]·x⁴ + …
double _even(List<double> k, double x) {
  final x2 = x * x;
  var s = 0.0;
  for (var i = k.length - 1; i >= 0; i--) {
    s = x2 * (k[i] + s);
  }
  return s;
}

/// `LensPoly.g`
double _gain(List<double> k, double x) => 1 + _even(k, x);

/// Whether the slope of x·g(x) is clearly positive up to [reach] times half the diagonal.
bool _monotonic(List<double> k, double reach) {
  for (var i = 1; i <= 300; i++) {
    final x = i * reach / 300, x2 = x * x;
    var s = 0.0;
    for (var n = k.length - 1; n >= 0; n--) {
      s = x2 * ((2 * n + 3) * k[n] + s);
    }
    if (!(1 + s > 0.02)) return false;
  }
  return true;
}

/// Linear interpolation over increasing [xs]. Outside, the value at the nearer end.
double _interp(double x, List<double> xs, List<double> ys) {
  if (x <= xs.first) return ys.first;
  if (x >= xs.last) return ys.last;
  var lo = 0, hi = xs.length - 1;
  while (hi - lo > 1) {
    final mid = (lo + hi) >> 1;
    xs[mid] <= x ? lo = mid : hi = mid;
  }
  return ys[lo] + (ys[hi] - ys[lo]) * (x - xs[lo]) / (xs[hi] - xs[lo]);
}

/// Solves a linear system by elimination with partial pivoting. Changes [a].
Float64List _solve(List<Float64List> a, Float64List b) {
  final n = b.length;
  final x = Float64List.fromList(b);
  for (var c = 0; c < n; c++) {
    var best = c;
    for (var r = c + 1; r < n; r++) {
      if (a[r][c].abs() > a[best][c].abs()) best = r;
    }
    final row = a[c], y = x[c];
    a[c] = a[best];
    a[best] = row;
    x[c] = x[best];
    x[best] = y;
    for (var r = c + 1; r < n; r++) {
      final f = a[r][c] / a[c][c];
      if (f == 0) continue;
      for (var k = c; k < n; k++) {
        a[r][k] -= f * a[c][k];
      }
      x[r] -= f * x[c];
    }
  }
  for (var c = n - 1; c >= 0; c--) {
    for (var k = c + 1; k < n; k++) {
      x[c] -= a[c][k] * x[k];
    }
    x[c] /= a[c][c];
  }
  return x;
}
