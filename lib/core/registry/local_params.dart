import 'package:flutter/foundation.dart';

/// 扩展点 ①（§3.1.5）：一个局部参数 = 一个局部滑块
///
/// 新增一个局部效果滑块：在 [localParamDefs] 里加一项（键、范围、中性值、翻译键），
/// 再在 `local_apply.frag` 里加同名 uniform（5b 起按名字绑定）。持久化是稀疏的：
/// 只写非中性值，所以加参数不需要升 schema
@immutable
final class LocalParamDef {
  final String key;
  final double min;
  final double max;
  final double neutral;

  /// 翻译键（en-US.json / zh-CN.json）
  final String labelKey;

  /// `local_apply.frag` 里的 uniform 名
  final String uniformName;

  const LocalParamDef({
    required this.key,
    required this.min,
    required this.max,
    this.neutral = 0,
    required this.labelKey,
    required this.uniformName,
  });

  double clamp(double v) => v.clamp(min, max).toDouble();
}

/// 局部参数（顺序 = 编码顺序 = UI 顺序）。键名、范围与 v1 的 `LocalParams` 相同
const localParamDefs = <LocalParamDef>[
  LocalParamDef(key: 'exposure', min: -3, max: 3, labelKey: 'exposure', uniformName: 'uExposure'),
  LocalParamDef(key: 'contrast', min: -100, max: 100, labelKey: 'contrast', uniformName: 'uContrast'),
  LocalParamDef(key: 'highlights', min: -100, max: 100, labelKey: 'highlight', uniformName: 'uHighlights'),
  LocalParamDef(key: 'shadows', min: -100, max: 100, labelKey: 'shadow', uniformName: 'uShadows'),
  LocalParamDef(key: 'whites', min: -100, max: 100, labelKey: 'white', uniformName: 'uWhites'),
  LocalParamDef(key: 'blacks', min: -100, max: 100, labelKey: 'black', uniformName: 'uBlacks'),
  LocalParamDef(key: 'temperatureShift', min: -3000, max: 3000, labelKey: 'whiteBalance', uniformName: 'uTemperatureShift'),
  LocalParamDef(key: 'tint', min: -100, max: 100, labelKey: 'tint', uniformName: 'uTint'),
  LocalParamDef(key: 'saturation', min: -100, max: 100, labelKey: 'saturation', uniformName: 'uSaturation'),
  LocalParamDef(key: 'vibrance', min: -100, max: 100, labelKey: 'vibrance', uniformName: 'uVibrance'),
];

final Map<String, LocalParamDef> localParamDefByKey = {
  for (final d in localParamDefs) d.key: d,
};
