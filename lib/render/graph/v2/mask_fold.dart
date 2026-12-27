import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../../core/color/color_distance.dart';
import '../../../core/document/document.dart';
import '../../../core/geometry/geometry_chain.dart';
import '../../tiles/tile_id.dart';
import 'named_uniforms.dart';

/// Dart side of the mask fold. `foldMask`, identical in `mask_compose.frag` and `local_apply.frag`,
/// folds the components of a local adjustment into its coverage in one pass: c starts at 0, each
/// component applies c ← op(c, o·x), then come inversion and amount.
///
/// Sources of x:
/// - Brush and raster components: coverage warped to output space, one texture each.
/// - Linear and radial gradients: evaluated at the L0 output position of the pixel.
/// - Luminance and color ranges: read from the developed image.
/// For the effect, the fold runs inside `local_apply`, without an 8-bit image of the combined mask.
/// For the mask view (`Tap.mask`), `mask_compose` draws the same fold as an image.

/// Maximum number of components folded in one pass. Must match `MASK_COMPONENTS` in the shaders.
const int kMaskFoldComponents = 8;

/// Maximum number of those with a texture (`uCov0..2` in the shaders).
const int kMaskFoldTextures = 3;

/// An item of the fold.
final class MaskFoldItem {
  final MaskOp op;
  final double opacity;

  /// Coverage in output space, read from alpha: a brush or raster component, or the intermediate of
  /// the leading groups.
  final ui.Image? texture;

  /// Source of x when [texture] is null: [kLinear], [kRadial], [kRange] or [kColor], the values of
  /// `uCompOp[i].z` in the shaders.
  final double source;

  /// `uCompA[i]` / `uCompB[i]`
  final (double, double, double, double) a, b;

  /// The four colors of a color range: `uColorX[i]`, `uColorU[i]`, `uColorV[i]` and `uColorR[i]`.
  /// All 0 for other sources.
  final (double, double, double, double) colorX, colorU, colorV, colorR;

  const MaskFoldItem.texture(ui.Image this.texture, {this.op = MaskOp.add, this.opacity = 1})
    : source = 0,
      a = _zero,
      b = _zero,
      colorX = _zero,
      colorU = _zero,
      colorV = _zero,
      colorR = _zero;

  const MaskFoldItem.analytic(
    this.op,
    this.opacity,
    this.source,
    this.a, [
    this.b = _zero,
    this.colorX = _zero,
    this.colorU = _zero,
    this.colorV = _zero,
    this.colorR = _zero,
  ]) : texture = null;

  static const double kLinear = 3, kRadial = 4, kRange = 5, kColor = 6;
  static const _zero = (0.0, 0.0, 0.0, 0.0);

  /// Rounds to float32, as uniforms are rounded for the shader.
  static final _f32Buf = Float32List(1);
  static double _f32(double x) {
    _f32Buf[0] = x;
    return _f32Buf[0];
  }

  /// Item for a linear or radial gradient. [chain] maps its anchors forward to L0 output pixels.
  /// When an anchor has no image in the output (beyond the horizon), a linear gradient gives x = 0
  /// (‖e − s‖² → 0 in the shader), and for a radial gradient every pixel lies outside the ellipse.
  factory MaskFoldItem.gradient(MaskComponent c, GeometryChain chain) {
    switch (c) {
      case LinearGradientComponent():
        final s = chain.toOutput(c.start), e = chain.toOutput(c.end);
        final a = s != null && e != null ? (s.x, s.y, e.x, e.y) : _zero;
        return MaskFoldItem.analytic(c.op, c.opacity, kLinear, a);
      case RadialGradientComponent():
        final ctr = chain.toOutput(c.center);
        final sim = chain.similarityAt(c.center);
        if (ctr != null && sim != null) {
          // Pixels are rotated by −θ into the local coordinates of the ellipse. Compute cos and sin
          // here, because the shader needs them for every pixel.
          final angle = -sim.mapAngle(c.rotation);
          return MaskFoldItem.analytic(
            c.op,
            c.opacity,
            kRadial,
            (ctr.x, ctr.y, sim.scale * c.rx, sim.scale * c.ry),
            (math.cos(angle), math.sin(angle), c.feather, c.inverted ? 1.0 : 0.0),
          );
        }
        return MaskFoldItem.analytic(
          c.op,
          c.opacity,
          kRadial,
          (-1e9, -1e9, 1.0, 1.0),
          (1.0, 0.0, c.feather, c.inverted ? 1.0 : 0.0),
        );
      default:
        throw ArgumentError('not a gradient component: ${c.runtimeType}');
    }
  }

