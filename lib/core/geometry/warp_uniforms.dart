part of 'geometry_chain.dart';

/// Geometry uniforms of `assets/shaders/core/geometry_warp.frag`.
///
/// The shader maps an output LOD pixel with [toLensCorrected] to lens-corrected full-size pixels,
/// then inverts the lens polynomial of [GeometryChain] (Newton, clamped to [rMono]) to reach
/// canonical space. The matrix already divides out the lens scale: the shader solves the
/// polynomial, the fold and the vignetting radius without it, whereas [GeoSpace.lensCorrected]
/// includes it.
///
/// Pixel i of output LOD k covers `[i·2^k, (i+1)·2^k)` at full size. The crop offset is rounded
/// only at full size ([CropStage]), so at LOD k it can be fractional.
@immutable
final class WarpGeometry {
  /// Output LOD pixels (drawing coordinates) → lens-corrected full-size pixels without the lens
  /// scale.
  ///
  /// Homogeneous, row-major m[0..8], w > 0 inside the domain.
  final Float64List toLensCorrected;

  /// Whether the polynomial is the identity, so the shader skips the inverse. The scale is in the
  /// matrix and does not count.
  final bool lensIdentity;

  /// Optical center in full-size pixels.
  final Vec2 lensCenter;

  /// Half diagonal in full-size pixels.
  final double lensRadius;
  final double k1, k2, k3, k4, k5;

  /// End of the monotonic range in half diagonals. Output radii above [fAtMono] have no preimage.
  final double rMono;
  final double fAtMono;

  /// Full-size pixels per output LOD pixel, 2^k.
  final double lodScale;

  /// Size at output LOD k: `ceil(full output size / 2^k)`.
  final Size2i outputSize;

  const WarpGeometry._({
    required this.toLensCorrected,
    required this.lensIdentity,
    required this.lensCenter,
    required this.lensRadius,
    required this.k1,
    required this.k2,
    required this.k3,
    required this.k4,
    required this.k5,
    required this.rMono,
    required this.fAtMono,
    required this.lodScale,
    required this.outputSize,
  });

  /// Canonical point of the output LOD position [q] (drawing coordinates), computed like the
  /// shader.
  ///
  /// With the same number of [iterations] the result differs from the shader only by float32
  /// rounding. Null without a preimage (perspective w ≤ 0 or beyond the lens fold).
  Vec2? canonicalOf(Vec2 q, {int iterations = kWarpNewtonIterations}) {
    final s = shaderSample(q, iterations: iterations);
    return s.valid ? s.c : null;
  }

  /// A copy of the shader's `toCanonical`: the canonical point of [q] and whether it has a
  /// preimage.
  ///
  /// The shader also returns a point without a preimage and samples there in image mode: w ≤ 0 is
  /// evaluated at w = 1e-6, and beyond the fold the radius is clamped to [rMono].
  ({Vec2 c, bool valid}) shaderSample(Vec2 q, {int iterations = kWarpNewtonIterations}) {
    final m = toLensCorrected;
    final w = m[6] * q.x + m[7] * q.y + m[8];
    var valid = w > 0;
    final ws = math.max(w, 1e-6);
    final x = Vec2(
      (m[0] * q.x + m[1] * q.y + m[2]) / ws,
      (m[3] * q.x + m[4] * q.y + m[5]) / ws,
    );
    if (lensIdentity) return (c: x, valid: valid);
    final d = x - lensCenter;
    final len = d.length;
    if (!(len > 1e-9)) return (c: x, valid: valid);
    final rOut = len / math.max(lensRadius, 1e-6);
    final poly = LensPoly._(k1, k2, k3, k4, k5, rMono);
    double rho;
    if (rOut > fAtMono) {
      valid = false;
      rho = rMono;
    } else {
      rho = (rOut / math.max(poly.g(rOut), 1e-3)).clamp(0.0, rMono);
      for (var i = 0; i < iterations; i++) {
        final df = math.max(poly.df(rho), 1e-6);
        rho = (rho - (poly.f(rho) - rOut) / df).clamp(0.0, rMono);
      }
    }
    return (c: lensCenter + d * (rho / rOut), valid: valid);
  }

  /// Conservative bounds of the canonical coordinates the shader computes for output LOD pixels in
  /// [rect].
  ///
  /// For the G channel, before clamping. [rect] is an area, so supersampling positions are
  /// included. Takes `(n + 1)²` points with [canonicalOf] and expands their bounding box by twice
  /// the second differences: between two samples a function leaves the range of its end points by
  /// at most `h²·max|f″| / 8`, and a second difference is about `h²·f″`. For affine maps the bounds
  /// are the four corners.
  ///
  /// Null when a sample has no preimage. Coordinates change quickly near such pixels and the bounds
  /// would be meaningless, so the caller reads the whole layer.
  Rect? sampledBounds(Rect rect, {int n = 16}) {
    assert(n >= 2);
    final cols = n + 1;
    final xs = Float64List(cols * cols), ys = Float64List(cols * cols);
    for (var j = 0; j <= n; j++) {
      for (var i = 0; i <= n; i++) {
        final c = canonicalOf(
          Vec2(rect.left + rect.width * i / n, rect.top + rect.height * j / n),
        );
        if (c == null || !c.isFinite) return null;
        xs[j * cols + i] = c.x;
        ys[j * cols + i] = c.y;
      }
    }
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    var d2 = 0.0;
    for (var j = 0; j <= n; j++) {
      for (var i = 0; i <= n; i++) {
        final k = j * cols + i;
        minX = math.min(minX, xs[k]);
        maxX = math.max(maxX, xs[k]);
        minY = math.min(minY, ys[k]);
        maxY = math.max(maxY, ys[k]);
        if (i > 0 && i < n) {
          d2 = math.max(d2, (xs[k - 1] - 2 * xs[k] + xs[k + 1]).abs());
          d2 = math.max(d2, (ys[k - 1] - 2 * ys[k] + ys[k + 1]).abs());
        }
        if (j > 0 && j < n) {
          d2 = math.max(d2, (xs[k - cols] - 2 * xs[k] + xs[k + cols]).abs());
          d2 = math.max(d2, (ys[k - cols] - 2 * ys[k] + ys[k + cols]).abs());
        }
      }
    }
    final slack = 2 * d2 + 1e-3;
    return Rect.fromLTRB(minX - slack, minY - slack, maxX + slack, maxY + slack);
  }

