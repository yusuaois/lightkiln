import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/document/develop_params.dart';
import 'dither.dart';
import 'float32.dart';
import 'graph/shader_registry.dart';
import 'graph/v2/named_uniforms.dart';
import 'tone_curve.dart';

/// develop.frag / local_apply.frag 的 `uTone[32]`、`uToneInfo`（格式见 shader 里的 applyTone）
void bindToneCurve(NamedUniforms u, ToneCurve curve) {
  u.vec4Array('uTone', curve.table);
  u.vec2('uToneInfo', curve.isIdentity ? 0 : 1, curve.tailSlope);
}

/// 颗粒尺寸的参考高度：`grain.size` = 1 的格子是输出高度 1000 像素时的 1.6 个像素（develop.frag 的 CELL）
const double kGrainRefHeight = 1000;

/// 颗粒噪声场的位置（develop.frag 的 uGrainOrigin / uGrainLodScale / uGrainRefScale）
///
/// 新管线（阶段 5b）在输出 L0 全局坐标上生成颗粒：[origin] 是这次绘制区域左上角的 L0 位置，
/// [lodScale] = 2^k（1 个渲染像素 = 几个 L0 像素），[refHeight] 是颗粒尺寸的参考高度（L0 像素）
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

  /// `uGrainRefScale`：参考高度（下限 1）÷ [kGrainRefHeight]。shader 原来自己除（`… / 1000.0`）；只依赖 uniform 的
  /// 商在这里算（[f32DivByConst]：除数原来是字面常量，按「乘以倒数」算，与主机原来的结果逐位相同）
  double get refScale => f32DivByConst(math.max(f32(refHeight), 1.0), kGrainRefHeight);
}

/// develop.frag 的 uniform（[DevelopParams]）：按名字绑定（[NamedUniforms]），颗粒按 [placement]
/// 放在输出 L0 全局坐标上。sampler 按声明顺序（uImage、uLut、uLutB、uCurve）；没有 LUT / 曲线时
/// 绑 [image] 占位（shader 里由 uHasLut / uHasCurve 跳过，不会读）。
/// [layerLeft] / [layerTop]：画的这个矩形的左上角在输出层（这一 LOD）里的像素下标（量化的抖动按层的像素下标取）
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

  // 基础调光调色
  u.float('uExposure', p.exposure);
  u.float('uTempScale', ((p.temperature - 5500) / 4500).clamp(-1.0, 1.0));
  u.float('uTint', p.tint / 100.0);
  u.float('uSaturation', p.saturation / 100.0);
  u.float('uVibrance', p.vibrance / 100.0);

  // 影调五项合成一条单调曲线（黑色：正 = 提亮，Lightroom 方向）
  bindToneCurve(
    u,
    ToneCurve.of(
      contrast: p.contrast,
      highlights: p.highlights,
      shadows: p.shadows,
      whites: p.whites,
      blacks: p.blacks,
    ),
  );

  // HSL 8 段 × 3：红 橙 黄 绿 | 青 蓝 紫 品红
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

  // 曲线
  u.float('uHasCurve', curveTexture != null ? 1.0 : 0.0);

  // 颗粒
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
  u.float('uGrainRefScale', placement.refScale);

  bindDither(u, DitherSalt.develop, originX: layerLeft, originY: layerTop, enabled: dither);

  u.sampler('uImage', image);
  u.sampler('uLut', lutTexture ?? image);
  u.sampler('uLutB', lutTextureB ?? image);
  u.sampler('uCurve', curveTexture ?? image);
  u.debugExpectAll(shaderUniformNames[ShaderId.develop]!);
}
