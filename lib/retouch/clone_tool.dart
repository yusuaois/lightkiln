import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// Clone stamp: `out = mix(out, in(p + offset), cov·opacity)`, one draw per stroke.
final class CloneToolRuntime extends RetouchToolRuntime {
  const CloneToolRuntime();

  @override
  String get toolId => 'clone';

  @override
  Set<ShaderId> get shaders => const {ShaderId.retouchClone, ShaderId.dabCoverage};

  @override
  ui.Rect? readFootprint(RetouchStroke s) {
    final o = (s.data as OffsetToolData).offset;
    // One more ring for bilinear sampling.
    return retouchTargetBounds(s).shift(ui.Offset(o.x, o.y)).inflate(2);
  }

  @override
  TileRect? readPixels(RetouchStroke s, TileRect rect, RasterFrame frame) {
    final o = (s.data as OffsetToolData).offset;
    return shiftedReadRect(
      rect,
      Vec2(o.x * frame.width / frame.extent.width, o.y * frame.height / frame.extent.height),
      frame,
    );
  }

  @override
  Future<void> paint(RetouchPaintContext ctx, RetouchStroke s) async {
    final cov = await ctx.coverage(s.stroke);
    if (cov == null) return;
    final (img, rect) = cov;
    ctx.keepAlive.add(img);
    final o = ctx.offsetToPixels((s.data as OffsetToolData).offset);
    final u = NamedUniforms.of(ctx.shaders, ShaderId.retouchClone, wide: ctx.wide);
    u.vec4('uOffset', o.x, o.y, 1, 0);
    u.vec4('uCovFrame', rect.left, rect.top, rect.width, rect.height);
    final lim = ctx.sourcePixels;
    u.vec4('uSrcLimit', lim.left, lim.top, lim.right, lim.bottom);
    // The source has a fractional position. The shader interpolates by texel index of the layer.
    ctx.bindInput(u);
    u.sampler('uCoverage', img);
    u.debugExpectAll(shaderUniformNames[ShaderId.retouchClone]!);
    await ctx.draw(u, img, rect);
  }
}
