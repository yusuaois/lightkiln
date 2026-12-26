import 'package:flutter/foundation.dart';

import '../document/local_adjustment.dart';
import '../document/mask_component.dart';
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../document/snapshot.dart';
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

/// 一个历史时刻显示的名字：标签（翻译键）逐个翻译；没有标签的是打开时的版本。[tr] 是调用方的翻译函数
String historyStateName(Iterable<String> labelKeys, String Function(String key) tr) {
  final keys = labelKeys.where((k) => k.isNotEmpty);
  return keys.isEmpty ? tr('historyInitial') : keys.map((k) => tr(k)).join(', ');
}

/// 快照显示的名字：它是从哪条历史来的（[HistorySnapshot.label] 是那一条的标签，用逗号连着）
String snapshotName(HistorySnapshot s, String Function(String key) tr) => historyStateName(s.label.split(','), tr);

BrushToolPreset? _presetById(String? id) {
  if (id == null) return null;
  for (final p in brushToolPresets) {
    if (p.id == id) return p;
  }
  return null;
}

/// 局部调整的默认名翻译键：恢复历史画面按效果类型认；预设的 [BrushToolPreset.defaultNameKey]；没有（或读不懂的）预设时按第一个
/// 认识的组件类型（与 v1 新建时的名字相同：线性 / 径向 / 画笔）；都不认识时 [kLocalMaskNameKey]
String localDefaultNameKey(LocalAdjustment l) {
  final preset = _presetById(l.effect is HistoryRestoreEffect ? BrushToolPreset.historyRestoreId : l.presetId);
  if (preset != null) return preset.defaultNameKey;
  for (final c in l.components) {
    switch (c) {
      case LinearGradientComponent():
        return 'localLinearName';
      case RadialGradientComponent():
        return 'localRadialName';
      case BrushComponent():
        return 'localBrushName';
      case ColorRangeComponent():
        return 'localColorRangeName';
      case RasterComponent() || LuminanceRangeComponent() || UnknownComponent():
        continue;
    }
  }
  return kLocalMaskNameKey;
}

/// [locals] 里第 [index] 项的显示名。序号 = 1 + 它前面默认名翻译键相同的项数（例如两个减淡、一个画笔
/// 显示为「减淡 1」「画笔 1」「减淡 2」），有名字的项也计数，免得改了别的项的名字序号跟着变。
///
/// 恢复历史画面不带序号，用快照的名字：[historyName] 给出（见 [snapshotName]）；快照缺失、读不懂时它给 null，显示
/// 工具的名字
DisplayName localDisplayName(
  List<LocalAdjustment> locals,
  int index, {
  String? Function(NodeId snapshotId)? historyName,
}) {
  final l = locals[index];
  if (l.name.isNotEmpty) return DisplayName.literal(l.name);
  final key = localDefaultNameKey(l);
  if (l.effect case HistoryRestoreEffect(:final snapshotId)) {
    final name = historyName?.call(snapshotId);
    return name == null
        ? DisplayName.key(_presetById(BrushToolPreset.historyRestoreId)!.titleKey)
        : DisplayName.key(key, [name]);
  }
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
