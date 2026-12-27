import 'dart:math' as math;
import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show Matrix4;

import 'raster_frame.dart';
import 'similarity.dart';
import 'source_info.dart';
import 'vec.dart';

export 'source_info.dart';

part 'lens_stage.dart';
part 'perspective_stage.dart';
part 'orient_crop_stage.dart';
part 'warp_uniforms.dart';

/// Spaces of the geometry chain in forward order. Stage i maps space i to space i + 1.
///
/// - [canonical]: the decoded source image; all edit data is stored here
/// - [lensCorrected]: after lens correction, including its scale
/// - [perspectiveCorrected]: after perspective correction
/// - [oriented]: after 90° orientation, straighten and flip, before the crop; the crop box refers
///   to it
/// - [output]: after the crop
enum GeoSpace { canonical, lensCorrected, perspectiveCorrected, oriented, output }

/// Lens distortion. TCA and vignetting are not included, they do not change coordinates.
@immutable
final class LensGeometry {
  final double k1, k2, k3, k4, k5;

  /// Optical center, normalized.
  final double centerX, centerY;

  /// Scale around the optical center after the polynomial. Positive, > 1 enlarges.
  final double scale;

  const LensGeometry({
    this.k1 = 0,
    this.k2 = 0,
    this.k3 = 0,
    this.k4 = 0,
    this.k5 = 0,
    this.centerX = 0.5,
    this.centerY = 0.5,
    this.scale = 1,
  }) : assert(scale > 0);

  static const none = LensGeometry();

  bool get isIdentity =>
      k1 == 0 && k2 == 0 && k3 == 0 && k4 == 0 && k5 == 0 && scale == 1;

  @override
  bool operator ==(Object other) =>
      other is LensGeometry &&
      other.k1 == k1 &&
      other.k2 == k2 &&
      other.k3 == k3 &&
      other.k4 == k4 &&
      other.k5 == k5 &&
      other.centerX == centerX &&
      other.centerY == centerY &&
      other.scale == scale;

  @override
  int get hashCode => Object.hash(k1, k2, k3, k4, k5, centerX, centerY, scale);
}

/// Perspective, given by the corners of the output unit square (top left, top right, bottom right,
/// bottom left) as normalized positions in the input.
@immutable
final class PerspectiveGeometry {
  final List<Vec2> sourceQuad;

  const PerspectiveGeometry([this.sourceQuad = unitSquare]);

  static const unitSquare = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)];
  static const none = PerspectiveGeometry();

  bool get isIdentity => listEquals(sourceQuad, unitSquare);

  @override
  bool operator ==(Object other) =>
      other is PerspectiveGeometry && listEquals(other.sourceQuad, sourceQuad);

  @override
  int get hashCode => Object.hashAll(sourceQuad);
}

/// 90° orientation, straighten and flip.
@immutable
final class OrientGeometry {
  /// 0–3 for 0°, 90°, 180°, 270°. Clockwise, because y points down.
  final int quarterTurns;

  /// Straighten angle in degrees.
  final double straighten;
  final bool flipH;
  final bool flipV;

  const OrientGeometry({
    this.quarterTurns = 0,
    this.straighten = 0,
    this.flipH = false,
    this.flipV = false,
  });

  static const none = OrientGeometry();

  bool get isIdentity =>
      quarterTurns % 4 == 0 && straighten == 0 && !flipH && !flipV;

  bool get swapsAxes => quarterTurns.isOdd;

  @override
  bool operator ==(Object other) =>
      other is OrientGeometry &&
      other.quarterTurns == quarterTurns &&
      other.straighten == straighten &&
      other.flipH == flipH &&
      other.flipV == flipV;

  @override
  int get hashCode => Object.hash(quarterTurns, straighten, flipH, flipV);
}

/// Crop box: a normalized rectangle in oriented space.
@immutable
final class CropBox {
  final double x, y, width, height;

  const CropBox({this.x = 0, this.y = 0, this.width = 1, this.height = 1});

  static const full = CropBox();

  bool get isFull => x == 0 && y == 0 && width == 1 && height == 1;

  @override
  bool operator ==(Object other) =>
      other is CropBox &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);
}

@immutable
final class GeometryParams {
  final LensGeometry lens;
  final PerspectiveGeometry perspective;
  final OrientGeometry orient;
  final CropBox crop;

