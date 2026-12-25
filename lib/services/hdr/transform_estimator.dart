import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

/// 变换的种类
enum TransformType {
  /// 相似变换：平移、旋转、均匀缩放，两对点定一个
  similarity(2),

  /// 单应性：四对点定一个。相机转动时画面就是这样变的；广角上用相似变换代替，边上会差出几十个像素
  homography(4);

  const TransformType(this.points);

  /// 定下来要几对点
  final int points;
}

/// 估计出来的变换：3×3 行优先的矩阵（源 → 参考），和支持它的点（在传进来的点里的下标）
typedef RobustFit = ({List<double> matrix, List<int> inliers});

/// 从配好的点估计变换：RANSAC 去掉配错的，剩下的最小二乘
class TransformEstimator {
  TransformEstimator._();

  static const int _ransacSeed = 42;

  /// 解方程时主元不到最大对角元的这么多：当作奇异
  static const double _singular = 1e-10;

  /// 随机抽 [iterations] 次，取在 [distance] 以内的点最多的那次，再用这些点一起拟合一遍。点不够、算不出来回 null
  static RobustFit? ransac(
    List<Offset> src,
    List<Offset> dst,
    TransformType type, {
    required double distance,
    required int iterations,
  }) {
    final n = src.length, k = type.points;
    if (n < k) return null;
    // 种子固定：同一组图每次对齐出来都一样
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

  /// 最小二乘。点不够、或者定不出一个变换（相似变换的点都重合，单应性的点共线）回 null。
  ///
  /// 两边的点先各自移到重心、除以最大的坐标差：直接拿两千四百像素宽的坐标列单应性的法方程，条件数约 1e14，算出来的不能用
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

  /// [p] 变换之后在哪里。落在无穷远的回一个不是有限数的位置，和谁比都不近
  static Offset apply(List<double> m, Offset p) {
    final w = m[6] * p.dx + m[7] * p.dy + m[8];
    return Offset((m[0] * p.dx + m[1] * p.dy + m[2]) / w, (m[3] * p.dx + m[4] * p.dy + m[5]) / w);
  }

  /// 先做 [b] 再做 [a]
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

/// 移到 [center]、乘 [scale]
class _Normalizer {
  const _Normalizer(this.center, this.scale);
  final Offset center;
  final double scale;

  Offset map(Offset p) => (p - center) * scale;
  List<double> get matrix => [scale, 0, -scale * center.dx, 0, scale, -scale * center.dy, 0, 0, 1];
  List<double> get inverse => [1 / scale, 0, center.dx, 0, 1 / scale, center.dy, 0, 0, 1];
}

/// 最小二乘的法方程 AᵀA x = Aᵀb，一行一行地加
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

  /// 高斯消元，选主元。主元不到最大对角元的 [singular] 倍回 null。算完 [a]、[b] 就不能再用了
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
      // 写成「不大于」：不是数（NaN）的也算奇异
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