  /// Item for a luminance range.
  factory MaskFoldItem.range(LuminanceRangeComponent c) {
    final a = switch (c.curve) {
      LumPresetCurve(preset: LumPreset.shadows) => (0.0, 0.0, 0.0, 0.0),
      LumPresetCurve(preset: LumPreset.midtones) => (1.0, 0.0, 0.0, 0.0),
      LumPresetCurve(preset: LumPreset.highlights) => (2.0, 0.0, 0.0, 0.0),
      final LumCustomCurve cc => _customRange(cc),
    };
    return MaskFoldItem.analytic(c.op, c.opacity, kRange, a);
  }

  /// Returns (3, lo, hi, feather) of a custom curve for the shader. An upper end of 1 means no
  /// limit and becomes 2, so that pure white is included. With feather 0 the shader selects lo ≤
  /// luminance < hi, so both ends move out slightly to include grays exactly on them, however the
  /// GPU rounds.
  static (double, double, double, double) _customRange(LumCustomCurve c) {
    final hard = c.feather < _hardEdge;
    return (3.0, hard ? c.lo - _edgeSlack : c.lo, c.hi >= 1 ? 2.0 : (hard ? c.hi + _edgeSlack : c.hi), c.feather);
  }

  /// Feather below which the shader uses a hard edge instead of a transition (`rangeEdgeUp`).
  static const double _hardEdge = 1e-6;

  /// How far both ends move out for a hard edge. Much smaller than one 8-bit level.
  static const double _edgeSlack = 1e-4;

  /// Item for a color range, which must have at least one color (ranges without colors are not in
  /// the graph). Fills up to four with the first color, so that the shader needs no count. All
  /// divisions happen here: it passes 1 / feather and 1 / max(X, [kColorFollowFloor]).
  factory MaskFoldItem.color(ColorRangeComponent c) {
    final m = c.metric;
    final band = colorRangeBand(m, c.range);
    final f = [for (final s in c.samples) colorFeature(m, s[0], s[1], s[2])];
    (double, double, double, double) four(double Function(ColorFeature) of) => (
      of(f[0]),
      of(f.length > 1 ? f[1] : f[0]),
      of(f.length > 2 ? f[2] : f[0]),
      of(f.length > 3 ? f[3] : f[0]),
    );
    return MaskFoldItem.analytic(
      c.op,
      c.opacity,
      kColor,
      (band.threshold, 1 / band.feather, m.lumaWeight, m.follow),
      (
        switch (m) {
          ColorMetric.srgb => 0,
          ColorMetric.ycc => 1,
        },
        0,
        0,
        0,
      ),
      four((s) => s.x),
      four((s) => s.u),
      four((s) => s.v),
      four((s) => 1 / math.max(s.x, kColorFollowFloor)),
    );
  }

  /// Returns the luminance for luminance ranges: a weighted sum of encoded values with each channel
  /// clamped to 0–1, like `rangeMask` in the shader.
  static double luminance(double r, double g, double b) =>
      0.2126 * r.clamp(0.0, 1.0) + 0.7152 * g.clamp(0.0, 1.0) + 0.0722 * b.clamp(0.0, 1.0);

