part of 'geometry_chain.dart';

/// Orientation stage: perspective-corrected (W×H) → oriented space (W_o×H_o, swapped for odd
/// quarter turns).
///
/// `x''' = T(c_o) · Rot(q·90° + straighten) · Flip(flipH, flipV) · T(−c) · x''`, which matches the
/// canvas calls `translate(c_o) → rotate → scale(flip) → translate(−c)`. Rotation is clockwise, y
/// points down.
final class OrientStage extends GeoStage {
  final Vec2 inCenter;
  final Vec2 outCenter;

  /// Rot · Flip
  final Mat2 linear;
  final Mat2 _linearInv;

  @override
  final bool isIdentity;

  OrientStage._(
    this.inCenter,
    this.outCenter,
    this.linear,
    this._linearInv,
    this.isIdentity,
  );

  factory OrientStage(OrientGeometry o, double w, double h) {
    final q = o.quarterTurns % 4;
    final c = Vec2(w / 2, h / 2);
    final co = q.isOdd ? Vec2(h / 2, w / 2) : c;
    // Exact values for multiples of 90°, like Skia, which snaps sin and cos to zero.
    double cs, sn;
    if (o.straighten == 0) {
      const table = [(1.0, 0.0), (0.0, 1.0), (-1.0, 0.0), (0.0, -1.0)];
      (cs, sn) = table[q];
    } else {
      final t = q * math.pi / 2 + o.straighten * math.pi / 180;
      cs = math.cos(t);
      sn = math.sin(t);
    }
    final fx = o.flipH ? -1.0 : 1.0, fy = o.flipV ? -1.0 : 1.0;
    final lin = Mat2(cs * fx, -sn * fy, sn * fx, cs * fy);
    return OrientStage._(c, co, lin, lin.inverse()!, o.isIdentity);
  }

  @override
  Vec2? fwd(Vec2 p) => linear.transform(p - inCenter) + outCenter;

  @override
  Vec2? inv(Vec2 q) => _linearInv.transform(q - outCenter) + inCenter;

  @override
  Mat2 jac(Vec2 p) => linear;
}

/// Crop stage: oriented → output space. The only place that rounds the offset and the output size.
///
/// Offset `(round(bx·W_o), round(by·H_o))`, output size `(round(bw·W_o), round(bh·H_o))`: the left
/// and top edges are off by ≤ 0.5 px, the right and bottom ones by ≤ 1 px. Whole-pixel offsets
/// avoid interpolation, so a crop with only orientation or flips stays as sharp as the source.
final class CropStage extends GeoStage {
  final Vec2 offset;
  final Size2i outputSize;

  @override
  final bool isIdentity;

  CropStage._(this.offset, this.outputSize, this.isIdentity);

  /// Sizes are limited to 1: numbers in a damaged file can be huge, and the output must not exceed
  /// the input.
  factory CropStage(CropBox b, double wo, double ho) => CropStage._(
    Vec2((b.x * wo).roundToDouble(), (b.y * ho).roundToDouble()),
    Size2i(
      math.max(1, (math.min(b.width, 1.0) * wo).round()),
      math.max(1, (math.min(b.height, 1.0) * ho).round()),
    ),
    b.isFull,
  );

  @override
  Vec2? fwd(Vec2 p) => p - offset;

  @override
  Vec2? inv(Vec2 q) => q + offset;

  @override
  Mat2 jac(Vec2 p) => Mat2.identity;
}