  const GeometryParams({
    this.lens = LensGeometry.none,
    this.perspective = PerspectiveGeometry.none,
    this.orient = OrientGeometry.none,
    this.crop = CropBox.full,
  });

  static const identity = GeometryParams();

  bool get isIdentity =>
      lens.isIdentity &&
      perspective.isIdentity &&
      orient.isIdentity &&
      crop.isFull;

  GeometryParams copyWith({
    LensGeometry? lens,
    PerspectiveGeometry? perspective,
    OrientGeometry? orient,
    CropBox? crop,
  }) => GeometryParams(
    lens: lens ?? this.lens,
    perspective: perspective ?? this.perspective,
    orient: orient ?? this.orient,
    crop: crop ?? this.crop,
  );

  @override
  bool operator ==(Object other) =>
      other is GeometryParams &&
      other.lens == lens &&
      other.perspective == perspective &&
      other.orient == orient &&
      other.crop == crop;

  @override
  int get hashCode => Object.hash(lens, perspective, orient, crop);
}

/// Canvas matrix of a linear part, such as a Jacobian.
Matrix4 matrix4FromLinear(Mat2 m) => Matrix4(
  m.a, m.c, 0, 0, //
  m.b, m.d, 0, 0,
  0, 0, 1, 0,
  0, 0, 0, 1,
);

/// One stage of the chain. Forward map, inverse and Jacobian come from the same parameters.
///
/// [fwd] returns null only in the perspective stage, for points beyond the horizon (w ≤ 0). [inv]
/// returns null outside the domain (perspective w ≤ 0 or the lens fold).
sealed class GeoStage {
  bool get isIdentity;
  Vec2? fwd(Vec2 p);
  Vec2? inv(Vec2 p);

  /// Jacobian of the forward map at [p], a point in the input space of the stage.
  Mat2 jac(Vec2 p);
}

/// The only description of the geometry: lens → perspective → orientation → crop box.
///
/// Coordinate conversions, canvas matrices and uniforms of geometry shaders must come from here.
/// Coordinates are pixels of each space; pixel i has its center at i + 0.5 (see [pixelCenter]). Use
/// [normToPx] and [pxToNorm] for normalized coordinates instead of dividing by the width by hand.
@immutable
final class GeometryChain {
  final SourceInfo source;
  final GeometryParams params;

  final LensStage lens;
  final PerspectiveStage perspective;
  final OrientStage orient;
  final CropStage crop;

  const GeometryChain._(
    this.source,
    this.params,
    this.lens,
    this.perspective,
    this.orient,
    this.crop,
  );

  /// The only way to create a chain.
  factory GeometryChain.of(SourceInfo src, GeometryParams g) {
    final w = src.width.toDouble(), h = src.height.toDouble();
    final wo = g.orient.swapsAxes ? h : w;
    final ho = g.orient.swapsAxes ? w : h;
    return GeometryChain._(
      src,
      g,
      LensStage(g.lens, w, h),
      PerspectiveStage(g.perspective, w, h),
      OrientStage(g.orient, w, h),
      CropStage(g.crop, wo, ho),
    );
  }

  /// The stages, for tests and debugging. Stage i maps [GeoSpace] i to i + 1.
  List<GeoStage> get stages => [lens, perspective, orient, crop];

  /// Full-size output size. [CropStage] defines the rounding.
  Size2i get outputSize => crop.outputSize;

  /// Size in oriented space, before the crop. Used while editing the crop.
  Size2i get orientedSize => params.orient.swapsAxes
      ? Size2i(source.height, source.width)
      : Size2i(source.width, source.height);

  /// Fingerprint of the geometry for cache keys.
  ///
  /// Covers only the grid size and the parameters: orientation convention and decoder do not affect
  /// geometry.
  int get fp => Object.hash(source.width, source.height, params);

  /// Chains with the same grid size and parameters are equal, since the stages follow from them.
  @override
  bool operator ==(Object other) =>
      other is GeometryChain &&
      other.source.sameGrid(source) &&
      other.params == params;

  @override
  int get hashCode => fp;

  /// Size of a space in pixels.
  Size sizeOf(GeoSpace s) => switch (s) {
    GeoSpace.canonical ||
    GeoSpace.lensCorrected ||
    GeoSpace.perspectiveCorrected => Size(
      source.width.toDouble(),
      source.height.toDouble(),
    ),
    GeoSpace.oriented => Size(
      orientedSize.width.toDouble(),
      orientedSize.height.toDouble(),
    ),
    GeoSpace.output => Size(
      outputSize.width.toDouble(),
      outputSize.height.toDouble(),
    ),
  };

