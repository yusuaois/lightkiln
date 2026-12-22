import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 右侧工具栏当前选中的功能页
enum DevelopTool {
  light,
  color,
  curve,
  hsl,
  lut,
  detail,
  preset,
  local,
  spotRemove,
  healing,
  spotHeal,
  dodgeBurn,
  sponge,
  historyRestore,
  historyBrush,
  watermark,
  lens,
  sr,
  info,
}

class DevelopToolNotifier extends Notifier<DevelopTool> {
  @override
  DevelopTool build() => DevelopTool.light;
  void set(DevelopTool v) => state = v;
}

final developToolProvider = NotifierProvider<DevelopToolNotifier, DevelopTool>(
  DevelopToolNotifier.new,
);

/// 有局部调整蒙版提示（红色）的页面：局部调整、减淡 / 加深、海绵、恢复历史画面。切到别的页面时 overlay 和蒙版
/// 提示都不显示（选中项保留，切回来照常显示）
const kMaskOverlayTools = {
  DevelopTool.local,
  DevelopTool.dodgeBurn,
  DevelopTool.sponge,
  DevelopTool.historyRestore,
};
