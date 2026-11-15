import 'dart:ui' as ui;

import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../../core/models/lens_correction_params.dart';
import '../intermediate_format.dart';
import '../shader_registry.dart';
import 'named_uniforms.dart';

/// geometry_warp.frag 的模式
enum WarpMode {
  /// 图像：TCA、暗角、源图外钳边，不透明
  image,

  /// 覆盖率（单通道，读 .a）：没有原像的像素为 0
  coverage,

  /// 调试：输出算出的 C 坐标 x / y（16 位定点），契约测试用
  debugX,
  debugY,
}

/// 调试输出的编码：`v = (coord + offset)·scale`，16 位
const kWarpDebugOffset = 64.0;
const kWarpDebugScale = 128.0;

/// 解码 [WarpMode.debugX] / [WarpMode.debugY] 的一个像素（R = 高 8 位、G = 低 8 位）；
/// 没有原像时返回 null
double? decodeWarpDebug(int r, int g, int b, int a) {
  if (r == 255 && g == 255 && b == 255 && a == 255) return null;
  return (r * 256 + g) / kWarpDebugScale - kWarpDebugOffset;
}

/// 一次 geometry_warp（§3.1.3）：把规范空间 C 里的 [input]（覆盖 [inputFrame]）按 [chain]
/// 采样到输出 LOD [outputLod]（整图，单 tile）。几何 uniform 全部来自
/// [GeometryChainWarp.warpGeometry]，这里只做绑定。
///
/// [supersample]：[input] 比 [GeometryChain.canonicalLodFor] 细一层时（几何需要插值的文档，
/// [GeometryChain.warpSourceLodFor]），在每个输出像素的足迹里取 2×2 个点平均（调试模式除外）
Future<ui.Image> runGeometryWarp({
  required ShaderRegistry shaders,
  required GeometryChain chain,
  required int outputLod,
  required ui.Image input,
  required RasterFrame inputFrame,
  WarpMode mode = WarpMode.image,
  LensCorrectionParams lensColor = LensCorrectionParams.neutral,
  bool supersample = false,
}) async {
  final g = chain.warpGeometry(outputLod: outputLod);
  final u = NamedUniforms.of(shaders, ShaderId.geometryWarp);
  final m = g.toLensCorrected;
  u.vec4('uRowX', m[0], m[1], m[2], 0);
  u.vec4('uRowY', m[3], m[4], m[5], 0);
  u.vec4('uRowW', m[6], m[7], m[8], 0);
  u.vec4('uLens', g.lensCenter.x, g.lensCenter.y, g.lensRadius, g.lensIdentity ? 0 : 1);
  u.vec4('uK1234', g.k1, g.k2, g.k3, g.k4);
  u.vec4('uK5', g.k5, g.rMono, g.fAtMono, 0);
  final e = inputFrame.extent;
  u.vec4('uSrcFrame', e.left, e.top, e.width, e.height);
  final src = chain.source;
  u.vec4('uClampRect', 0, 0, src.width.toDouble(), src.height.toDouble());
  final image = mode == WarpMode.image;
  final ca = image && lensColor.isCaActive;
  final vig = image && lensColor.vignettingEnabled;
  u.vec4(
    'uColor',
    ca ? lensColor.caRed : 1,
    ca ? lensColor.caBlue : 1,
    ca ? 1 : 0,
    vig ? 1 : 0,
  );
  u.vec4(
    'uVig',
    vig ? lensColor.vignettingK1 : 0,
    vig ? lensColor.vignettingK2 : 0,
    vig ? lensColor.vignettingK3 : 0,
    0,
  );
  u.vec2('uSrcTexels', input.width.toDouble(), input.height.toDouble());
  u.vec2('uDebug', kWarpDebugOffset, kWarpDebugScale);
  u.float('uTaps', supersample && (mode == WarpMode.image || mode == WarpMode.coverage) ? 2 : 1);
  u.float('uMode', switch (mode) {
    WarpMode.image => 0,
    WarpMode.coverage => 1,
    WarpMode.debugX => 2,
    WarpMode.debugY => 3,
  });
  u.sampler('uInput', input, filterQuality: ui.FilterQuality.low);
  u.debugExpectAll(shaderUniformNames[ShaderId.geometryWarp]!);

  final w = g.outputSize.width, h = g.outputSize.height;
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    ui.Paint()..shader = u.shader,
  );
  final pic = recorder.endRecording();
  u.dispose();
  try {
    return await rasterizePass(pic, w, h);
  } finally {
    pic.dispose();
  }
}
