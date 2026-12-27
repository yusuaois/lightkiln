import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../../core/models/lens_correction_params.dart';
import '../../dither.dart';
import '../../tiles/tile_id.dart';
import '../shader_registry.dart';
import 'named_uniforms.dart';
import 'passes.dart';

/// Modes of geometry_warp.frag.
enum WarpMode {
  /// Image: lateral chromatic aberration, vignetting, clamped outside the source, opaque.
  image,

  /// Coverage, a single channel read from alpha. Pixels without a preimage are 0.
  coverage,

  /// Debug: outputs the C coordinate x or y as 16-bit fixed point, for contract tests.
  debugX,
  debugY,
}

/// Encoding of the debug output: `v = (coord + offset)·scale` in 16 bits.
const kWarpDebugOffset = 64.0;
const kWarpDebugScale = 128.0;

/// Upper limits for the input region of a warp pass, as pixel count and edge length. Larger regions
/// fall back to the whole layer. With strong perspective, a distant output tile maps to a large
/// part of canonical space.
const kWarpInputMaxPixels = 4096 * 4096;
const kWarpInputMaxEdge = 8192;

/// Decodes a pixel of [WarpMode.debugX] or [WarpMode.debugY], with the high 8 bits in R and the low
/// 8 bits in G. Returns null without a preimage.
double? decodeWarpDebug(int r, int g, int b, int a) {
  if (r == 255 && g == 255 && b == 255 && a == 255) return null;
  return (r * 256 + g) / kWarpDebugScale - kWarpDebugOffset;
}

/// Returns the pixel rectangle of [inputLayer] that geometry_warp reads to draw [outputRect] of the
/// output layer at LOD [outputLod].
///
/// Null means the whole layer: a pixel has no preimage, the region exceeds the limits, or it is the
/// whole layer. [WarpGeometry.sampledTexels] computes the region like the shader, including the
/// supersampling footprint, lateral chromatic aberration, clamping, bilinear neighbors and a
/// float32 margin.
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

/// Returns pixels of the input layer per C pixel on each axis (`uSrcScale` of
/// `geometry_warp.frag`), which converts C coordinates to layer pixels.
///
/// Computed here and **not divided in the shader**, because GPUs need not round a / b correctly. An
/// error in the last bit of the scale shifts sampling positions by x·2^-24 pixels. For x above
/// about 1000 the bilinear weights then mix in more of the neighbor than the 1/64 level margin of
/// the dither, and an unedited photo is no longer bit-identical to its source.
///
/// Rounds both numbers to float32 and divides them with correct rounding. For level m of the source
/// pyramid the result is exactly 2^-m.
(double, double) warpSourceScale(RasterFrame layer) {
  final f = Float32List(5)
    ..[0] = layer.width.toDouble()
    ..[1] = layer.height.toDouble()
    ..[2] = layer.extent.width
    ..[3] = layer.extent.height
    ..[4] = 1e-6;
  // The same lower limits as in the shader: sizes ≥ 1 pixel, edges ≥ 1e-6.
  final tw = math.max(f[0], 1.0), th = math.max(f[1], 1.0);
  final sw = math.max(f[2], f[4]), sh = math.max(f[3], f[4]);
  f[0] = tw / sw;
  f[1] = th / sh;
  return (f[0], f[1]);
}

/// Runs geometry_warp once: samples the layer [inputLayer] of canonical space C through [chain] on
/// the pixel rectangle [outputRect] at LOD [outputLod], or on the whole layer when null. All
/// geometry uniforms come from [GeometryChainWarp.warpGeometry].
///
/// [input] is the whole layer or its part [inputRect], which must contain the region from
/// [warpInputRect]. The result of a pixel depends on neither rectangle: the shader uses output
/// layer coordinates and samples by texel index of the layer.
///
/// With [supersample], averages 2×2 points in the footprint of each output pixel, for documents
/// whose geometry interpolates and whose layer is one level finer than
/// [GeometryChain.canonicalLodFor] ([GeometryChain.warpSourceLodFor]). Debug modes ignore it.
///
/// With [debugOutOfBounds], pixels that need texels outside [inputRect] become magenta (255, 0,
/// 255, 255). Otherwise they clamp to the edge of [input].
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
    (input.width == tex.width || input.width == tex.width * 2) && input.height == tex.height,
    'warp input ${input.width}×${input.height} does not match its layer rectangle $tex',
  );
  final out = outputRect ?? TileRect(0, 0, g.outputSize.width, g.outputSize.height);
  final u = NamedUniforms.of(shaders, ShaderId.geometryWarp, wide: isWide(input, tex.width));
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
  // Dither for image mode. The canvas is translated to layer coordinates, so the origin is 0.
  bindDither(u, DitherSalt.warp);
  u.float('uMode', switch (mode) {
    WarpMode.image => 0,
    WarpMode.coverage => 1,
    WarpMode.debugX => 2,
    WarpMode.debugY => 3,
  });
  // Samples only texel centers; the shader does the bilinear interpolation.
  u.sampler('uInput', input);
  u.debugExpectAll(shaderUniformNames[ShaderId.geometryWarp]!);

  return passToRect(u, out, deferred: deferred);
}
