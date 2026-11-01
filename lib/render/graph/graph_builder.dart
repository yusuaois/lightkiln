import '../../brushes/brush_manifest.dart';
import '../../core/models/adjustment_params.dart';
import '../pass_config.dart';
import 'render_graph.dart';

/// 构造渲染图的唯一入口：只看文档
///
/// 阶段 4 的输入还是 [AdjustmentParams]（阶段 5 换成 EditDocument），节点内部包装现有的 pass，
/// 顺序与旧管线相同。调用方不传 program，也不传「要不要某个 pass」的开关
abstract final class GraphBuilder {
  static RenderGraph build(AdjustmentParams doc) {
    final nodes = <RenderNode>[const SourceNode()];
    if (needsDenoisePass(doc)) {
      nodes.add(
        DenoiseNode(luma: doc.denoiseLuma / 100.0, color: doc.denoiseColor / 100.0),
      );
    }
    if (needsLensCorrectionPass(doc)) {
      nodes.add(LensCorrectNode(doc.lensCorrection));
    }
    nodes.add(DevelopNode(doc));
    final brushIds = [
      for (final m in brushManifests)
        if (m.hasMarks(doc)) m.id,
    ];
    if (brushIds.isNotEmpty) nodes.add(PixelBrushNode(doc, brushIds));
    final composedEnd = nodes.length;
    if (needsPerspectivePass(doc)) nodes.add(PerspectiveNode(doc.perspective));
    if (!doc.crop.isIdentity) nodes.add(CropNode(doc.crop));
    _placeLocals(doc, nodes);
    if (needsSharpenPass(doc)) {
      nodes.add(
        SharpenNode(
          amount: doc.sharpenAmount / 100.0,
          radius: doc.sharpenRadius,
          masking: doc.sharpenMasking / 100.0,
        ),
      );
    }
    return RenderGraph(doc, List.unmodifiable(nodes), composedEnd);
  }

  /// 局部调整的生效位置只在这里决定（现在：裁剪之后、锐化之前）
  static void _placeLocals(AdjustmentParams doc, List<RenderNode> nodes) {
    for (final local in activeLocals(doc)) {
      nodes.add(LocalMaskNode(local));
    }
  }
}
