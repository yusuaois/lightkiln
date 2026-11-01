part of '../render_graph.dart';

/// 锐化
final class SharpenNode extends RenderNode {
  /// 0..1
  final double amount;
  final double radius;

  /// 0..1
  final double masking;
  const SharpenNode({
    required this.amount,
    required this.radius,
    required this.masking,
  });

  @override
  String get id => 'sharpen';
  @override
  NodeKind get kind => NodeKind.sharpen;
  @override
  int get fp => Object.hash(amount, radius, masking);
  @override
  Set<ShaderId> get shaders => const {ShaderId.sharpen};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) {
    final w = input.width, h = input.height;
    return runSingleShaderPass(
      shader: ctx.shaders.shader(ShaderId.sharpen),
      outputWidth: w,
      outputHeight: h,
      samplers: [input],
      setUniforms: (s) {
        int i = 0;
        s.setFloat(i++, w.toDouble());
        s.setFloat(i++, h.toDouble());
        s.setFloat(i++, amount);
        s.setFloat(i++, radius);
        s.setFloat(i++, masking);
      },
    );
  }
}
