import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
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
    final snap = await ctx.snapshot(id);
    if (snap == null) return;
    final cov = await ctx.coverage(s.stroke);
    if (cov == null) return;
    final (img, rect) = cov;
    ctx.keepAlive.add(img);
    final u = NamedUniforms.of(ctx.shaders, ShaderId.retouchHistory);
    u.vec4('uCovFrame', rect.left, rect.top, rect.width, rect.height);
    u.vec2('uSize', snap.width.toDouble(), snap.height.toDouble());
    u.float('uOpacity', 1);
    u.sampler('uSnapshot', snap);
    u.sampler('uCoverage', img);
    u.debugExpectAll(shaderUniformNames[ShaderId.retouchHistory]!);
    ctx.canvas.drawRect(rect, ui.Paint()..shader = u.shader);
    u.dispose();
  }
}
