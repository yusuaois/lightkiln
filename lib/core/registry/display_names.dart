import 'package:flutter/foundation.dart';

import '../document/local_adjustment.dart';
import '../document/mask_component.dart';
import '../document/retouch.dart';
import 'brush_presets.dart';

/// 界面上显示的名字：用户起的名字原样显示，否则是「翻译键 + 参数」（§3.5.11 决定 3：迁移生成的
/// 局部调整、修饰层名字为空，界面按 `presetId` / 类型显示翻译后的默认名，不把某种语言写进文件）。
///
/// 纯数据，不依赖 easy_localization：调用方用 [resolve] 传入自己的翻译函数
@immutable
final class DisplayName {
  /// 用户起的名字；非 null 时 [key] 为空
  final String? literal;
  final String key;
  final List<String> args;

  const DisplayName.literal(String this.literal) : key = '', args = const [];
  const DisplayName.key(this.key, [this.args = const []]) : literal = null;

  String resolve(String Function(String key, List<String> args) tr) => literal ?? tr(key, args);

  @override
  bool operator ==(Object other) =>
      other is DisplayName && other.literal == literal && other.key == key && listEquals(other.args, args);

  @override
  int get hashCode => Object.hash(literal, key, Object.hashAll(args));

  @override
  String toString() => literal != null ? 'DisplayName("$literal")' : 'DisplayName($key, $args)';
}

/// 修饰层名字为空时的默认名（带序号）
const kRetouchLayerNameKey = 'retouchLayerName';

/// 局部调整名字为空、又没有可识别的预设和组件类型时的默认名（带序号）
const kLocalMaskNameKey = 'localMaskName';

BrushToolPreset? _presetById(String? id) {
  if (id == null) return null;
  for (final p in brushToolPresets) {
    if (p.id == id) return p;
  }
  return null;
}

/// 局部调整的默认名翻译键：预设的 [BrushToolPreset.defaultNameKey]；没有（或读不懂的）预设时按第一个
/// 认识的组件类型（与 v1 新建时的名字相同：线性 / 径向 / 画笔）；都不认识时 [kLocalMaskNameKey]
String localDefaultNameKey(LocalAdjustment l) {
  final preset = _presetById(l.presetId);
  if (preset != null) return preset.defaultNameKey;
  for (final c in l.components) {
    switch (c) {
      case LinearGradientComponent():
        return 'localLinearName';
      case RadialGradientComponent():
        return 'localRadialName';
      case BrushComponent():
        return 'localBrushName';
      case RasterComponent() || LuminanceRangeComponent() || UnknownComponent():
        continue;
    }
  }
  return kLocalMaskNameKey;
}

/// [locals] 里第 [index] 项的显示名。序号 = 1 + 它前面默认名翻译键相同的项数（例如两个减淡、一个画笔
/// 显示为「减淡 1」「画笔 1」「减淡 2」），有名字的项也计数，免得改了别的项的名字序号跟着变
DisplayName localDisplayName(List<LocalAdjustment> locals, int index) {
  final l = locals[index];
  if (l.name.isNotEmpty) return DisplayName.literal(l.name);
  final key = localDefaultNameKey(l);
  var n = 1;
  for (var i = 0; i < index; i++) {
    if (localDefaultNameKey(locals[i]) == key) n++;
  }
  return DisplayName.key(key, ['$n']);
}

/// [layers] 里第 [index] 层的显示名（序号 = index + 1）
DisplayName retouchLayerDisplayName(List<RetouchLayer> layers, int index) {
  final name = layers[index].name;
  return name.isNotEmpty ? DisplayName.literal(name) : DisplayName.key(kRetouchLayerNameKey, ['${index + 1}']);
}
