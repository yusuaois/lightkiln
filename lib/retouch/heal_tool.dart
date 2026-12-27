import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/graph/v2/passes.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// Chroma limit k in sRGB encoded values: maximum length of the chroma part of the deviation of the
/// source from the membrane of its own surroundings.
const double kHealChromaLimit = 0.03;

/// Healing brush and spot heal: `out = mix(T, M_T + D′, cov·opacity)` (see
/// `assets/shaders/retouch/heal.frag`).
///
/// M_T and M_S are membranes that interpolate the colors just outside the target and the source
/// into the stroke. D = S − M_S is the deviation of the source from its surroundings, and D′ is D
/// with its chroma limited to [kHealChromaLimit]. The result has the texture of the source with
/// colors that match the boundary, and large areas of another color in the source only contribute
/// luminance. Works on the whole stroke at once, not dab by dab.
///
/// A push-pull pyramid computes the membranes. Premultiplied (X·w, w) around the stroke is reduced
/// level by level with a box filter, and each step saturates the weight to min(1, 4w), so that a
/// block with any known pixel counts as known. The coarsest level is normalized to opaque; then
/// each level is enlarged and the premultiplied values of the finer one are drawn over it. Without
/// saturation the weights would dilute, and the inside of long strokes would take its color from an
/// average over a large area. M_T and M_S are solved separately, because 8-bit intermediates cannot
/// hold the negative values of T − S.
///
/// Spot heal differs only in its sample offset, which is chosen automatically on commit and written
/// back (`spot_heal_search.dart`).
final class HealToolRuntime extends RetouchToolRuntime {
  @override
  final String toolId;

  const HealToolRuntime({required this.toolId});

  @override
  Set<ShaderId> get shaders => const {ShaderId.retouchHeal, ShaderId.dabCoverage};

  Vec2? _offset(RetouchStroke s) => switch (s.data) {
    final OffsetToolData d => d.offset,
    final SpotHealData d => d.offset,
    _ => null,
  };

  @override
  bool canRender(RetouchStroke s, EditDocument doc) => _offset(s) != null;

  @override
  ui.Rect? readFootprint(RetouchStroke s) {
    final o = _offset(s) ?? Vec2.zero;
    final target = retouchTargetBounds(s).inflate(healHalo(s.stroke));
    return target.expandToInclude(target.shift(ui.Offset(o.x, o.y))).inflate(2);
  }

  @override
  double coverageHalo(Stroke s) => healHalo(s);

  /// Returns the ring around the target (boundary, membrane) and the same shape shifted to the
  /// source (its boundary and deviation).
  @override
  TileRect? readPixels(RetouchStroke s, TileRect rect, RasterFrame frame) {
    final o = _offset(s) ?? Vec2.zero;
    final shifted = shiftedReadRect(
      rect,
      Vec2(o.x * frame.width / frame.extent.width, o.y * frame.height / frame.extent.height),
      frame,
    );
    return shifted.expandToInclude(shiftedReadRect(rect, Vec2.zero, frame));
  }

  @override
  bool get splittable => false;

  @override
  bool get hasMembranes => true;

  /// Binds the two membranes of `heal.frag`: a pyramid level or a membrane on the heal frame. All
  /// modes read them 1:1 at texel centers, without filtering (`FilterQuality.none`).
  static void bindMembranes(NamedUniforms u, ui.Image membrane, ui.Image sourceMembrane) {
    u.sampler('uMembrane', membrane);
    u.sampler('uSourceMembrane', sourceMembrane);
  }

