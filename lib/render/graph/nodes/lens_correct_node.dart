part of '../render_graph.dart';

/// 镜头校正（畸变 + 色差 + 暗角）
final class LensCorrectNode extends RenderNode {
  final LensCorrectionParams lens;
  const LensCorrectNode(this.lens);

  @override
  String get id => 'lensCorrect';
  @override
  NodeKind get kind => NodeKind.lensCorrect;
  @override
  int get fp => lens.hashCode;
  @override
  Set<ShaderId> get shaders => const {ShaderId.lensCorrect};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) {
    final w = ctx.workWidth, h = ctx.workHeight;
    return runSingleShaderPass(
      shader: ctx.shaders.shader(ShaderId.lensCorrect),
      outputWidth: w,
      outputHeight: h,
      samplers: [input],
      setUniforms: (s) {
        int i = 0;
        // 畸变系数
        s.setFloat(i++, lens.distortionEnabled ? lens.distortionK1 : 0.0);
        s.setFloat(i++, lens.distortionEnabled ? lens.distortionK2 : 0.0);
        s.setFloat(i++, lens.distortionEnabled ? lens.distortionK3 : 0.0);
        s.setFloat(i++, lens.distortionEnabled ? lens.distortionK4 : 0.0);
        s.setFloat(i++, lens.distortionEnabled ? lens.distortionK5 : 0.0);
        // 光心
        s.setFloat(i++, lens.opticalCenterX);
        s.setFloat(i++, lens.opticalCenterY);
        // 畸变开关
        s.setFloat(i++, lens.distortionEnabled ? 1.0 : 0.0);
        // 色差校正
        s.setFloat(i++, lens.enabled ? lens.caRed : 1.0);
        s.setFloat(i++, lens.enabled ? lens.caBlue : 1.0);
        // 色差开关
        s.setFloat(i++, lens.isCaActive ? 1.0 : 0.0);
        // 暗角系数
        s.setFloat(i++, lens.vignettingEnabled ? lens.vignettingK1 : 0.0);
        s.setFloat(i++, lens.vignettingEnabled ? lens.vignettingK2 : 0.0);
        s.setFloat(i++, lens.vignettingEnabled ? lens.vignettingK3 : 0.0);
        // 暗角开关
        s.setFloat(i++, lens.vignettingEnabled ? 1.0 : 0.0);
        // 输出尺寸
        s.setFloat(i++, w.toDouble());
        s.setFloat(i++, h.toDouble());
        assert(i == 17, 'Lens uniform count mismatch: expected 17, got $i');
      },
    );
  }
}
