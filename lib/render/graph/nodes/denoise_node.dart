part of '../render_graph.dart';

/// GPU 降噪（预览和导出共用；导出不再有 CPU 降噪，见 S9）
final class DenoiseNode extends RenderNode {
  /// 0..1
  final double luma;
  final double color;
  const DenoiseNode({required this.luma, required this.color});

  @override
  String get id => 'denoise';
  @override
  NodeKind get kind => NodeKind.denoise;
  @override
  int get fp => Object.hash(luma, color);
  @override
  Set<ShaderId> get shaders => const {ShaderId.denoise};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) {
    final w = ctx.workWidth, h = ctx.workHeight;
    return runSingleShaderPass(
      shader: ctx.shaders.shader(ShaderId.denoise),
      outputWidth: w,
      outputHeight: h,
      samplers: [input],
      setUniforms: (s) {
        int i = 0;
        s.setFloat(i++, w.toDouble());
        s.setFloat(i++, h.toDouble());
        s.setFloat(i++, luma);
        s.setFloat(i++, color);
        // 新管线的 LOD 缩放（旧管线不缩放）
        s.setFloat(i++, 1.0);
      },
    );
  }
}
