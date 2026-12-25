part of 'geometry_chain.dart';

/// 镜头畸变多项式 g(r) = 1 + k1·r² + k2·r⁴ + k3·r⁶ + k4·r⁸ + k5·r¹⁰
///
/// r 以半对角线归一化（Lensfun poly5，与 `core/geometry_warp.frag` 相同）。
/// 源图半径 ρ 处的内容出现在输出半径 f(ρ) = ρ·g(ρ) 处
@immutable
final class LensPoly {
  final double k1, k2, k3, k4, k5;

  /// f'(ρ) 在 [0, 定义域上限] 内的最小正根；没有根时等于定义域上限。
  /// [0, rMono] 内 f 单调递增，逆变换只在这一段求解
  final double rMono;

  /// f(rMono)：输出半径超过它就没有（单调区内的）原像
  final double fAtMono;

  LensPoly._(this.k1, this.k2, this.k3, this.k4, this.k5, this.rMono)
    : fAtMono = rMono * _g(k1, k2, k3, k4, k5, rMono);

  /// [domainRadius]：需要覆盖的最大源半径（归一化）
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
    // 粗扫找第一个变号区间，再二分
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

  /// 解 ρ·g(ρ) = [rOut]：牛顿迭代，跳出单调区或不收敛时改用二分
  ///
  /// 落在折叠区之外（[rOut] > [fAtMono]）返回 null，调用方必须处理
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
    // 单调区间内解唯一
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

/// L 段：C → 镜头校正后的空间（同一个 W×H 网格）
///
/// 光心 `o = (cx·W, cy·H)`，`R = ½√(W² + H²)`，`x' = o + s·d·g(‖d‖/R)`，s 是 [scale]。
/// TCA 只影响 R、B 通道，几何一律按 G 通道；暗角只影响颜色
final class LensStage extends GeoStage {
  final LensPoly poly;
  final Vec2 center;

  /// 半对角线（像素）
  final double radius;

  /// 校正之后绕光心缩放的倍数
  final double scale;

  LensStage._(this.poly, this.center, this.radius, this.scale);

  factory LensStage(LensGeometry lens, double w, double h) {
    final o = Vec2(lens.centerX * w, lens.centerY * h);
    final r = 0.5 * math.sqrt(w * w + h * h);
    // 定义域：4 个角离光心的最大半径 × 1.5，容纳伸出画面的笔画。缩小的时候画面的角来自更远的地方，按倍数放宽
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

  /// 绕光心缩小 [scale] 倍：乘过缩放的镜头空间 → 没有乘缩放的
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
    // 只有缩放：没有定义域的限制（shader 在多项式恒等时也不解方程）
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