  @override
  Future<void> paint(RetouchPaintContext ctx, RetouchStroke s) async {
    final off = _offset(s);
    if (off == null) return;
    final cov = await ctx.coverage(s.stroke, halo: healHalo(s.stroke));
    if (cov == null) return;
    final (covImg, rect) = cov;
    ctx.keepAlive.add(covImg);
    final o = ctx.offsetToPixels(off);
    final w = rect.width.round(), h = rect.height.round();

    // Returns the width of a pyramid level in pixels.
    int widthOf(ui.Image level) => ctx.wide ? level.width ~/ 2 : level.width;

    NamedUniforms base(double mode, ui.Image membrane, ui.Image sourceMembrane, double auxX, double auxY) {
      final u = NamedUniforms.of(ctx.shaders, ShaderId.retouchHeal, wide: ctx.wide);
      u.vec4('uOffset', o.x, o.y, 1, mode);
      u.vec4('uCovFrame', rect.left, rect.top, rect.width, rect.height);
      final lim = ctx.sourcePixels;
      if (mode == 3 || mode == 5) {
        // Push, and pull of the wide variant: uSrcLimit.xy is the size of the previous level.
        final from = mode == 3 ? membrane : sourceMembrane;
        u.vec4('uSrcLimit', widthOf(from).toDouble(), from.height.toDouble(), 0, 0);
      } else {
        u.vec4('uSrcLimit', lim.left, lim.top, lim.right, lim.bottom);
      }
      u.vec2('uAux', auxX, auxY);
      // The segment input has a fractional position. The shader interpolates by texel index of the
      // layer.
      ctx.bindInput(u);
      u.sampler('uCoverage', covImg);
      bindMembranes(u, membrane, sourceMembrane);
      u.debugExpectAll(shaderUniformNames[ShaderId.retouchHeal]!);
      return u;
    }

    final temps = <ui.Image>[];
    // Membrane passes are deferred only when a live session measures computing one per frame.
    // Usually ([RetouchPaintContext.deferred] is false) each pass is awaited.
    final deferred = ctx.deferred;
    // Coarsest level needed: the largest square inside the stroke, with its antialiased edge, has
    // an edge ≤ (R + 2)·√2. Once the block edge 2^j exceeds it, every block contains pixels outside
    // the stroke, which are all known.
    final rCanvas = s.stroke.radius * math.max(ctx.scaleX, 1e-9);
    final topLevel = (math.log(math.max(2.0, (rCanvas + 2) * math.sqrt2)) / math.ln2).ceil() + 1;

    /// Returns the membrane of the surroundings (mode 0: target, mode 4: source), opaque and of the
    /// size of the heal frame.
    Future<ui.Image> membrane(double boundaryMode) async {
      // Boundary: (X·w, w).
      final levels = <ui.Image>[
        await passToImage(base(boundaryMode, covImg, covImg, 0, 0), w, h, deferred: deferred),
      ];
      temps.add(levels.first);
      // Push: halve with a 2×2 box filter and saturate the weight to min(1, 4w) in one pass, until
      // the level is ≤ 2×2 or its blocks are wider than the stroke. From [topLevel] on everything
      // is known, so coarser levels do not change the result.
      while ((widthOf(levels.last) > 2 || levels.last.height > 2) && levels.length <= topLevel) {
        final l = levels.last;
        final nw = math.max(1, (widthOf(l) + 1) ~/ 2), nh = math.max(1, (l.height + 1) ~/ 2);
        final next = await passToImage(
          base(3, l, covImg, nw.toDouble(), nh.toDouble()),
          nw,
          nh,
          deferred: deferred,
        );
        temps.add(next);
        levels.add(next);
      }
      // Normalize the coarsest level to opaque.
      final top = levels.last;
      var filled = await passToImage(
        base(1, top, covImg, widthOf(top).toDouble(), top.height.toDouble()),
        widthOf(top),
        top.height,
        deferred: deferred,
      );
      // Pull: enlarge the opaque level by exactly 2, aligned with the 2×2 blocks of the push (the
      // extra row or column of odd sizes falls outside the canvas), and draw the premultiplied
      // values of this level over it with srcOver.
      for (var i = levels.length - 2; i >= 0; i--) {
        final l = levels[i];
        final coarse = filled;
        if (ctx.wide) {
          final lw = widthOf(l), lh = l.height;
          filled = await passToImage(base(5, l, coarse, lw.toDouble(), lh.toDouble()), lw, lh, deferred: deferred);
          coarse.dispose();
          continue;
        }
        filled = await drawToImage(l.width, l.height, deferred: deferred, (c) {
          c.drawImageRect(
            coarse,
            ui.Rect.fromLTWH(0, 0, coarse.width.toDouble(), coarse.height.toDouble()),
            ui.Rect.fromLTWH(0, 0, 2.0 * coarse.width, 2.0 * coarse.height),
            ui.Paint()..filterQuality = ui.FilterQuality.low,
          );
          c.drawImage(l, ui.Offset.zero, ui.Paint());
        });
        coarse.dispose();
      }
      return filled;
    }

    try {
      // Both membranes depend only on the segment input. The executor caches them (ctx.membranes)
      // and computes them only when missing.
      Future<List<ui.Image>> compute() async {
        final mt = await membrane(0);
        try {
          return [mt, await membrane(4)];
        } catch (_) {
          mt.dispose();
          rethrow;
        }
      }

      final pair = await (ctx.membranes?.call(s, compute) ?? compute());
      ctx.keepAlive.addAll(pair);
      final mt = pair[0], ms = pair[1];
      // Apply: draw onto the segment canvas.
      await ctx.draw(base(2, mt, ms, kHealChromaLimit, 0), covImg, rect);
    } finally {
      for (final t in temps) {
        t.dispose();
      }
    }
  }
}
