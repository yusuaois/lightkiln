import 'package:flutter/foundation.dart';

import '../models/grain_params.dart';
import '../models/hsl_bands.dart';
import '../models/rgb_curves.dart';
import 'raw_json.dart';

/// 全局调色（§3.1.4）：曝光…颗粒、LUT、曲线、HSL、降噪、锐化。不含几何
///
/// 字段语义与 v1 的 `AdjustmentParams` 相同（迁移原样复制）。曲线、HSL、颗粒沿用 v1 的值类型，
/// 编码由 `lib/persistence/codec_v2/` 负责（不用它们的 toJson）
@immutable
final class DevelopParams {
  final double exposure; // EV [-5, +5]
  final int temperature; // K [2000, 12000]
  final double tint;
  final double contrast;
  final double highlights;
  final double shadows;
  final double whites;
  final double blacks;
  final double saturation;
  final double vibrance;
  final double sharpenAmount;
  final double sharpenRadius;
  final double sharpenMasking;
  final double denoiseLuma;
  final double denoiseColor;
  final String lutNameA;
  final double lutIntensityA;
  final String lutNameB;
  final double lutIntensityB;
  final RgbCurves curves;
  final HslBands hsl;
  final GrainParams grain;

  /// 读不懂的键（含 curves / hsl / grain 子对象里的，见 [JsonExtras.nested]）
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const DevelopParams({
    this.exposure = 0.0,
    this.temperature = 5500,
    this.tint = 0.0,
    this.contrast = 0.0,
    this.highlights = 0.0,
    this.shadows = 0.0,
    this.whites = 0.0,
    this.blacks = 0.0,
    this.saturation = 0.0,
    this.vibrance = 0.0,
    this.sharpenAmount = 0.0,
    this.sharpenRadius = 1.0,
    this.sharpenMasking = 0.0,
    this.denoiseLuma = 0.0,
    this.denoiseColor = 0.0,
    this.lutNameA = '',
    this.lutIntensityA = 1.0,
    this.lutNameB = '',
    this.lutIntensityB = 1.0,
    this.curves = RgbCurves.identity,
    this.hsl = HslBands.neutral,
    this.grain = GrainParams.neutral,
    JsonExtras? extras,
  }) : _extras = extras;

  static const neutral = DevelopParams();

  /// 降噪参数（H1 快照只用这部分和修饰层）
  bool get hasDenoise => denoiseLuma > 0 || denoiseColor > 0;

  /// 读不懂的键原样带着
  DevelopParams copyWith({
    double? exposure,
    int? temperature,
    double? tint,
    double? contrast,
    double? highlights,
    double? shadows,
    double? whites,
    double? blacks,
    double? saturation,
    double? vibrance,
    double? sharpenAmount,
    double? sharpenRadius,
    double? sharpenMasking,
    double? denoiseLuma,
    double? denoiseColor,
    String? lutNameA,
    double? lutIntensityA,
    String? lutNameB,
    double? lutIntensityB,
    RgbCurves? curves,
    HslBands? hsl,
    GrainParams? grain,
  }) => DevelopParams(
    exposure: exposure ?? this.exposure,
    temperature: temperature ?? this.temperature,
    tint: tint ?? this.tint,
    contrast: contrast ?? this.contrast,
    highlights: highlights ?? this.highlights,
    shadows: shadows ?? this.shadows,
    whites: whites ?? this.whites,
    blacks: blacks ?? this.blacks,
    saturation: saturation ?? this.saturation,
    vibrance: vibrance ?? this.vibrance,
    sharpenAmount: sharpenAmount ?? this.sharpenAmount,
    sharpenRadius: sharpenRadius ?? this.sharpenRadius,
    sharpenMasking: sharpenMasking ?? this.sharpenMasking,
    denoiseLuma: denoiseLuma ?? this.denoiseLuma,
    denoiseColor: denoiseColor ?? this.denoiseColor,
    lutNameA: lutNameA ?? this.lutNameA,
    lutIntensityA: lutIntensityA ?? this.lutIntensityA,
    lutNameB: lutNameB ?? this.lutNameB,
    lutIntensityB: lutIntensityB ?? this.lutIntensityB,
    curves: curves ?? this.curves,
    hsl: hsl ?? this.hsl,
    grain: grain ?? this.grain,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is DevelopParams &&
          exposure == other.exposure &&
          temperature == other.temperature &&
          tint == other.tint &&
          contrast == other.contrast &&
          highlights == other.highlights &&
          shadows == other.shadows &&
          whites == other.whites &&
          blacks == other.blacks &&
          saturation == other.saturation &&
          vibrance == other.vibrance &&
          sharpenAmount == other.sharpenAmount &&
          sharpenRadius == other.sharpenRadius &&
          sharpenMasking == other.sharpenMasking &&
          denoiseLuma == other.denoiseLuma &&
          denoiseColor == other.denoiseColor &&
          lutNameA == other.lutNameA &&
          lutIntensityA == other.lutIntensityA &&
          lutNameB == other.lutNameB &&
          lutIntensityB == other.lutIntensityB &&
          curves == other.curves &&
          hsl == other.hsl &&
          grain == other.grain &&
          extras == other.extras);

  @override
  int get hashCode => Object.hashAll([
    exposure,
    temperature,
    tint,
    contrast,
    highlights,
    shadows,
    whites,
    blacks,
    saturation,
    vibrance,
    sharpenAmount,
    sharpenRadius,
    sharpenMasking,
    denoiseLuma,
    denoiseColor,
    lutNameA,
    lutIntensityA,
    lutNameB,
    lutIntensityB,
    curves,
    hsl,
    grain,
    extras,
  ]);
}
