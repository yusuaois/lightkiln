import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/tiles/region_assembler.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// History brush: reads the same position, without an offset, of the snapshot at `Tap.retouched`.
/// Uses only denoise and retouch of the snapshot. Without a readable snapshot the stroke has no
/// effect, its data stays, and the UI says that the snapshot is missing.
final class HistoryToolRuntime extends RetouchToolRuntime {
  const HistoryToolRuntime();

  @override
  String get toolId => 'history';

  @override
  Set<ShaderId> get shaders => const {ShaderId.retouchHistory, ShaderId.dabCoverage};

  /// Reads the snapshot and not its own layer.
  @override
  ui.Rect? readFootprint(RetouchStroke s) => null;

  @override
  bool canRender(RetouchStroke s, EditDocument doc) {
    final id = (s.data as HistoryToolData).snapshotId;
    return id != null && doc.snapshotRefStatus(id) == SnapshotRefStatus.ok;
  }

  @override
  Future<void> paint(RetouchPaintContext ctx, RetouchStroke s) async {
    final id = (s.data as HistoryToolData).snapshotId;
    if (id == null) return;
    final cov = await ctx.coverage(s.stroke);
    if (cov == null) return;
    final (img, rect) = cov;
    ctx.keepAlive.add(img);
    final snap = await ctx.snapshot(id, TileRect.enclosing(rect));
    if (snap == null) return;
    if (ctx.wide) {
      final over = await cropRegion(snap.image, snap.rect, TileRect.enclosing(rect), deferred: ctx.deferred);
      return ctx.blendWide(over, img, rect);
    }
    final u = NamedUniforms.of(ctx.shaders, ShaderId.retouchHistory);
    u.vec4('uCovFrame', rect.left, rect.top, rect.width, rect.height);
    final r = snap.rect;
    u.vec4('uInRect', r.left.toDouble(), r.top.toDouble(), r.width.toDouble(), r.height.toDouble());
    u.float('uOpacity', 1);
    u.sampler('uSnapshot', snap.image);
    u.sampler('uCoverage', img);
    u.debugExpectAll(shaderUniformNames[ShaderId.retouchHistory]!);
    await ctx.draw(u, img, rect);
  }
}
