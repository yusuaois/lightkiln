import 'package:flutter/material.dart';

import '../../state/providers.dart';

/// 显影工具的顺序：竖向布局的 tab 行和横向布局的工具栏都按它排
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
  DevelopTool.spotRemove,
  DevelopTool.healing,
  DevelopTool.spotHeal,
  DevelopTool.historyBrush,
  DevelopTool.lens,
  DevelopTool.sr,
  DevelopTool.watermark,
];

/// 每个显影工具的图标：两种布局用同一个，互不重复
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
  DevelopTool.spotRemove => Icons.approval_outlined,
  DevelopTool.healing => Icons.healing_outlined,
  DevelopTool.spotHeal => Icons.auto_fix_high_outlined,
  DevelopTool.historyBrush => Icons.history_edu_outlined,
  DevelopTool.watermark => Icons.branding_watermark_outlined,
  DevelopTool.lens => Icons.camera_outlined,
  DevelopTool.sr => Icons.hd_outlined,
  DevelopTool.info => Icons.info_outline,
};