  /// Frame of a [w]×[h] bitmap that covers all of space [s], such as a proxy, guide or mask
  /// texture.
  RasterFrame frameOf(GeoSpace s, int w, int h) {
    final sz = sizeOf(s);
    return RasterFrame.covering(sz.width, sz.height, w, h);
  }

  /// Converts normalized coordinates of space [s] to pixels.
  Vec2 normToPx(GeoSpace s, Vec2 n) {
    final sz = sizeOf(s);
    return Vec2(n.x * sz.width, n.y * sz.height);
  }

  /// Converts pixels of space [s] to normalized coordinates.
  Vec2 pxToNorm(GeoSpace s, Vec2 p) {
    final sz = sizeOf(s);
    return Vec2(p.x / sz.width, p.y / sz.height);
  }

  // ---- Points ----

  /// Maps a point from space [from] to space [to], in either direction. Null outside the domain.
  Vec2? map(Vec2 p, {required GeoSpace from, required GeoSpace to}) {
    final st = stages;
    Vec2? q = p;
    if (from.index <= to.index) {
      for (var i = from.index; i < to.index && q != null; i++) {
        q = st[i].fwd(q);
      }
    } else {
      for (var i = from.index - 1; i >= to.index && q != null; i--) {
        q = st[i].inv(q);
      }
    }
    return q;
  }

  /// Like [map], with normalized coordinates on both sides.
  Vec2? mapNorm(Vec2 n, {required GeoSpace from, required GeoSpace to}) {
    final q = map(normToPx(from, n), from: from, to: to);
    return q == null ? null : pxToNorm(to, q);
  }

  /// Maps canonical to output coordinates, in closed form.
  Vec2? toOutput(Vec2 c) =>
      map(c, from: GeoSpace.canonical, to: GeoSpace.output);

  /// Maps output to canonical coordinates. Null outside the domain (perspective w ≤ 0 or the lens
  /// fold).
  Vec2? toCanonical(Vec2 o) =>
      map(o, from: GeoSpace.output, to: GeoSpace.canonical);

  /// Maps canonical to oriented coordinates, for crop editing.
  Vec2? toOriented(Vec2 c) =>
      map(c, from: GeoSpace.canonical, to: GeoSpace.oriented);

  Vec2? orientedToCanonical(Vec2 p) =>
      map(p, from: GeoSpace.oriented, to: GeoSpace.canonical);

  // ---- Local linearization ----

  /// ∂to/∂from at [p] in space [from], from the analytic Jacobians of the stages. Forward direction
  /// only.
  Mat2? jacobian(
    Vec2 p, {
    GeoSpace from = GeoSpace.canonical,
    GeoSpace to = GeoSpace.output,
  }) {
    assert(from.index <= to.index);
    final st = stages;
    var j = Mat2.identity;
    Vec2? q = p;
    for (var i = from.index; i < to.index; i++) {
      if (q == null) return null;
      j = st[i].jac(q) * j;
      q = st[i].fwd(q);
    }
    return q == null ? null : j;
  }

  /// Polar decomposition of the Jacobian: s = √|det J| and Q, the nearest orthogonal matrix, which
  /// may include a reflection.
  Similarity? similarityAt(
    Vec2 p, {
    GeoSpace from = GeoSpace.canonical,
    GeoSpace to = GeoSpace.output,
  }) {
    final j = jacobian(p, from: from, to: to);
    return j == null ? null : Similarity.fromJacobian(j);
  }

  // ---- Regions: conservative bounds for tile dependencies and dirty regions ----