  /// Whether x is 0 everywhere on the L0 output rectangle [l0].
  ///
  /// Must be **conservative**: true only if the shader computes exactly 0 for every pixel, because
  /// the executor then skips the whole local adjustment and the result must stay bit-identical.
  /// Always false for textures and for luminance and color ranges.
  bool isZeroOn(ui.Rect l0) {
    if (texture != null) return false;
    if (source == kLinear) {
      // In linearMask of the shader, s and e are float32 uniforms, and dir = e − s, ‖dir‖² and t =
      // dot(p − s, dir) / ‖dir‖² are computed in float32, with x = smoothstep(0, 1, t). x is
      // exactly 0 ⇔ t ≤ 0 ⇔ the computed dot ≤ 0, since ‖dir‖² > 0.
      //
      // Use the float32 anchors and direction of the shader here, not double precision. Coordinates
      // of 4096–8192 are 2⁻¹¹ px apart in float32, which turns the direction by up to 2⁻¹² / ‖dir‖
      // radians and moves the line t = 0 by D·2⁻¹² / ‖dir‖ pixels at distance D from the start. For
      // a very short gradient that is more than half a pixel a few thousand pixels away.
      final sx = _f32(a.$1), sy = _f32(a.$2);
      final dx = _f32(_f32(a.$3) - sx), dy = _f32(_f32(a.$4) - sy);
      final lenSq = dx * dx + dy * dy;
      // Both handles in the same place: x = 0 in the shader when ‖dir‖² < 1e-12. Its float32 value
      // differs from this one by less than a millionth, so stay undecided within a factor of 2 of
      // the threshold.
      if (lenSq < 0.5e-12) return true;
      if (lenSq < 2e-12) return false;
      // N(p) = (p − s)·dir is affine in p, so its maximum on the rectangle is at a corner. The dot
      // of the shader differs from N by at most E = 2⁻¹⁹ · Σᵢ |dirᵢ|·(|pᵢ| + |sᵢ|). One
      // subtraction, two multiplications and one addition each err by less than 1 ulp for any
      // rounding mode, with or without fma, which makes less than 2⁻²¹ in total; the bound adds a
      // factor of 4. Using |p| + |s| also covers a compiler that rewrites it as p·dir − s·dir. Zero
      // everywhere only if max N ≤ −E, a margin of less than 0.04 px for an image 9504 px wide.
      var nMax = double.negativeInfinity, eMax = 0.0;
      for (final (x, y) in [(l0.left, l0.top), (l0.right, l0.top), (l0.left, l0.bottom), (l0.right, l0.bottom)]) {
        nMax = math.max(nMax, (x - sx) * dx + (y - sy) * dy);
        eMax = math.max(eMax, dx.abs() * (x.abs() + sx.abs()) + dy.abs() * (y.abs() + sy.abs()));
      }
      return nMax <= -eMax / (1 << 19);
    }
    if (source == kRadial) {
      // An inverted radial gradient is 1 outside the ellipse.
      if (b.$4 > 0.5) return false;
      // Axis-aligned bounds of the rotated ellipse, plus 1 L0 pixel and a thousandth of the radius:
      // a rectangle outside them has d > 1 and x = 0. b holds cos(−θ) and sin(−θ), of which only
      // the squares are used. The float32 errors of the shader (center, cos and sin below 0.01 px,
      // relative error of d about a millionth) are far smaller than this margin.
      final rx = math.max(a.$3, 1e-3), ry = math.max(a.$4, 1e-3);
      final cs = b.$1, sn = b.$2;
      final margin = 1 + 1e-3 * math.max(rx, ry);
      final ex = math.sqrt(rx * rx * cs * cs + ry * ry * sn * sn) + margin;
      final ey = math.sqrt(rx * rx * sn * sn + ry * ry * cs * cs) + margin;
      return l0.right <= a.$1 - ex || l0.left >= a.$1 + ex || l0.bottom <= a.$2 - ey || l0.top >= a.$2 + ey;
    }
    return false;
  }
}

