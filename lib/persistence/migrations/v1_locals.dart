import '../../core/document/document.dart';
import '../../core/models/local_adjustment.dart' as v1;
import '../../core/models/v1_document_interop.dart';
import 'v1_to_v2.dart';

/// 还在产出 v1 局部调整的地方（AI 调色建议生成的渐变）用它把新加的 v1 局部调整换到 C：
/// 与读 v1 sidecar 时同一套迁移规则（按 [doc] 当前的几何，保留 v1 管线渲染出的位置）。
/// 结果的 id 重新生成，不会与文档里已有的对象冲突
List<LocalAdjustment> convertV1Locals(
  EditDocument doc,
  List<v1.LocalAdjustment> locals,
) {
  if (locals.isEmpty) return const [];
  final params = doc.v1Global.toJson()
    ..['locals'] = [for (final l in locals) l.toJsonValue()];
  final model = V1ToV2.toModel(
    {'version': 1, 'params': params},
    doc.source,
    const {},
  );
  return [
    for (final l in model.document.locals)
      if (l.isPlaceholder)
        l
      else
        LocalAdjustment(
          id: NodeId.generate(NodeId.local),
          name: l.name,
          enabled: l.enabled,
          amount: l.amount,
          invert: l.invert,
          components: [for (final c in l.components) _rekey(c)],
          effect: l.effect,
          presetId: l.presetId,
          extras: l.extras,
        ),
  ];
}

/// 迁移的 id 由输入内容派生：同一份建议应用两次会得到同样的组件 id，这里重新生成
/// （AI 建议只生成渐变；其余类型原样返回）
MaskComponent _rekey(MaskComponent c) {
  final id = NodeId.generate(NodeId.component);
  return switch (c) {
    final LinearGradientComponent g => LinearGradientComponent(
      id: id,
      op: g.op,
      enabled: g.enabled,
      opacity: g.opacity,
      start: g.start,
      end: g.end,
      extras: g.extras,
    ),
    final RadialGradientComponent g => RadialGradientComponent(
      id: id,
      op: g.op,
      enabled: g.enabled,
      opacity: g.opacity,
      center: g.center,
      rx: g.rx,
      ry: g.ry,
      rotation: g.rotation,
      feather: g.feather,
      inverted: g.inverted,
      extras: g.extras,
    ),
    _ => c,
  };
}
