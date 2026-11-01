part of '../render_graph.dart';

/// 透视（梯形）校正
final class PerspectiveNode extends RenderNode {
  final PerspectiveParams perspective;
  const PerspectiveNode(this.perspective);

  @override
  String get id => 'perspective';
  @override
  NodeKind get kind => NodeKind.perspective;
  @override
  int get fp => perspective.hashCode;
  @override
  Set<ShaderId> get shaders => const {ShaderId.perspective};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) {
    final w = input.width;
    final h = input.height;
    final matrixCache = ctx.caches?.perspective ?? PerspectiveMatrixCache();
    final invH = matrixCache.get(perspective, w, h);

    return runSingleShaderPass(
      shader: ctx.shaders.shader(ShaderId.perspective),
      outputWidth: w,
      outputHeight: h,
      samplers: [input],
      setUniforms: (s) {
        int i = 0;
        s.setFloat(i++, w.toDouble());
        s.setFloat(i++, h.toDouble());
        for (int j = 0; j < 9; j++) {
          s.setFloat(i++, invH[j]);
        }
      },
    );
  }
}
