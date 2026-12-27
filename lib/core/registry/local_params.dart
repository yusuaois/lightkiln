import 'package:flutter/foundation.dart';

/// 扩展点 ①（§3.1.5）：一个局部参数 = 一个局部滑块
///
/// 新增一个局部效果滑块：在 [localParamDefs] 里加一项（键、范围、中性值、翻译键），
/// 再在 `local_apply.frag` 里加同名 uniform（5b 起按名字绑定）。持久化是稀疏的：
/// 只写非中性值，所以加参数不需要升 schema。
///
/// 影调五项（对比度、高光、阴影、白色、黑色）没有自己的 uniform（[uniformName] 为 null）：它们在 Dart 侧
/// 合成一条影调曲线（`lib/render/tone_curve.dart`），作为 `uTone` / `uToneInfo` 传给 shader
@immutable
final class LocalParamDef {
  final String key;
  final double min;
  final double max;
  final double neutral;

  /// 翻译键（en-US.json / zh-CN.json）
  final String labelKey;

  /// `local_apply.frag` 里的 uniform 名；null = 烤进影调曲线（见类说明）
  final String? uniformName;

  /// 写进 uniform 的是「值 ÷ 它」（shader 要的是比例时：饱和度、自然饱和度是滑块 ÷ 100）。商在 Dart 里算
  /// （`f32DivByConst`，`lib/render/float32.dart`），不在 shader 里除：GPU 的除法不是精确舍入的
  final double uniformDivisor;

  /// 滑块的方向和存的值相反。色调存的正值偏绿，界面上和全局的一样，正的偏品红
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

  /// 存的值 ↔ 滑块上的值
  double onSlider(double v) => flipped ? 0.0 - v : v;

  double clamp(double v) => v.clamp(min, max).toDouble();
}

/// 局部参数（顺序 = 编码顺序 = UI 顺序）。键名、范围与 v1 的 `LocalParams` 相同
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
