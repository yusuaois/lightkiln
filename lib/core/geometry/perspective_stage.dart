part of 'geometry_chain.dart';

/// 3×3 矩阵，行主序 m[0..8]，作用于齐次列向量 (x, y, 1)
final class Mat3 {
  final Float64List m;

  Mat3(this.m) : assert(m.length == 9);

  factory Mat3.diag(double a, double b, double c) =>
      Mat3(Float64List.fromList([a, 0, 0, 0, b, 0, 0, 0, c]));

  double operator [](int i) => m[i];

  Mat3 operator *(Mat3 o) {
    final r = Float64List(9);
    for (var i = 0; i < 3; i++) {
      for (var j = 0; j < 3; j++) {
        r[i * 3 + j] =
            m[i * 3] * o.m[j] + m[i * 3 + 1] * o.m[3 + j] + m[i * 3 + 2] * o.m[6 + j];
      }
    }
    return Mat3(r);
  }

  /// 伴随矩阵（= det · 逆）。齐次变换只关心比例，用它代替逆可以避开除以 det
  Mat3 adjugate() => Mat3(
    Float64List.fromList([
      m[4] * m[8] - m[5] * m[7],
      m[2] * m[7] - m[1] * m[8],
      m[1] * m[5] - m[2] * m[4],
      m[5] * m[6] - m[3] * m[8],
      m[0] * m[8] - m[2] * m[6],
      m[2] * m[3] - m[0] * m[5],
      m[3] * m[7] - m[4] * m[6],
      m[1] * m[6] - m[0] * m[7],
      m[0] * m[4] - m[1] * m[3],
    ]),
  );

  Mat3 scaled(double s) => Mat3(Float64List.fromList([for (final v in m) v * s]));

  /// 齐次坐标 (x, y, w)
  (double, double, double) apply(Vec2 p) => (
    m[0] * p.x + m[1] * p.y + m[2],
    m[3] * p.x + m[4] * p.y + m[5],
    m[6] * p.x + m[7] * p.y + m[8],
  );
}

/// 求单应 H，使 H·(src[i], 1) ∝ (dst[i], 1)，固定 h₂₂ = 1
///
/// 以前在 `lib/render/homography.dart`：那里第一组方程（X 那一行）把 h6、h7 的系数
/// 写反了（−y·X 放在 h6、−x·X 放在 h7）。四角是仿射形状（旧的「水平 / 垂直」滑块
/// 只会生成这种形状）时 h6 = h7 = 0，结果不受影响；真正的梯形会映射错位
Mat3 solveHomography(List<Vec2> src, List<Vec2> dst) {
  final a = List.generate(8, (_) => Float64List(9));
  for (var i = 0; i < 4; i++) {
    final x = src[i].x, y = src[i].y;
    final bx = dst[i].x, by = dst[i].y;
    a[2 * i]
      ..[0] = x
      ..[1] = y
      ..[2] = 1
      ..[6] = -x * bx
      ..[7] = -y * bx
      ..[8] = bx;
    a[2 * i + 1]
      ..[3] = x
      ..[4] = y
      ..[5] = 1
      ..[6] = -x * by
      ..[7] = -y * by
      ..[8] = by;
  }
  // 部分选主元高斯消元
  for (var col = 0; col < 8; col++) {
    var best = col;
    for (var row = col + 1; row < 8; row++) {
      if (a[row][col].abs() > a[best][col].abs()) best = row;
    }
    if (a[best][col].abs() < 1e-15) continue;
    final t = a[col];
    a[col] = a[best];
    a[best] = t;
    for (var row = col + 1; row < 8; row++) {
      final f = a[row][col] / a[col][col];
      for (var j = col; j < 9; j++) {
        a[row][j] -= f * a[col][j];
      }
    }
  }
  final h = Float64List(9)..[8] = 1;
  for (var i = 7; i >= 0; i--) {
    var s = a[i][8];
    for (var j = i + 1; j < 8; j++) {
      s -= a[i][j] * h[j];
    }
    h[i] = a[i][i].abs() > 1e-15 ? s / a[i][i] : 0.0;
  }
  return Mat3(h);
}

/// H 段：镜头校正后的空间 → 透视校正后的空间（同一个 W×H 网格）
///
/// [sourceQuad] 是输出单位正方形四角（左上、右上、右下、左下）在输入里的归一化位置，
/// 与 `PerspectiveParams.sourceQuad` 相同。`perspective.frag` 用的 uInvHomography
/// 就是 [normalizedInverse]（输出 uv → 输入 uv）
final class PerspectiveStage extends GeoStage {
  /// 输出 uv → 输入 uv
  final Mat3 normalizedInverse;

  /// 输出像素 → 输入像素（逆向）
  final Mat3 _inv;

  /// 输入像素 → 输出像素（正向），已调整符号，定义域内 w > 0
  final Mat3 _fwd;

  @override
  final bool isIdentity;

  PerspectiveStage._(this.normalizedInverse, this._inv, this._fwd, this.isIdentity);

  factory PerspectiveStage(PerspectiveGeometry p, double w, double h) {
    if (p.isIdentity) {
      final id = Mat3.diag(1, 1, 1);
      return PerspectiveStage._(id, id, id, true);
    }
    final hn = solveHomography(PerspectiveGeometry.unitSquare, p.sourceQuad);
    final s = Mat3.diag(w, h, 1);
    final sInv = Mat3.diag(1 / w, 1 / h, 1);
    final inv = s * hn * sInv;
    var fwd = inv.adjugate();
    // 让输入四边形中心处 w > 0
    final c = p.sourceQuad.fold(Vec2.zero, (a, q) => a + q) * 0.25;
    final (_, _, wc) = fwd.apply(Vec2(c.x * w, c.y * h));
    if (wc < 0) fwd = fwd.scaled(-1);
    return PerspectiveStage._(hn, inv, fwd, p.isIdentity);
  }

  /// `perspective.frag` 的 uInvHomography：GLSL mat3 列主序
  Float32List shaderMatrix() {
    final m = normalizedInverse.m;
    return Float32List.fromList([m[0], m[3], m[6], m[1], m[4], m[7], m[2], m[5], m[8]]);
  }

  /// 输入像素 → 输出像素的齐次矩阵（给 Canvas 用）
  Mat3 get forwardMatrix => _fwd;

  @override
  Vec2? fwd(Vec2 p) {
    final (x, y, wh) = _fwd.apply(p);
    if (wh <= 0) return null;
    return Vec2(x / wh, y / wh);
  }

  @override
  Vec2? inv(Vec2 q) {
    final (x, y, wh) = _inv.apply(q);
    // shader 里是 max(w, 1e-6)：w ≤ 0 的点没有意义
    if (wh <= 0) return null;
    return Vec2(x / wh, y / wh);
  }

  @override
  Mat2 jac(Vec2 p) {
    final m = _fwd.m;
    final (x, y, wh) = _fwd.apply(p);
    final w2 = wh * wh;
    return Mat2(
      (m[0] * wh - x * m[6]) / w2,
      (m[1] * wh - x * m[7]) / w2,
      (m[3] * wh - y * m[6]) / w2,
      (m[4] * wh - y * m[7]) / w2,
    );
  }
}
