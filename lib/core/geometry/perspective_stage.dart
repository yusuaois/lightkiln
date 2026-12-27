part of 'geometry_chain.dart';

/// Row-major 3×3 matrix m[0..8], applied to column vectors (x, y, 1).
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

  /// Adjugate (det · inverse). Homogeneous maps ignore the factor, so this avoids dividing by det.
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

  /// Homogeneous coordinates (x, y, w).
  (double, double, double) apply(Vec2 p) => (
    m[0] * p.x + m[1] * p.y + m[2],
    m[3] * p.x + m[4] * p.y + m[5],
    m[6] * p.x + m[7] * p.y + m[8],
  );
}

/// Solves the homography H with H·(src[i], 1) ∝ (dst[i], 1) and h₂₂ = 1.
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
  // Gaussian elimination with partial pivoting.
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

/// Perspective stage: lens-corrected → perspective-corrected space, on the same W×H grid.
///
/// `sourceQuad` holds the corners of the output unit square (top left, top right, bottom right,
/// bottom left) as normalized positions in the input, as in `PerspectiveParams.sourceQuad`.
final class PerspectiveStage extends GeoStage {
  /// Output uv → input uv.
  final Mat3 normalizedInverse;

  /// Output pixels → input pixels.
  final Mat3 _inv;

  /// Input pixels → output pixels. The sign is chosen so that w > 0 inside the domain.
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
    // Make w > 0 at the center of the input quad.
    final c = p.sourceQuad.fold(Vec2.zero, (a, q) => a + q) * 0.25;
    final (_, _, wc) = fwd.apply(Vec2(c.x * w, c.y * h));
    if (wc < 0) fwd = fwd.scaled(-1);
    return PerspectiveStage._(hn, inv, fwd, p.isIdentity);
  }

  /// [normalizedInverse] as a column-major GLSL mat3.
  Float32List shaderMatrix() {
    final m = normalizedInverse.m;
    return Float32List.fromList([m[0], m[3], m[6], m[1], m[4], m[7], m[2], m[5], m[8]]);
  }

  /// Homogeneous matrix from input to output pixels, for a canvas.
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
    // The shader uses max(w, 1e-6); points with w ≤ 0 mean nothing.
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
