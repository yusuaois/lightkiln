import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

/// Kinds of transforms.
enum TransformType {
  /// Similarity: translation, rotation and uniform scale, fixed by two pairs of points.
  similarity(2),

  /// Homography, fixed by four pairs. This is how the picture changes when the camera turns; with a
  /// wide-angle lens a similarity is off by many pixels at the edges.
  homography(4);

  const TransformType(this.points);

  /// Pairs of points needed.
  final int points;
}

/// An estimated transform: a 3×3 row-major matrix (source → reference) and the indices of its
/// inliers.
typedef RobustFit = ({List<double> matrix, List<int> inliers});

/// Estimates transforms from matched points: RANSAC removes wrong matches, least squares fits the
/// rest.
class TransformEstimator {
  TransformEstimator._();

  static const int _ransacSeed = 42;

  /// A pivot below this fraction of the largest diagonal element counts as singular.
  static const double _singular = 1e-10;

  /// Tries [iterations] random samples, keeps the one with most points within [distance], and fits
  /// those again. Null with too few points or no solution.
  static RobustFit? ransac(
    List<Offset> src,
    List<Offset> dst,
    TransformType type, {
    required double distance,
    required int iterations,
  }) {
    final n = src.length, k = type.points;
    if (n < k) return null;
    // A fixed seed gives the same alignment every time.
    final random = math.Random(_ransacSeed);
    var best = const <int>[];
    final sample = <int>{};
    for (var i = 0; i < iterations; i++) {
      sample.clear();
      while (sample.length < k) {
        sample.add(random.nextInt(n));
      }
      final matrix = fit([for (final p in sample) src[p]], [for (final p in sample) dst[p]], type);
      if (matrix == null) continue;
      final inliers = [
        for (var p = 0; p < n; p++)
          if ((apply(matrix, src[p]) - dst[p]).distance < distance) p,
      ];
      if (inliers.length > best.length) best = inliers;
    }
    if (best.length < k) return null;
    final matrix = fit([for (final p in best) src[p]], [for (final p in best) dst[p]], type);
    return matrix == null ? null : (matrix: matrix, inliers: best);
  }

  /// Least squares. Null with too few points or when they do not fix a transform (coincident or
  /// collinear).
  ///
  /// Points are first centered and scaled to unit size: with raw coordinates the normal equations
  /// of a homography have a condition number of about 1e14.
  static List<double>? fit(List<Offset> src, List<Offset> dst, TransformType type) {
    if (src.length < type.points) return null;
    final from = _normalizer(src), to = _normalizer(dst);
    final n = type == TransformType.homography ? 8 : 4;
    final normal = _NormalEquations(n);
    for (var i = 0; i < src.length; i++) {
      final a = from.map(src[i]), b = to.map(dst[i]);
      final x = a.dx, y = a.dy, u = b.dx, v = b.dy;
      if (type == TransformType.homography) {
        normal.add([x, y, 1, 0, 0, 0, -x * u, -y * u], u);
        normal.add([0, 0, 0, x, y, 1, -x * v, -y * v], v);
      } else {
        normal.add([x, -y, 1, 0], u);
        normal.add([y, x, 0, 1], v);
      }
    }
    final q = normal.solve(_singular);
    if (q == null) return null;
    final fitted = type == TransformType.homography
        ? [...q, 1.0]
        : [q[0], -q[1], q[2], q[1], q[0], q[3], 0.0, 0.0, 1.0];
    final m = multiply(to.inverse, multiply(fitted, from.matrix));
    return m[8].abs() < 1e-12 ? null : [for (final v in m) v / m[8]];
  }

  /// Transforms [p]. A point at infinity gives a position that is not finite and thus close to
  /// nothing.
  static Offset apply(List<double> m, Offset p) {
    final w = m[6] * p.dx + m[7] * p.dy + m[8];
    return Offset((m[0] * p.dx + m[1] * p.dy + m[2]) / w, (m[3] * p.dx + m[4] * p.dy + m[5]) / w);
  }

  /// Applies [b], then [a].
  static List<double> multiply(List<double> a, List<double> b) => [
    for (var r = 0; r < 9; r += 3)
      for (var c = 0; c < 3; c++) a[r] * b[c] + a[r + 1] * b[c + 3] + a[r + 2] * b[c + 6],
  ];

  static _Normalizer _normalizer(List<Offset> points) {
    final center = points.reduce((a, b) => a + b) / points.length.toDouble();
    final reach = [
      for (final p in points) math.max((p.dx - center.dx).abs(), (p.dy - center.dy).abs()),
    ].reduce(math.max);
    return _Normalizer(center, 1 / math.max(1e-9, reach));
  }
}

/// Moves to [center] and scales by [scale].
class _Normalizer {
  const _Normalizer(this.center, this.scale);
  final Offset center;
  final double scale;

  Offset map(Offset p) => (p - center) * scale;
  List<double> get matrix => [scale, 0, -scale * center.dx, 0, scale, -scale * center.dy, 0, 0, 1];
  List<double> get inverse => [1 / scale, 0, center.dx, 0, 1 / scale, center.dy, 0, 0, 1];
}

/// Normal equations AᵀA x = Aᵀb of a least squares problem, added row by row.
class _NormalEquations {
  _NormalEquations(this.n) : a = Float64List(n * n), b = Float64List(n);
  final int n;
  final Float64List a, b;

  void add(List<double> row, double value) {
    for (var i = 0; i < n; i++) {
      if (row[i] == 0) continue;
      for (var j = 0; j < n; j++) {
        a[i * n + j] += row[i] * row[j];
      }
      b[i] += row[i] * value;
    }
  }

  /// Gaussian elimination with pivoting. Null when a pivot is below [singular] times the largest
  /// diagonal element. Destroys [a] and [b].
  List<double>? solve(double singular) {
    var top = 0.0;
    for (var i = 0; i < n; i++) {
      top = math.max(top, a[i * n + i].abs());
    }
    for (var c = 0; c < n; c++) {
      var pivot = c;
      for (var r = c + 1; r < n; r++) {
        if (a[r * n + c].abs() > a[pivot * n + c].abs()) pivot = r;
      }
      // Written as "not greater", so that NaN counts as singular too.
      if (!(a[pivot * n + c].abs() > singular * top)) return null;
      if (pivot != c) {
        for (var j = c; j < n; j++) {
          final t = a[c * n + j];
          a[c * n + j] = a[pivot * n + j];
          a[pivot * n + j] = t;
        }
        final t = b[c];
        b[c] = b[pivot];
        b[pivot] = t;
      }
      for (var r = c + 1; r < n; r++) {
        final f = a[r * n + c] / a[c * n + c];
        for (var j = c; j < n; j++) {
          a[r * n + j] -= f * a[c * n + j];
        }
        b[r] -= f * b[c];
      }
    }
    final x = List<double>.filled(n, 0);
    for (var r = n - 1; r >= 0; r--) {
      var v = b[r];
      for (var j = r + 1; j < n; j++) {
        v -= a[r * n + j] * x[j];
      }
      x[r] = v / a[r * n + r];
    }
    return x;
  }
}