  /// Texels of the input [layer] that the shader's bilinear sampling reads for output LOD pixels in
  /// [rect].
  ///
  /// An integer rectangle `[left, right) × [top, bottom)` clipped to the layer, or null when
  /// [sampledBounds] is null. Follows the order of the shader: canonical point, TCA scale [caRed] /
  /// [caBlue] of R and B around the optical center (image mode), clamp to [clampTo] (the source
  /// rectangle in image mode, none for coverage), layer pixels, clamp to the texel centers, then
  /// texels `floor(u)` and `floor(u) + 1`. One more texel on each side covers float32 rounding.
  Rect? sampledTexels(
    Rect rect,
    RasterFrame layer, {
    Rect? clampTo,
    double caRed = 1,
    double caBlue = 1,
  }) {
    final g = sampledBounds(rect);
    if (g == null) return null;
    var b = g;
    for (final k in [caRed, caBlue]) {
      if (k == 1) continue;
      final x0 = lensCenter.x + (b.left - lensCenter.x) * k;
      final x1 = lensCenter.x + (b.right - lensCenter.x) * k;
      final y0 = lensCenter.y + (b.top - lensCenter.y) * k;
      final y1 = lensCenter.y + (b.bottom - lensCenter.y) * k;
      b = b.expandToInclude(
        Rect.fromLTRB(math.min(x0, x1), math.min(y0, y1), math.max(x0, x1), math.max(y0, y1)),
      );
    }
    if (clampTo != null) {
      b = Rect.fromLTRB(
        b.left.clamp(clampTo.left, clampTo.right),
        b.top.clamp(clampTo.top, clampTo.bottom),
        b.right.clamp(clampTo.left, clampTo.right),
        b.bottom.clamp(clampTo.top, clampTo.bottom),
      );
    }
    final w = layer.width, h = layer.height;
    int index(double u, int size) => u.clamp(0.0, size - 1.0).floor();
    final i0 = index(layer.sampleIndexX(b.left), w), i1 = index(layer.sampleIndexX(b.right), w) + 1;
    final j0 = index(layer.sampleIndexY(b.top), h), j1 = index(layer.sampleIndexY(b.bottom), h) + 1;
    return Rect.fromLTRB(
      math.max(0, i0 - 1).toDouble(),
      math.max(0, j0 - 1).toDouble(),
      math.min(w, i1 + 2).toDouble(),
      math.min(h, j1 + 2).toDouble(),
    );
  }
}

/// Newton iterations of geometry_warp.frag. Must equal its constant `NEWTON_ITERATIONS`.
///
/// Fewer iterations leave errors of several pixels in strong barrel distortion, or miss the 0.01 px
/// limit near the fold.
const kWarpNewtonIterations = 8;

extension GeometryChainWarp on GeometryChain {
  /// Uniforms of geometry_warp at [outputLod]. [outputOrigin] is the drawing origin in full-size
  /// output space.
  ///
  /// Do not use [outputOrigin] for tiles: an origin inside the matrix changes float32 rounding, and
  /// a pixel would differ between a tile and the whole layer. The executor keeps the matrix and
  /// translates the canvas instead (`outputRect` of `runGeometryWarp`).
  WarpGeometry warpGeometry({required int outputLod, Vec2 outputOrigin = Vec2.zero}) {
    assert(outputLod >= 0);
    final s = math.pow(2, outputLod).toDouble();
    final out = outputSize;
    final size = Size2i(
      math.max(1, (out.width / s).ceil()),
      math.max(1, (out.height / s).ceil()),
    );
    // q (LOD pixel) → full-size output: o = s·q + origin; K⁻¹ adds the integer crop offset; O⁻¹ is
    // Linv·(x − outCenter) + inCenter. Together they form one affine map A.
    final li = orient._linearInv;
    final base = outputOrigin + crop.offset - orient.outCenter;
    final t = li.transform(base) + orient.inCenter;
    final a = Mat3(
      Float64List.fromList([
        s * li.a, s * li.b, t.x, //
        s * li.c, s * li.d, t.y,
        0, 0, 1,
      ]),
    );
    // H⁻¹: output → input pixels, the same matrix as in PerspectiveStage.inv.
    var m = perspective.isIdentity ? a : perspective._inv * a;
    if (lens.scale != 1) m = lens._unscale * m;
    final poly = lens.poly;
    return WarpGeometry._(
      toLensCorrected: Float64List.fromList(m.m),
      lensIdentity: poly.isIdentity,
      lensCenter: lens.center,
      lensRadius: lens.radius,
      k1: poly.k1,
      k2: poly.k2,
      k3: poly.k3,
      k4: poly.k4,
      k5: poly.k5,
      rMono: poly.rMono,
      fAtMono: poly.fAtMono,
      lodScale: s,
      outputSize: size,
    );
  }
}
