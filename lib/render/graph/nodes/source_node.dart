part of '../render_graph.dart';

/// 源图。工作尺寸的缩放由第一个真正的 pass 完成（与旧管线相同）
final class SourceNode extends RenderNode {
  const SourceNode();

  @override
  String get id => 'source';
  @override
  NodeKind get kind => NodeKind.source;

  /// 源图身份和分辨率属于 LOD，不进 fp：同一文档在各用途下清单一致
  @override
  int get fp => 0;
  @override
  Set<ShaderId> get shaders => const {};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) async => input;
}
