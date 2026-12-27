part of 'geometry_chain.dart';

/// Lens distortion polynomial g(r) = 1 + k1·r² + k2·r⁴ + k3·r⁶ + k4·r⁸ + k5·r¹⁰.
///
/// r is in half diagonals (Lensfun poly5, same as `core/geometry_warp.frag`). Content at source
/// radius ρ appears at output radius f(ρ) = ρ·g(ρ).
@immutable
final class LensPoly {
  final double k1, k2, k3, k4, k5;

  /// Smallest positive root of f'(ρ) within the domain, or the end of the domain when there is
  /// none.
  ///
  /// f increases on [0, rMono], and the inverse is solved only there.
  final double rMono;

  /// f(rMono). Larger output radii have no preimage.
  final double fAtMono;

  LensPoly._(this.k1, this.k2, this.k3, this.k4, this.k5, this.rMono)
    : fAtMono = rMono * _g(k1, k2, k3, k4, k5, rMono);

  /// [domainRadius] is the largest source radius to cover, normalized.
  factory LensPoly(
    double k1,
    double k2,
    double k3,
    double k4,
    double k5, {
    required double domainRadius,
  }) {
    if (k1 == 0 && k2 == 0 && k3 == 0 && k4 == 0 && k5 == 0) {
      return LensPoly._(0, 0, 0, 0, 0, domainRadius);
    }
    double df(double r) => _df(k1, k2, k3, k4, k5, r);
    // Coarse scan for the first sign change, then bisection.
    const steps = 4096;
    var prev = 0.0;
    for (var i = 1; i <= steps; i++) {
      final r = domainRadius * i / steps;
      if (df(r) <= 0) {
        var lo = prev, hi = r;
        for (var k = 0; k < 60; k++) {
          final mid = (lo + hi) / 2;
          if (df(mid) > 0) {
            lo = mid;
          } else {
            hi = mid;
          }
        }
        return LensPoly._(k1, k2, k3, k4, k5, lo);
      }
      prev = r;
    }
    return LensPoly._(k1, k2, k3, k4, k5, domainRadius);
  }

  bool get isIdentity =>
      k1 == 0 && k2 == 0 && k3 == 0 && k4 == 0 && k5 == 0;

  static double _g(double k1, double k2, double k3, double k4, double k5, double r) {
    final r2 = r * r;
    return 1 + r2 * (k1 + r2 * (k2 + r2 * (k3 + r2 * (k4 + r2 * k5))));
  }

  static double _df(double k1, double k2, double k3, double k4, double k5, double r) {
    final r2 = r * r;
    return 1 +
        r2 * (3 * k1 + r2 * (5 * k2 + r2 * (7 * k3 + r2 * (9 * k4 + r2 * 11 * k5))));
  }

  double g(double r) => _g(k1, k2, k3, k4, k5, r);

  /// g'(r)
  double dg(double r) {
    final r2 = r * r;
    return r * (2 * k1 + r2 * (4 * k2 + r2 * (6 * k3 + r2 * (8 * k4 + r2 * 10 * k5))));
  }

  /// f(ρ) = ρ·g(ρ)
  double f(double r) => r * g(r);

  /// f'(ρ)
  double df(double r) => _df(k1, k2, k3, k4, k5, r);

  /// Solves ρ·g(ρ) = [rOut] with Newton steps, or by bisection when those leave the monotonic range
  /// or do not converge.
  ///
  /// Null beyond the fold ([rOut] > [fAtMono]).
  double? invertRadial(double rOut) {
    if (rOut <= 0) return 0;
    if (rOut > fAtMono) return null;
    var r = rOut;
    for (var i = 0; i < 8; i++) {
      final next = r - (f(r) - rOut) / df(r);
      if (!next.isFinite || next < 0 || next > rMono) break;
      if ((next - r).abs() < 1e-12) return next;
      r = next;
    }
    // The solution is unique in the monotonic range.
    var lo = 0.0, hi = rMono;
    for (var i = 0; i < 64; i++) {
      final mid = (lo + hi) / 2;
      if (f(mid) < rOut) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return (lo + hi) / 2;
  }
}

/// Lens stage: canonical → lens-corrected space, on the same W×H grid.
///
/// With the optical center `o = (cx·W, cy·H)` and `R = ½√(W² + H²)`, `x' = o + s·d·g(‖d‖/R)`, where
/// s is [scale]. The geometry is that of the G channel; TCA moves only R and B, vignetting changes
/// only colors.
final class LensStage extends GeoStage {
  final LensPoly poly;
  final Vec2 center;

  /// Half diagonal in pixels.
  final double radius;

  /// Scale around the optical center after the correction.
  final double scale;

  LensStage._(this.poly, this.center, this.radius, this.scale);

  factory LensStage(LensGeometry lens, double w, double h) {
    final o = Vec2(lens.centerX * w, lens.centerY * h);
    final r = 0.5 * math.sqrt(w * w + h * h);
    // Domain: 1.5 × the largest distance from the optical center to a corner, to allow for strokes
    // that leave the picture. A scale below 1 brings in content from farther out, so it is widened
    // by that factor.
    var maxCorner = 0.0;
    for (final p in [Vec2.zero, Vec2(w, 0), Vec2(0, h), Vec2(w, h)]) {
      maxCorner = math.max(maxCorner, (p - o).length / r);
    }
    final poly = LensPoly(
      lens.k1,
      lens.k2,
      lens.k3,
      lens.k4,
      lens.k5,
      domainRadius: maxCorner * 1.5 * math.max(1, 1 / lens.scale),
    );
    return LensStage._(poly, o, r, lens.scale);
  }

  @override
  bool get isIdentity => poly.isIdentity && scale == 1;

  /// Divides out [scale]: lens space with the scale → without it.
  Mat3 get _unscale {
    final k = 1 / scale;
    return Mat3(
      Float64List.fromList([k, 0, center.x * (1 - k), 0, k, center.y * (1 - k), 0, 0, 1]),
    );
  }

  @override
  Vec2? fwd(Vec2 p) {
    final d = p - center;
    return center + d * (poly.g(d.length / radius) * scale);
  }

  @override
  Vec2? inv(Vec2 q) {
    final d = q - center;
    final r = d.length / radius;
    if (r == 0) return q;
    // Scale only: no limit on the domain. The shader does not solve either when the polynomial is
    // the identity.
    if (scale != 1 && poly.isIdentity) return center + d * (1 / scale);
    final rho = poly.invertRadial(r / scale);
    if (rho == null) return null;
    return center + d * (rho / r);
  }

  @override
  Mat2 jac(Vec2 p) {
    final d = p - center;
    final len = d.length;
    final r = len / radius;
    final g = poly.g(r) * scale;
    if (len == 0) return Mat2(g, 0, 0, g);
    return Mat2(g, 0, 0, g) + Mat2.outer(d, d).scale(poly.dg(r) * scale / (radius * len));
  }
}
