import 'package:flutter/foundation.dart';

import '../document/mask_component.dart';

/// 预设里的一个组件：类型 + 组合方式（范围组件带预设曲线）
@immutable
final class ComponentRecipe {
  final String typeId;
  final MaskOp op;
  final LumPreset? lumPreset;
  const ComponentRecipe(this.typeId, this.op, {this.lumPreset});
}

/// 新建笔画时的默认值（半径是屏幕上的初始大小，5b 换算到 C）
@immutable
final class StrokeDefaults {
  final double hardness;
  final double flow;
  final double opacity;
  const StrokeDefaults({this.hardness = 0.8, this.flow = 1.0, this.opacity = 1.0});
}

/// 扩展点 ③（§3.1.5）：UI 上的一支「画笔」= 组件配方 + 效果 + 笔刷默认值。
/// 减淡 / 加深 / 海绵不再是独立的画笔系统，而是局部调整的预设（D4）。
///
/// 阶段 5a 只登记数据（迁移要用 [id] 写 `LocalAdjustment.presetId`）；5b 加默认名，图标、工具栏入口在 5c
@immutable
final class BrushToolPreset {
  final String id;

  /// 翻译键（工具栏上的名字）
  final String titleKey;

  /// 用这支画笔建的局部调整名字为空时，界面显示的默认名的翻译键（带一个参数 `{}`：序号，恢复历史画面是快照的名字），
  /// 见 `display_names.dart`（§3.5.11 决定 3）
  final String defaultNameKey;
  final List<ComponentRecipe> recipe;

  /// 效果类型（`params` / `historyRestore`）
  final String effectTypeId;

  /// 参数效果里这支画笔调的局部参数键（减淡 / 加深：exposure；海绵：saturation）
  final String? paramKey;
  final StrokeDefaults strokeDefaults;

  const BrushToolPreset({
    required this.id,
    required this.titleKey,
    required this.defaultNameKey,
    required this.recipe,
    this.effectTypeId = 'params',
    this.paramKey,
    this.strokeDefaults = const StrokeDefaults(),
  });

  static const dodgeId = 'dodge';
  static const burnId = 'burn';
  static const spongeId = 'sponge';
  static const historyRestoreId = 'historyRestore';
}

/// 内置预设。减淡 / 加深：`[Brush(add), LuminanceRange(intersect, 范围)] + exposure ±EV`；
/// 海绵：`[Brush(add)] + saturation ±`；恢复历史画面：`[Brush(add)] + historyRestore`
const brushToolPresets = <BrushToolPreset>[
  BrushToolPreset(
    id: BrushToolPreset.dodgeId,
    titleKey: 'dodgeBurnDodge',
    defaultNameKey: 'localPresetDodgeName',
    recipe: [
      ComponentRecipe('brush', MaskOp.add),
      ComponentRecipe('lumRange', MaskOp.intersect, lumPreset: LumPreset.midtones),
    ],
    paramKey: 'exposure',
  ),
  BrushToolPreset(
    id: BrushToolPreset.burnId,
    titleKey: 'dodgeBurnBurn',
    defaultNameKey: 'localPresetBurnName',
    recipe: [
      ComponentRecipe('brush', MaskOp.add),
      ComponentRecipe('lumRange', MaskOp.intersect, lumPreset: LumPreset.midtones),
    ],
    paramKey: 'exposure',
  ),
  BrushToolPreset(
    id: BrushToolPreset.spongeId,
    titleKey: 'spongeTitle',
    defaultNameKey: 'localPresetSpongeName',
    recipe: [ComponentRecipe('brush', MaskOp.add)],
    paramKey: 'saturation',
  ),
  BrushToolPreset(
    id: BrushToolPreset.historyRestoreId,
    titleKey: 'historyRestoreTitle',
    defaultNameKey: 'localHistoryRestoreName',
    recipe: [ComponentRecipe('brush', MaskOp.add)],
    effectTypeId: 'historyRestore',
  ),
];
