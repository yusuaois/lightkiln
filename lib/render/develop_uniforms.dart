import 'dart:ui' as ui;

import '../core/document/develop_params.dart';
import 'dither.dart';
import 'graph/shader_registry.dart';
import 'graph/v2/named_uniforms.dart';
import 'tone_curve.dart';

/// Binds `uTone[32]` and `uToneInfo` of develop.frag and local_apply.frag. See `applyTone` in the
/// shaders for the format.
void bindToneCurve(NamedUniforms u, ToneCurve curve) {
  u.vec4Array('uTone', curve.table);
  u.vec2('uToneInfo', curve.isIdentity ? 0 : 1, curve.tailSlope);
}

/// Placement of the grain noise, which is generated in output L0 coordinates.
///
/// The origin is the L0 position of the drawn rectangle's top-left corner, [lodScale] = 2^k is the
/// number of L0 pixels per rendered pixel, and [refHeight] is the reference height for the grain
/// size in L0 pixels.
class GrainPlacement {
  final double originX;
  final double originY;
  final double lodScale;
  final double refHeight;

  const GrainPlacement({
    required this.originX,
    required this.originY,
    required this.lodScale,
    required this.refHeight,
  });
}

/// Binds the uniforms and samplers of develop.frag.
///
/// [image] serves as a placeholder for missing LUTs and curves, which the shader does not read
/// then. [layerLeft] and [layerTop] are the pixel index of the drawn rectangle's top-left corner in
/// the output layer at this LOD, used by the dither.
void applyDocDevelopUniforms({
  required NamedUniforms u,
  required ui.Size renderSize,
  required DevelopParams params,
  required GrainPlacement placement,
  required int layerLeft,
  required int layerTop,
  bool dither = true,
  required ui.Image image,
  ui.Image? lutTexture,
  int lutSize = 0,
  ui.Image? lutTextureB,
  int lutSizeB = 0,
  ui.Image? curveTexture,
}) {
  assert(u.id == ShaderId.develop);
  final p = params;
  final h = p.hsl;
  final g = p.grain;

  u.vec2('uSize', renderSize.width, renderSize.height);

  // Light and color
  u.float('uExposure', p.exposure);
  u.float('uTempScale', ((p.temperature - 5500) / 4500).clamp(-1.0, 1.0));
  u.float('uTint', p.tint / 100.0);
  u.float('uSaturation', p.saturation / 100.0);
  u.float('uVibrance', p.vibrance / 100.0);

  // Positive blacks brighten, as in Lightroom.
  bindToneCurve(
    u,
    ToneCurve.of(
      contrast: p.contrast,
      highlights: p.highlights,
      shadows: p.shadows,
      whites: p.whites,
      blacks: p.blacks,
      wide: u.wide,
    ),
  );

  // HSL, 3 × 8 bands: red, orange, yellow, green | cyan, blue, purple, magenta.
  void bands(String roygName, String cbpmName, List<double> v) {
    u.vec4(roygName, v[0] / 100.0, v[1] / 100.0, v[2] / 100.0, v[3] / 100.0);
    u.vec4(cbpmName, v[4] / 100.0, v[5] / 100.0, v[6] / 100.0, v[7] / 100.0);
  }

  bands('uHueROYG', 'uHueCBPM', h.hues);
  bands('uSatROYG', 'uSatCBPM', h.sats);
  bands('uLumROYG', 'uLumCBPM', h.lums);

  // LUT A / B
  final hasLut = lutTexture != null && lutSize > 0;
  u.float('uLutIntensity', hasLut ? p.lutIntensityA : 0.0);
  u.float('uLutSize', lutSize.toDouble());
  u.float('uHasLut', hasLut ? 1.0 : 0.0);
  final hasLutB = lutTextureB != null && lutSizeB > 0;
  u.float('uLutIntensityB', hasLutB ? p.lutIntensityB : 0.0);
  u.float('uLutSizeB', lutSizeB.toDouble());
  u.float('uHasLutB', hasLutB ? 1.0 : 0.0);

  // Curves
  u.float('uHasCurve', curveTexture != null ? 1.0 : 0.0);

  u.float('uGrainAmount', g.amount / 100.0);
  u.float('uGrainSize', g.size);
  u.float('uGrainShadowThr', g.shadowThreshold / 255.0);
  u.float('uGrainHighlightThr', g.highlightThreshold / 255.0);
  u.float('uGrainShadowStr', g.shadowStrength);
  u.float('uGrainHighlightStr', g.highlightStrength);
  u.float('uGrainShadowSize', g.shadowSize);
  u.float('uGrainHighlightSize', g.highlightSize);
  u.float('uGrainRedRatio', g.redRatio);
  u.float('uGrainBlueRatio', g.blueRatio);
  u.float('uGrainCorrelation', g.correlation);
  u.float('uGrainColorPreserve', g.colorPreservation);
  u.float('uGrainOriginX', placement.originX);
  u.float('uGrainOriginY', placement.originY);
  u.float('uGrainLodScale', placement.lodScale);
  u.float('uGrainRefHeight', placement.refHeight);

  bindDither(u, DitherSalt.develop, originX: layerLeft, originY: layerTop, enabled: dither);

  u.sampler('uImage', image);
  u.sampler('uLut', lutTexture ?? image);
  u.sampler('uLutB', lutTextureB ?? image);
  u.sampler('uCurve', curveTexture ?? image);
  u.debugExpectAll(shaderUniformNames[ShaderId.develop]!);
}
