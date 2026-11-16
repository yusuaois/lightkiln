import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// 仿制（§3.1.8）：`out = mix(out, in(p + offset), cov·opacity)`，一笔一次 draw
final class CloneToolRuntime extends RetouchToolRuntime {
  const CloneToolRuntime();

  @override
  String get toolId => 'clone';

  @override
  Set<ShaderId> get shaders => const {ShaderId.retouchClone, ShaderId.dabCoverage};

  @override
  ui.Rect? readFootprint(RetouchStroke s) {
    final o = (s.data as OffsetToolData).offset;
    // 双线性取样多读一圈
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
    final u = NamedUniforms.of(ctx.shaders, ShaderId.retouchClone);
    u.vec4('uOffset', o.x, o.y, 1, 0);
    u.vec4('uCovFrame', rect.left, rect.top, rect.width, rect.height);
    final lim = ctx.sourcePixels;
    u.vec4('uSrcLimit', lim.left, lim.top, lim.right, lim.bottom);
    // 源在小数位置：shader 按层的像素下标自己做双线性
    ctx.bindInput(u);
    u.sampler('uCoverage', img);
    u.debugExpectAll(shaderUniformNames[ShaderId.retouchClone]!);
    ctx.canvas.drawRect(rect, ui.Paint()..shader = u.shader);
    u.dispose();
  }
}
