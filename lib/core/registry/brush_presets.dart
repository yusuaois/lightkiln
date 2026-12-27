import 'package:flutter/foundation.dart';

import '../document/mask_component.dart';

/// A component of a preset: type and mode, plus a curve for range components.
@immutable
final class ComponentRecipe {
  final String typeId;
  final MaskOp op;
  final LumPreset? lumPreset;
  const ComponentRecipe(this.typeId, this.op, {this.lumPreset});
}

/// Defaults of new strokes. The radius is the initial size on screen.
@immutable
final class StrokeDefaults {
  final double hardness;
  final double flow;
  final double opacity;
  const StrokeDefaults({this.hardness = 0.8, this.flow = 1.0, this.opacity = 1.0});
}

/// A brush in the UI: component recipe, effect and stroke defaults.
///
/// Dodge, burn and sponge are presets of local adjustments, not brush systems of their own. [id] is
/// stored in `LocalAdjustment.presetId`.
@immutable
final class BrushToolPreset {
  final String id;

  /// Translation key of the name in the toolbar.
  final String titleKey;

  /// Translation key of the default name of its local adjustments, shown while their name is empty.
  ///
  /// Has one argument `{}`: the number, or the snapshot name for a history restore. See
  /// `display_names.dart`.
  final String defaultNameKey;
  final List<ComponentRecipe> recipe;

  /// Effect type: `params` or `historyRestore`.
  final String effectTypeId;

  /// Local parameter this brush changes (dodge / burn: exposure, sponge: saturation).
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

/// Built-in presets.
///
/// Dodge / burn: `[Brush(add), LuminanceRange(intersect, range)] + exposure ±EV`; sponge:
/// `[Brush(add)] + saturation ±`; history restore: `[Brush(add)] + historyRestore`.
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
