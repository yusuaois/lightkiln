part of '../render_graph.dart';

/// 全局调色（曝光…颗粒、LUT、曲线、HSL）
final class DevelopNode extends RenderNode {
  final AdjustmentParams params;
  const DevelopNode(this.params);

  @override
  String get id => 'develop';
  @override
  NodeKind get kind => NodeKind.develop;

  /// develop pass 用到的全部参数（LUT 和曲线按名字 / 取值，纹理身份在资源键里）
  @override
  int get fp {
    final p = params;
    return Object.hash(
      Object.hash(
        p.exposure,
        p.temperature,
        p.tint,
        p.contrast,
        p.highlights,
        p.shadows,
        p.whites,
        p.blacks,
        p.saturation,
        p.vibrance,
      ),
      p.hsl,
      p.lutNameA,
      p.lutIntensity,
      p.lutNameB,
      p.lutIntensityB,
      p.curves,
      p.grain,
    );
  }

  @override
  Set<ShaderId> get shaders => const {ShaderId.develop};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) {
    Future<ui.Image> compute() {
      final w = ctx.workWidth, h = ctx.workHeight;
      final r = ctx.resources;
      return runSingleShaderPass(
        shader: ctx.shaders.shader(ShaderId.develop),
        outputWidth: w,
        outputHeight: h,
        samplers: [input, r.lutA ?? input, r.lutB ?? input, r.curve ?? input],
        setUniforms: (s) => applyDevelopUniforms(
          shader: s,
          renderSize: ui.Size(w.toDouble(), h.toDouble()),
          params: params,
          image: input,
          lutTexture: r.lutA,
          lutSize: r.lutSizeA,
          lutTextureB: r.lutB,
          lutSizeB: r.lutSizeB,
          curveTexture: r.curve,
        ),
      );
    }

    final caches = ctx.caches;
    if (caches == null || !ctx.cacheDevelop) return compute();
    // 键 = 上游所有节点（含降噪、镜头）+ 本节点参数：上游任何一项变了都不会命中
    return caches.develop.getOrCompute(Object.hash(ctx.chainKey, fp), compute);
  }
}
