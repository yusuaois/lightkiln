import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../../core/models/lens_correction_params.dart';
import '../../dither.dart';
import '../../tiles/tile_id.dart';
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

/// 一个 warp pass 的输入区域的上限（像素数、边长）：算出来的区域超过它时读整层。
/// 强透视下远端的一个输出 tile 对应很大的一块规范空间（整层统一用最细处需要的规范层级，远端过采样）
const kWarpInputMaxPixels = 4096 * 4096;
const kWarpInputMaxEdge = 8192;

/// 解码 [WarpMode.debugX] / [WarpMode.debugY] 的一个像素（R = 高 8 位、G = 低 8 位）；
/// 没有原像时返回 null
double? decodeWarpDebug(int r, int g, int b, int a) {
  if (r == 255 && g == 255 && b == 255 && a == 255) return null;
  return (r * 256 + g) / kWarpDebugScale - kWarpDebugOffset;
}

/// 画输出层（LOD [outputLod]）的像素矩形 [outputRect] 时，geometry_warp 要读输入层 [inputLayer] 的
/// 哪一块（层的像素矩形）。返回 null = 读整层：矩形里有没有原像的像素、算出的区域超过上限，
/// 或者区域就是整层。
///
/// 区域由 [WarpGeometry.sampledTexels] 按 shader 同一套算法求出（超采样的足迹、TCA、钳边、双线性的
/// 一圈、float32 的余量都在内）
TileRect? warpInputRect({
  required GeometryChain chain,
  required int outputLod,
  required TileRect outputRect,
  required RasterFrame inputLayer,
  WarpMode mode = WarpMode.image,
  LensCorrectionParams lensColor = LensCorrectionParams.neutral,
}) {
  final image = mode == WarpMode.image;
  final ca = image && lensColor.isCaActive;
  final src = chain.source;
  final r = chain.warpGeometry(outputLod: outputLod).sampledTexels(
    outputRect.toRect(),
    inputLayer,
    clampTo: image ? ui.Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()) : null,
    caRed: ca ? lensColor.caRed : 1,
    caBlue: ca ? lensColor.caBlue : 1,
  );
  if (r == null) return null;
  final rect = TileRect.enclosing(r);
  if (rect.isEmpty) return null;
  if (rect.area > kWarpInputMaxPixels ||
      rect.width > kWarpInputMaxEdge ||
      rect.height > kWarpInputMaxEdge) {
    return null;
  }
  if (rect == TileRect(0, 0, inputLayer.width, inputLayer.height)) return null;
  return rect;
}

/// 输入层的像素数 ÷ 它在 C 里的边长，每轴一个（`geometry_warp.frag` 的 `uSrcScale`）：shader 用它把 C 坐标换成层的
/// 像素坐标。
///
/// **在这里算，不在 shader 里除**：GPU 上的 `a / b` 不一定是精确舍入的除法（手机的 Adreno、开发机的 Windows GPU 上
/// 都不是，像 a·rcp(b)）。层宽让 b·(1 / b) ≠ 1 时（约 15% 的宽度：6048、4024、7952……）比例差一个 float 的末位
/// （2^-24），取样位置差 x·2^-24 个像素；x 过了 1000 左右，双线性权重混进邻居的量超过量化抖动留的 1/64 级，高反差处
/// 的像素被翻 ±1 级——没编辑过的照片不再逐位等于源图（阶段 6 审查的收尾，第 13 项；`dither_test`「① 补」，在
/// 设备套件里跑）。
///
/// 返回的是「两个数先舍入成 float32、再做精确舍入的除法」的结果（float32 的两个数在双精度里相除，再舍入成 float32，
/// 就是它）：与除法精确的后端（主机测试的软件光栅化）原来在 shader 里算的逐位相同，那里的像素一个都不变。
/// 层是源图金字塔的第 m 层时它正好是 2^-m
(double, double) warpSourceScale(RasterFrame layer) {
  final f = Float32List(5)
    ..[0] = layer.width.toDouble()
    ..[1] = layer.height.toDouble()
    ..[2] = layer.extent.width
    ..[3] = layer.extent.height
    ..[4] = 1e-6;
  // 与 shader 原来的下限相同：尺寸 ≥ 1 个像素，边长 ≥ 1e-6
  final tw = math.max(f[0], 1.0), th = math.max(f[1], 1.0);
  final sw = math.max(f[2], f[4]), sh = math.max(f[3], f[4]);
  f[0] = tw / sw;
  f[1] = th / sh;
  return (f[0], f[1]);
}

