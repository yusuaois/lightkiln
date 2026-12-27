import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Page of the tool panel.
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

/// Pages with a mask hint: local adjustments, dodge and burn, sponge, history restore. On others
/// neither overlay nor hint is shown; the selection stays.
const kMaskOverlayTools = {
  DevelopTool.local,
  DevelopTool.dodgeBurn,
  DevelopTool.sponge,
  DevelopTool.historyRestore,
};
