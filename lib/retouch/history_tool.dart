import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/tiles/region_assembler.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// H1 历史修饰画笔（§3.1.8、§3.5.2）：读快照文档的 `Tap.retouched` 的同一位置（没有偏移）。
/// 快照只用到降噪和修饰层；快照缺失、读不懂时这一笔不生效（数据保留，UI 提示「快照缺失」）
final class HistoryToolRuntime extends RetouchToolRuntime {
  const HistoryToolRuntime();

  @override
  String get toolId => 'history';

  @override
  Set<ShaderId> get shaders => const {ShaderId.retouchHistory, ShaderId.dabCoverage};

  /// 读快照，不读本层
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
