import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/geometry/vec.dart';
import '../state/providers.dart';

/// 修饰工具（§3.1.5 ④，`lib/retouch`）：仿制、修复、污点修复、历史画笔（H1）
enum RetouchToolKind {
  clone('clone', DevelopTool.spotRemove, 'spotRemoveTitle'),
  heal('heal', DevelopTool.healing, 'healingTitle'),
  spotHeal('spotHeal', DevelopTool.spotHeal, 'spotHealTitle'),
  history('history', DevelopTool.historyBrush, 'historyBrushTitle');

  /// 修饰笔画的 `toolId`（`retouch_tools.dart`）
  final String toolId;

  /// 右侧工具栏上的入口
  final DevelopTool tool;
  final String titleKey;
  const RetouchToolKind(this.toolId, this.tool, this.titleKey);

  /// 需要取样源点（仿制、修复）
  bool get needsSource => this == clone || this == heal;

  static RetouchToolKind? ofTool(DevelopTool t) {
    for (final k in values) {
      if (k.tool == t) return k;
    }
    return null;
  }
}

/// 一支修饰工具的笔刷设置
@immutable
class RetouchBrush {
  /// 半径，相对输出宽度（屏幕上随缩放不变：÷ 缩放），提交时换算到 C 像素
  final double radius;
  final double hardness;
  const RetouchBrush({this.radius = 0.02, this.hardness = 1.0});
  RetouchBrush copyWith({double? radius, double? hardness}) => RetouchBrush(
    radius: radius ?? this.radius,
    hardness: hardness ?? this.hardness,
  );
}

@immutable
class RetouchToolState {
  /// 各工具的笔刷设置（切换工具时各自保留）
  final Map<RetouchToolKind, RetouchBrush> brushes;

  /// 仿制 / 修复的取样源点（C 坐标）。换图时清掉
  final Vec2? source;

  /// 下一次点击是取样（手机上的「取样」按钮；桌面上按住 Alt 点击也是取样）
  final bool sampling;

  const RetouchToolState({
    this.brushes = const {
      RetouchToolKind.clone: RetouchBrush(),
      RetouchToolKind.heal: RetouchBrush(),
      RetouchToolKind.spotHeal: RetouchBrush(radius: 0.015, hardness: 0.6),
      RetouchToolKind.history: RetouchBrush(radius: 0.03, hardness: 0.6),
    },
    this.source,
    this.sampling = false,
  });

  RetouchBrush brushOf(RetouchToolKind k) => brushes[k] ?? const RetouchBrush();

  RetouchToolState copyWith({
    Map<RetouchToolKind, RetouchBrush>? brushes,
    Vec2? source,
    bool clearSource = false,
    bool? sampling,
  }) => RetouchToolState(
    brushes: brushes ?? this.brushes,
    source: clearSource ? null : (source ?? this.source),
    sampling: sampling ?? this.sampling,
  );
}

class RetouchToolNotifier extends Notifier<RetouchToolState> {
  @override
  RetouchToolState build() {
    // 换图：取样点属于那张图
    ref.listen(documentProvider.select((s) => s.path), (prev, next) {
      if (prev != next) state = state.copyWith(clearSource: true, sampling: false);
    });
    return const RetouchToolState();
  }

  void setBrush(RetouchToolKind k, RetouchBrush b) =>
      state = state.copyWith(brushes: {...state.brushes, k: b});

  /// 设好源点后自动关掉取样按钮（与按住 Alt 松开的行为一致）
  void setSource(Vec2 c) => state = state.copyWith(source: c, sampling: false);

  void toggleSampling() => state = state.copyWith(sampling: !state.sampling);
}

final retouchToolProvider =
    NotifierProvider<RetouchToolNotifier, RetouchToolState>(
      RetouchToolNotifier.new,
    );

/// 当前激活的修饰工具（右侧工具栏选中的那一支）；不是修饰工具时为 null
final activeRetouchToolProvider = Provider<RetouchToolKind?>(
  (ref) => RetouchToolKind.ofTool(ref.watch(developToolProvider)),
);
