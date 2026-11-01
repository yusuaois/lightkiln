part of '../render_graph.dart';

/// 方向 / 拉直 / 翻转 / 裁剪框（Canvas 矩阵由 GeometryChain 的 O、K 段生成）
final class CropNode extends RenderNode {
  final CropParams crop;
  const CropNode(this.crop);

  @override
  String get id => 'crop';
  @override
  NodeKind get kind => NodeKind.crop;
  @override
  int get fp => crop.hashCode;
  @override
  Set<ShaderId> get shaders => const {};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) =>
      applyCropTransform(input, crop);
}