/// 一次 geometry_warp（§3.1.3）：把规范空间 C 里的层 [inputLayer] 按 [chain] 采样到输出 LOD
/// [outputLod] 的像素矩形 [outputRect]（null = 整层）。几何 uniform 全部来自
/// [GeometryChainWarp.warpGeometry]，这里只做绑定。
///
/// [input] 是层的整张图，或者层里 [inputRect] 那一块（[warpInputRect] 给出的区域，或任何包住它的
/// 矩形）。同一个像素的结果与 [outputRect]、[inputRect] 无关：shader 用输出层的像素坐标（画布平移到
/// [outputRect] 的左上角，矩形仍画在层的坐标上），按层的像素下标取样（见 shader 的说明）。
///
/// [supersample]：层比 [GeometryChain.canonicalLodFor] 细一层时（几何需要插值的文档，
/// [GeometryChain.warpSourceLodFor]），在每个输出像素的足迹里取 2×2 个点平均（调试模式除外）。
///
/// [debugOutOfBounds]：需要的纹素落在 [inputRect] 之外的像素输出品红 (255, 0, 255, 255)；
/// 平时这种像素钳到 [input] 的边上
Future<ui.Image> runGeometryWarp({
  required ShaderRegistry shaders,
  required GeometryChain chain,
  required int outputLod,
  required ui.Image input,
  required RasterFrame inputLayer,
  TileRect? inputRect,
  TileRect? outputRect,
  WarpMode mode = WarpMode.image,
  LensCorrectionParams lensColor = LensCorrectionParams.neutral,
  bool supersample = false,
  bool debugOutOfBounds = false,
  bool deferred = false,
}) async {
  final g = chain.warpGeometry(outputLod: outputLod);
  final tex = inputRect ?? TileRect(0, 0, inputLayer.width, inputLayer.height);
  assert(
    input.width == tex.width && input.height == tex.height,
    'warp 的输入图 ${input.width}×${input.height} 与它在层里的矩形 $tex 不符',
  );
  final out = outputRect ?? TileRect(0, 0, g.outputSize.width, g.outputSize.height);
  final u = NamedUniforms.of(shaders, ShaderId.geometryWarp);
  final m = g.toLensCorrected;
  u.vec4('uRowX', m[0], m[1], m[2], 0);
  u.vec4('uRowY', m[3], m[4], m[5], 0);
  u.vec4('uRowW', m[6], m[7], m[8], 0);
  u.vec4('uLens', g.lensCenter.x, g.lensCenter.y, g.lensRadius, g.lensIdentity ? 0 : 1);
  u.vec4('uK1234', g.k1, g.k2, g.k3, g.k4);
  u.vec4('uK5', g.k5, g.rMono, g.fAtMono, 0);
  final e = inputLayer.extent;
  u.vec4('uSrcFrame', e.left, e.top, e.width, e.height);
  u.vec4(
    'uTexRect',
    tex.left.toDouble(),
    tex.top.toDouble(),
    tex.width.toDouble(),
    tex.height.toDouble(),
  );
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
  u.vec2('uSrcTexels', inputLayer.width.toDouble(), inputLayer.height.toDouble());
  final scale = warpSourceScale(inputLayer);
  u.vec2('uSrcScale', scale.$1, scale.$2);
  u.vec4('uDebug', kWarpDebugOffset, kWarpDebugScale, debugOutOfBounds ? 1 : 0, 0);
  u.float('uTaps', supersample && (mode == WarpMode.image || mode == WarpMode.coverage) ? 2 : 1);
  // 图像模式量化时的抖动（画布平移到层坐标：原点 0）
  bindDither(u, DitherSalt.warp);
  u.float('uMode', switch (mode) {
    WarpMode.image => 0,
    WarpMode.coverage => 1,
    WarpMode.debugX => 2,
    WarpMode.debugY => 3,
  });
  // 只按纹素中心取样：双线性插值在 shader 里做
  u.sampler('uInput', input);
  u.debugExpectAll(shaderUniformNames[ShaderId.geometryWarp]!);

  final recorder = ui.PictureRecorder();
  // 画布平移到 out 的左上角（整数）；shader 里的坐标仍是输出层的像素
  ui.Canvas(recorder)
    ..translate(-out.left.toDouble(), -out.top.toDouble())
    ..drawRect(out.toRect(), ui.Paint()..shader = u.shader);
  final pic = recorder.endRecording();
  u.dispose();
  try {
    // [deferred]：不等提交（实时会话每帧的 pass，见 `drawToImage`）
    return await rasterizePass(pic, out.width, out.height, deferred: deferred);
  } finally {
    pic.dispose();
  }
}
