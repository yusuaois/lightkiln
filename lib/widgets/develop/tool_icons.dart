import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../retouch/retouch_tool_state.dart';
import '../../state/providers.dart';

/// Order of the develop tools in the tabs of the portrait layout and the toolbar of the landscape
/// layout.
const kDevelopToolOrder = <DevelopTool>[
  DevelopTool.light,
  DevelopTool.color,
  DevelopTool.hsl,
  DevelopTool.lut,
  DevelopTool.detail,
  DevelopTool.preset,
  DevelopTool.local,
  DevelopTool.dodgeBurn,
  DevelopTool.sponge,
  DevelopTool.historyRestore,
  DevelopTool.spotRemove,
  DevelopTool.healing,
  DevelopTool.spotHeal,
  DevelopTool.historyBrush,
  DevelopTool.lens,
  DevelopTool.sr,
  DevelopTool.watermark,
];

/// Name of a develop tool, for the tabs in portrait and the tooltips of the toolbar in landscape.
String developToolTitle(DevelopTool t) {
  final retouch = RetouchToolKind.ofTool(t);
  if (retouch != null) return tr(retouch.titleKey);
  return switch (t) {
    DevelopTool.lut => 'LUT',
    DevelopTool.dodgeBurn => tr('dodgeBurnTitle'),
    DevelopTool.sponge => tr('spongeTitle'),
    DevelopTool.historyRestore => tr('historyRestoreTitle'),
    DevelopTool.sr => tr('superResolution'),
    _ => tr(t.name),
  };
}

/// Icon of a develop tool, the same in both layouts and different for every tool.
IconData developToolIcon(DevelopTool t) => switch (t) {
  DevelopTool.light => Icons.light_mode_outlined,
  DevelopTool.color => Icons.palette_outlined,
  DevelopTool.curve => Icons.show_chart,
  DevelopTool.hsl => Icons.gradient,
  DevelopTool.lut => Icons.view_in_ar_outlined,
  DevelopTool.detail => Icons.deblur_outlined,
  DevelopTool.preset => Icons.bookmarks_outlined,
  DevelopTool.local => Icons.brush_outlined,
  DevelopTool.dodgeBurn => Icons.tonality_outlined,
  DevelopTool.sponge => Icons.water_drop_outlined,
  DevelopTool.historyRestore => Icons.settings_backup_restore_outlined,
  DevelopTool.spotRemove => Icons.approval_outlined,
  DevelopTool.healing => Icons.healing_outlined,
  DevelopTool.spotHeal => Icons.auto_fix_high_outlined,
  DevelopTool.historyBrush => Icons.history_edu_outlined,
  DevelopTool.watermark => Icons.branding_watermark_outlined,
  DevelopTool.lens => Icons.camera_outlined,
  DevelopTool.sr => Icons.hd_outlined,
  DevelopTool.info => Icons.info_outline,
};