/// Splits the components of a local adjustment into groups in order, each folded in one pass.
///
/// A group has at most [kMaskFoldComponents] items, of which [kMaskFoldTextures] have a texture.
/// From the second group on, the result of the previous one is the first item and takes a texture,
/// which leaves 7 items and 2 textures. Most adjustments need a single group.
List<List<MaskComponent>> maskFoldGroups(List<MaskComponent> components) {
  bool textured(MaskComponent c) => c is BrushComponent || c is RasterComponent;
  final groups = <List<MaskComponent>>[];
  var current = <MaskComponent>[];
  var items = 0, textures = 0;
  for (final c in components) {
    final t = textured(c) ? 1 : 0;
    if (items + 1 > kMaskFoldComponents || textures + t > kMaskFoldTextures) {
      groups.add(current);
      current = [];
      // The intermediate of the previous group takes one item and one texture.
      items = 1;
      textures = 1;
    }
    current.add(c);
    items++;
    textures += t;
  }
  groups.add(current);
  return groups;
}

/// Binds the uniforms and samplers of the fold (`uOutput`, `uMask`, `uCompOp/A/B`, `uColorX/U/V/R`,
/// `uCov0..2`, `uDeveloped`).
///
/// [rect] is the rectangle being drawn, in output layer pixels, and [lodScale] is 2^k.
/// [placeholder] is bound to unused samplers and never read. Passes for intermediates use `amount:
/// 1, invert: false`.
void bindMaskFold(
  NamedUniforms u, {
  required List<MaskFoldItem> items,
  required TileRect rect,
  required double lodScale,
  required double amount,
  required bool invert,
  required ui.Image placeholder,
  ui.Image? developed,
}) {
  assert(items.length <= kMaskFoldComponents, 'a pass can fold at most $kMaskFoldComponents components');
  final ops = <double>[], a = <double>[], b = <double>[];
  final colorX = <double>[], colorU = <double>[], colorV = <double>[], colorR = <double>[];
  final textures = <ui.Image>[];
  for (final it in items) {
    final double source;
    if (it.texture case final t?) {
      source = textures.length.toDouble();
      textures.add(t);
    } else {
      source = it.source;
    }
    ops.addAll([
      switch (it.op) {
        MaskOp.add => 0.0,
        MaskOp.subtract => 1.0,
        MaskOp.intersect => 2.0,
      },
      it.opacity.clamp(0.0, 1.0),
      source,
      0.0,
    ]);
    a.addAll([it.a.$1, it.a.$2, it.a.$3, it.a.$4]);
    b.addAll([it.b.$1, it.b.$2, it.b.$3, it.b.$4]);
    colorX.addAll([it.colorX.$1, it.colorX.$2, it.colorX.$3, it.colorX.$4]);
    colorU.addAll([it.colorU.$1, it.colorU.$2, it.colorU.$3, it.colorU.$4]);
    colorV.addAll([it.colorV.$1, it.colorV.$2, it.colorV.$3, it.colorV.$4]);
    colorR.addAll([it.colorR.$1, it.colorR.$2, it.colorR.$3, it.colorR.$4]);
  }
  assert(textures.length <= kMaskFoldTextures, 'a pass can have at most $kMaskFoldTextures components with a texture');
  // L0 position of the top-left corner of this rectangle.
  u.vec4('uOutput', rect.left * lodScale, rect.top * lodScale, lodScale, 0);
  u.vec4('uMask', items.length.toDouble(), amount.clamp(0.0, 1.0), invert ? 1 : 0, 0);
  u.vec4Array('uCompOp', ops);
  u.vec4Array('uCompA', a);
  u.vec4Array('uCompB', b);
  u.vec4Array('uColorX', colorX);
  u.vec4Array('uColorU', colorU);
  u.vec4Array('uColorV', colorV);
  u.vec4Array('uColorR', colorR);
  for (var i = 0; i < kMaskFoldTextures; i++) {
    u.sampler('uCov$i', i < textures.length ? textures[i] : placeholder);
  }
  u.sampler('uDeveloped', developed ?? placeholder);
}