  /// Bounding box of [r] mapped from space [from] to [to], expanded by [pad] pixels.
  ///
  /// Samples the border and a grid inside. Null when every sample is outside the domain.
  Rect? boundsOf(
    Rect r, {
    required GeoSpace from,
    required GeoSpace to,
    double pad = 0,
  }) {
    const n = 32;
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = 0; i <= n; i++) {
      for (var j = 0; j <= n; j++) {
        if (i != 0 && i != n && j != 0 && j != n && (i + j).isOdd) continue;
        final p = Vec2(
          r.left + r.width * i / n,
          r.top + r.height * j / n,
        );
        final q = map(p, from: from, to: to);
        if (q == null || !q.isFinite) continue;
        minX = math.min(minX, q.x);
        minY = math.min(minY, q.y);
        maxX = math.max(maxX, q.x);
        maxY = math.max(maxY, q.y);
      }
    }
    if (!minX.isFinite) return null;
    // Allow for curvature between the samples: expand by 1 / n of the larger side.
    final slack = math.max(maxX - minX, maxY - minY) / n;
    return Rect.fromLTRB(
      minX - pad - slack,
      minY - pad - slack,
      maxX + pad + slack,
      maxY + pad + slack,
    );
  }

  Rect? canonicalBoundsOf(Rect outputRect, {double pad = 0}) => boundsOf(
    outputRect,
    from: GeoSpace.output,
    to: GeoSpace.canonical,
    pad: pad,
  );

  Rect? outputBoundsOf(Rect canonicalRect, {double pad = 0}) => boundsOf(
    canonicalRect,
    from: GeoSpace.canonical,
    to: GeoSpace.output,
    pad: pad,
  );

  /// Canonical LOD used by the whole layer at output LOD k, the same for all tiles to avoid
  /// sharpness seams.
  ///
  /// With s the largest local scale of the image (output pixels per canonical pixel), m = ⌊k − log₂
  /// s⌋. A scale below [lodSlack] does not read a finer level: lens correction always enlarges some
  /// area a little, and a finer level means four times the pixels in canonical space.
  int canonicalLodFor(int outputLod) {
    var sMax = 0.0;
    const n = 4;
    for (var i = 0; i <= n; i++) {
      for (var j = 0; j <= n; j++) {
        final p = Vec2(source.width * i / n, source.height * j / n);
        final s = similarityAt(p)?.scale;
        if (s != null && s.isFinite) sMax = math.max(sMax, s);
      }
    }
    if (sMax <= 0) return outputLod;
    if (sMax > 1) sMax = math.max(1, sMax / lodSlack);
    return math.max(0, (outputLod - math.log(sMax) / math.ln2).floor());
  }

  /// A quarter of a level, see [canonicalLodFor].
  static final double lodSlack = math.pow(2, 0.25).toDouble();

  /// Whether the geometry interpolates: lens, perspective or straighten.
  ///
  /// Multiples of 90°, flips and the crop offset map pixel centers to pixel centers.
  bool get resamples =>
      !lens.isIdentity || !perspective.isIdentity || params.orient.straighten != 0;

  /// Canonical level that geometry_warp reads at output LOD k: [canonicalLodFor], or one level
  /// finer when the geometry interpolates.
  ///
  /// Bilinear interpolation on the coarser level adds a triangle filter 2^m wide on top of the box
  /// downsampling, which makes the result visibly softer than a full-size render that is then
  /// reduced. The finer level costs four times the pixels in canonical space; nodes in output space
  /// are not affected.
  int warpSourceLodFor(int outputLod) {
    final m = canonicalLodFor(outputLod);
    return resamples ? math.max(0, m - 1) : m;
  }

  // ---- Per-pixel mapping for sampling on the CPU ----

  /// Maps the center of every pixel of [frame] in space [from] to space [to] and calls [visit]`(i,
  /// j, x, y)`. Pixels outside the domain are skipped.
  ///
  /// Without a lens stage in between, a 3×3 matrix is used. With one, exact values on a grid of
  /// [cell] pixels are interpolated bilinearly. Cells with a node outside the domain are evaluated
  /// per pixel.
  void forEachPixelCenter(
    RasterFrame frame, {
    required GeoSpace from,
    required GeoSpace to,
    required void Function(int i, int j, double x, double y) visit,
    int cell = 16,
  }) {
    final lo = math.min(from.index, to.index), hi = math.max(from.index, to.index);
    final hasLens = lo == 0 && hi > 0 && !lens.isIdentity;
    if (!hasLens) {
      // Projective: the forward matrix, or the adjugate for the inverse, which differs only by a
      // factor.
      var m = Mat3.diag(1, 1, 1);
      for (var k = math.max(lo, 1); k < hi; k++) {
        m = _stageMatrix(stages[k]) * m;
      }
      if (from.index > to.index) m = m.adjugate();
      // Make w > 0 at the center of the input.
      final cx = frame.extent.center.dx, cy = frame.extent.center.dy;
      if (m[6] * cx + m[7] * cy + m[8] < 0) m = m.scaled(-1);
      for (var j = 0; j < frame.height; j++) {
        final y = frame.centerY(j);
        for (var i = 0; i < frame.width; i++) {
          final x = frame.centerX(i);
          final w = m[6] * x + m[7] * y + m[8];
          if (w <= 0) continue;
          visit(
            i,
            j,
            (m[0] * x + m[1] * y + m[2]) / w,
            (m[3] * x + m[4] * y + m[5]) / w,
          );
        }
      }
      return;
    }

    final nx = (frame.width - 1) ~/ cell + 2, ny = (frame.height - 1) ~/ cell + 2;
    final gx = Float64List(nx * ny), gy = Float64List(nx * ny);
    final ok = List<bool>.filled(nx * ny, false);
    int nodeI(int a) => math.min(a * cell, frame.width - 1);
    int nodeJ(int b) => math.min(b * cell, frame.height - 1);
    for (var b = 0; b < ny; b++) {
      for (var a = 0; a < nx; a++) {
        final q = map(
          Vec2(frame.centerX(nodeI(a)), frame.centerY(nodeJ(b))),
          from: from,
          to: to,
        );
        if (q == null || !q.isFinite) continue;
        gx[b * nx + a] = q.x;
        gy[b * nx + a] = q.y;
        ok[b * nx + a] = true;
      }
    }
    for (var j = 0; j < frame.height; j++) {
      final b = math.min(j ~/ cell, ny - 2);
      final j0 = nodeJ(b), j1 = nodeJ(b + 1);
      final ty = j1 == j0 ? 0.0 : (j - j0) / (j1 - j0);
      for (var i = 0; i < frame.width; i++) {
        final a = math.min(i ~/ cell, nx - 2);
        final k00 = b * nx + a, k10 = k00 + 1, k01 = k00 + nx, k11 = k01 + 1;
        if (ok[k00] && ok[k10] && ok[k01] && ok[k11]) {
          final i0 = nodeI(a), i1 = nodeI(a + 1);
          final tx = i1 == i0 ? 0.0 : (i - i0) / (i1 - i0);
          final top = gx[k00] + (gx[k10] - gx[k00]) * tx;
          final bot = gx[k01] + (gx[k11] - gx[k01]) * tx;
          final topY = gy[k00] + (gy[k10] - gy[k00]) * tx;
          final botY = gy[k01] + (gy[k11] - gy[k01]) * tx;
          visit(i, j, top + (bot - top) * ty, topY + (botY - topY) * ty);
        } else {
          final q = map(
            Vec2(frame.centerX(i), frame.centerY(j)),
            from: from,
            to: to,
          );
          if (q != null && q.isFinite) visit(i, j, q.x, q.y);
        }
      }
    }
  }

  /// Forward homogeneous matrix of a projective stage. Must not be called for the lens stage.
  static Mat3 _stageMatrix(GeoStage st) => switch (st) {
    LensStage() => throw StateError('the lens stage is not projective'),
    PerspectiveStage p => p.isIdentity ? Mat3.diag(1, 1, 1) : p.forwardMatrix,
    OrientStage o => Mat3(
      Float64List.fromList([
        o.linear.a,
        o.linear.b,
        o.outCenter.x - o.linear.transform(o.inCenter).x,
        o.linear.c,
        o.linear.d,
        o.outCenter.y - o.linear.transform(o.inCenter).y,
        0,
        0,
        1,
      ]),
    ),
    CropStage c => Mat3(
      Float64List.fromList([1, 0, -c.offset.x, 0, 1, -c.offset.y, 0, 0, 1]),
    ),
  };

  // ---- For canvas and shaders ----

  /// Canvas matrix of the forward map from [from] to [to], homogeneous for perspective.
  ///
  /// Null when a lens stage that is not the identity lies in between, because it is not projective.
  Matrix4? canvasMatrix({required GeoSpace from, required GeoSpace to}) {
    assert(from.index <= to.index);
    var m = Mat3.diag(1, 1, 1);
    for (var i = from.index; i < to.index; i++) {
      final st = stages[i];
      if (st is LensStage) {
        if (!st.isIdentity) return null;
        continue;
      }
      m = _stageMatrix(st) * m;
    }
    final v = m.m;
    return Matrix4(
      v[0], v[3], 0, v[6], //
      v[1], v[4], 0, v[7],
      0, 0, 1, 0,
      v[2], v[5], 0, v[8],
    );
  }

  /// Inverse homography of the perspective stage: output uv → input uv, a column-major GLSL mat3.
  Float32List perspectiveShaderMatrix() => perspective.shaderMatrix();
}
