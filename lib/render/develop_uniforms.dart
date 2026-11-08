import 'dart:ui' as ui;
import 'dart:ui';

import '../core/document/develop_params.dart';
import '../core/models/adjustment_params.dart';
import '../core/models/grain_params.dart';
import '../core/models/hsl_bands.dart';

/// 颗粒噪声场的位置（develop.frag 的 uGrainOrigin / uGrainLodScale / uGrainRefHeight）
///
/// 新管线（阶段 5b）在输出 L0 全局坐标上生成颗粒：[origin] 是这次绘制区域左上角的 L0 位置，
/// [lodScale] = 2^k（1 个渲染像素 = 几个 L0 像素），[refHeight] 是颗粒尺寸的参考高度（L0 像素）。
/// 旧管线用 [GrainPlacement.render]：原点 0、比例 1、参考高度 = 渲染高度，与改动前逐位相同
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

  /// 旧管线：在渲染分辨率上、以渲染高度为参考
  GrainPlacement.render(Size renderSize)
    : originX = 0,
      originY = 0,
      lodScale = 1,
      refHeight = renderSize.height;
}

/// 旧管线（[AdjustmentParams]）的 develop uniform
void applyDevelopUniforms({
  required ui.FragmentShader shader,
  required Size renderSize,
  required AdjustmentParams params,
  required ui.Image image,
  ui.Image? lutTexture,
  int lutSize = 0,
  ui.Image? lutTextureB,
  int lutSizeB = 0,
  ui.Image? curveTexture,
}) {
  final p = params;
  _apply(
    shader: shader,
    renderSize: renderSize,
    tone: [
      p.exposure,
      ((p.temperature - 5500) / 4500).clamp(-1.0, 1.0),
      p.tint / 100.0,
      p.contrast / 100.0,
      p.highlights / 100.0,
      p.shadows / 100.0,
      p.whites / 100.0,
      p.blacks / 100.0,
      p.saturation / 100.0,
      p.vibrance / 100.0,
    ],
    hsl: p.hsl,
    lutIntensityA: p.lutIntensity,
    lutIntensityB: p.lutIntensityB,
    grain: p.grain,
    placement: GrainPlacement.render(renderSize),
    image: image,
    lutTexture: lutTexture,
    lutSize: lutSize,
    lutTextureB: lutTextureB,
    lutSizeB: lutSizeB,
    curveTexture: curveTexture,
  );
}

/// 新管线（[DevelopParams]）的 develop uniform：布局与 [applyDevelopUniforms] 完全相同，
/// 只是颗粒按 [placement] 放在输出 L0 全局坐标上
void applyDocDevelopUniforms({
  required ui.FragmentShader shader,
  required Size renderSize,
  required DevelopParams params,
  required GrainPlacement placement,
  required ui.Image image,
  ui.Image? lutTexture,
  int lutSize = 0,
  ui.Image? lutTextureB,
  int lutSizeB = 0,
  ui.Image? curveTexture,
}) {
  final p = params;
  _apply(
    shader: shader,
    renderSize: renderSize,
    tone: [
      p.exposure,
      ((p.temperature - 5500) / 4500).clamp(-1.0, 1.0),
      p.tint / 100.0,
      p.contrast / 100.0,
      p.highlights / 100.0,
      p.shadows / 100.0,
      p.whites / 100.0,
      p.blacks / 100.0,
      p.saturation / 100.0,
      p.vibrance / 100.0,
    ],
    hsl: p.hsl,
    lutIntensityA: p.lutIntensityA,
    lutIntensityB: p.lutIntensityB,
    grain: p.grain,
    placement: placement,
    image: image,
    lutTexture: lutTexture,
    lutSize: lutSize,
    lutTextureB: lutTextureB,
    lutSizeB: lutSizeB,
    curveTexture: curveTexture,
  );
}

void _apply({
  required ui.FragmentShader shader,
  required Size renderSize,
  required List<double> tone,
  required HslBands hsl,
  required double lutIntensityA,
  required double lutIntensityB,
  required GrainParams grain,
  required GrainPlacement placement,
  required ui.Image image,
  ui.Image? lutTexture,
  int lutSize = 0,
  ui.Image? lutTextureB,
  int lutSizeB = 0,
  ui.Image? curveTexture,
}) {
  final h = hsl;
  final g = grain;
  int i = 0;

  // 索引 0-1: 分辨率
  shader.setFloat(i++, renderSize.width);
  shader.setFloat(i++, renderSize.height);

  // 索引 2-11: 基础调光调色
  assert(tone.length == 10);
  for (final v in tone) {
    shader.setFloat(i++, v);
  }

  // 索引 12-35: HSL 8 波段 × 3 通道
  for (int k = 0; k < 4; k++) {
    shader.setFloat(i++, h.hues[k] / 100.0);
  }
  for (int k = 4; k < 8; k++) {
    shader.setFloat(i++, h.hues[k] / 100.0);
  }
  for (int k = 0; k < 4; k++) {
    shader.setFloat(i++, h.sats[k] / 100.0);
  }
  for (int k = 4; k < 8; k++) {
    shader.setFloat(i++, h.sats[k] / 100.0);
  }
  for (int k = 0; k < 4; k++) {
    shader.setFloat(i++, h.lums[k] / 100.0);
  }
  for (int k = 4; k < 8; k++) {
    shader.setFloat(i++, h.lums[k] / 100.0);
  }

  // 索引 36-38: LUT A
  final hasLut = lutTexture != null && lutSize > 0;
  shader.setFloat(i++, hasLut ? lutIntensityA : 0.0);
  shader.setFloat(i++, lutSize.toDouble());
  shader.setFloat(i++, hasLut ? 1.0 : 0.0);

  // 索引 39-41: LUT B
  final hasLutB = lutTextureB != null && lutSizeB > 0;
  shader.setFloat(i++, hasLutB ? lutIntensityB : 0.0);
  shader.setFloat(i++, lutSizeB.toDouble());
  shader.setFloat(i++, hasLutB ? 1.0 : 0.0);

  // 索引 42: 曲线标记
  final hasCurve = curveTexture != null;
  shader.setFloat(i++, hasCurve ? 1.0 : 0.0);

  // 索引 43-54: 颗粒
  shader.setFloat(i++, g.amount / 100.0);
  shader.setFloat(i++, g.size);
  shader.setFloat(i++, g.shadowThreshold / 255.0);
  shader.setFloat(i++, g.highlightThreshold / 255.0);
  shader.setFloat(i++, g.shadowStrength);
  shader.setFloat(i++, g.highlightStrength);
  shader.setFloat(i++, g.shadowSize);
  shader.setFloat(i++, g.highlightSize);
  shader.setFloat(i++, g.redRatio);
  shader.setFloat(i++, g.blueRatio);
  shader.setFloat(i++, g.correlation);
  shader.setFloat(i++, g.colorPreservation);

  // 索引 55-58: 颗粒的全局坐标
  shader.setFloat(i++, placement.originX);
  shader.setFloat(i++, placement.originY);
  shader.setFloat(i++, placement.lodScale);
  shader.setFloat(i++, placement.refHeight);

  assert(i == 59, 'Uniform count mismatch: expected 59, got $i');

  shader.setImageSampler(0, image);
  shader.setImageSampler(1, lutTexture ?? image);
  shader.setImageSampler(2, lutTextureB ?? image);
  shader.setImageSampler(3, curveTexture ?? image);
}
