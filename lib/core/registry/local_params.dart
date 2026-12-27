import 'package:flutter/foundation.dart';

/// A local parameter, which is also a slider.
///
/// To add one, add an entry to [localParamDefs] and a uniform to `local_apply.frag`. Files hold
/// only values that are not neutral, so the schema version stays. Contrast, highlights, shadows,
/// whites and blacks have no uniform ([uniformName] is null): Dart composes them into one tone
/// curve (`lib/render/tone_curve.dart`), passed as `uTone` / `uToneInfo`.
@immutable
final class LocalParamDef {
  final String key;
  final double min;
  final double max;
  final double neutral;

  /// Translation key (en-US.json / zh-CN.json).
  final String labelKey;

  /// Uniform in `local_apply.frag`, or null for values that go into the tone curve.
  final String? uniformName;

  /// The uniform holds the value divided by this, for example 100 for saturation.
  ///
  /// Divided in Dart (`f32DivByConst` in `lib/render/float32.dart`) because GPU division is not
  /// correctly rounded.
  final double uniformDivisor;

  /// Whether the slider runs opposite to the stored value. A positive stored tint is green, whereas
  /// the slider, like the global one, has magenta on the positive side.
  final bool flipped;

  const LocalParamDef({
    required this.key,
    required this.min,
    required this.max,
    this.neutral = 0,
    required this.labelKey,
    this.uniformName,
    this.uniformDivisor = 1,
    this.flipped = false,
  });

  /// Converts between the stored value and the slider, in both directions.
  double onSlider(double v) => flipped ? 0.0 - v : v;

  double clamp(double v) => v.clamp(min, max).toDouble();
}

/// All local parameters, in encoding and UI order. Keys and ranges are those of the v1
/// `LocalParams`.
const localParamDefs = <LocalParamDef>[
  LocalParamDef(key: 'exposure', min: -3, max: 3, labelKey: 'exposure', uniformName: 'uExposure'),
  LocalParamDef(key: 'contrast', min: -100, max: 100, labelKey: 'contrast'),
  LocalParamDef(key: 'highlights', min: -100, max: 100, labelKey: 'highlight'),
  LocalParamDef(key: 'shadows', min: -100, max: 100, labelKey: 'shadow'),
  LocalParamDef(key: 'whites', min: -100, max: 100, labelKey: 'white'),
  LocalParamDef(key: 'blacks', min: -100, max: 100, labelKey: 'black'),
  LocalParamDef(key: 'temperatureShift', min: -3000, max: 3000, labelKey: 'whiteBalance', uniformName: 'uTemperatureShift'),
  LocalParamDef(key: 'tint', min: -100, max: 100, labelKey: 'tint', uniformName: 'uTint', flipped: true),
  LocalParamDef(
    key: 'saturation',
    min: -100,
    max: 100,
    labelKey: 'saturation',
    uniformName: 'uSaturation',
    uniformDivisor: 100,
  ),
  LocalParamDef(
    key: 'vibrance',
    min: -100,
    max: 100,
    labelKey: 'vibrance',
    uniformName: 'uVibrance',
    uniformDivisor: 100,
  ),
];

final Map<String, LocalParamDef> localParamDefByKey = {
  for (final d in localParamDefs) d.key: d,
};
