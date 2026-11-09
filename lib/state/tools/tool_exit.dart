import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../retouch/retouch_tool_state.dart';

import '../providers.dart';

/// 切换右侧工具时退出上一个工具的活跃状态（局部调整的选中、画笔模式）
void exitToolOnChange(
  WidgetRef ref, {
  required DevelopTool? prev,
  required DevelopTool next,
}) {
  if (prev == null || prev == next) return;
  if (prev == DevelopTool.local) exitLocalTool(ref);
  // 修饰工具：离开时关掉取样按钮（源点保留，回来接着用）
  if (RetouchToolKind.ofTool(prev) != null && ref.read(retouchToolProvider).sampling) {
    ref.read(retouchToolProvider.notifier).toggleSampling();
  }
}

/// 退出局部调整工具：清除选中，画笔模式回到手绘
void exitLocalTool(WidgetRef ref) {
  ref.read(selectedLocalIdProvider.notifier).set(null);
  final mode = ref.read(brushSettingsProvider).mode;
  if (mode != BrushMode.paint) {
    ref.read(brushSettingsProvider.notifier).setMode(BrushMode.paint);
  }
}

/// 退出当前活跃工具（换图时）
void exitCurrentTool(WidgetRef ref) {
  if (ref.read(developToolProvider) == DevelopTool.local) exitLocalTool(ref);
}

/// 「重置」：回到没有任何编辑的原图（全局、几何、局部调整、修饰层都去掉；可以撤销）。
/// 读不懂、原样保留的数据（新版本的字段、v1 里不认识的画笔）不去掉
void resetDocument(WidgetRef ref) {
  ref.read(documentProvider.notifier).apply(
    (d) => EditDocument(source: d.source, extras: d.extras),
    labelKeys: const ['reset'],
  );
}
