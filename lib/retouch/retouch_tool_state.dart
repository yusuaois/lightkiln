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

  /// 用不用压力控制流量：流量 < 1 对修复、污点修复是「修一半」，这两种只用压力控制大小
  bool get pressureFlow => this == clone || this == history;

  static RetouchToolKind? ofTool(DevelopTool t) {
    for (final k in values) {
      if (k.tool == t) return k;
    }
    return null;
  }
}

/// 修饰工具笔刷大小的范围（半径 ÷ 输出宽度；界面上的写法和局部画笔一样）
const double kRetouchRadiusMin = 0.002, kRetouchRadiusMax = 0.1;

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

  /// 仿制 / 修复的取样源点（C 坐标）。换图时清掉。对齐之后是上一笔终点对应的源点
  final Vec2? source;

  /// 「对齐」取样（PS 的默认方式）：取样后的第一笔定下的偏移（源 − 目标，C 像素），之后每一笔都用
  /// 它，取样点跟着光标走。重新取样时清掉
  final Vec2? alignedOffset;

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
    this.alignedOffset,
    this.sampling = false,
  });

  RetouchBrush brushOf(RetouchToolKind k) => brushes[k] ?? const RetouchBrush();

  /// 光标在 [cursor]（C 坐标）时取样点的位置：对齐之后跟着光标，否则是 [source]
  Vec2? sourceFor(Vec2? cursor) {
    final o = alignedOffset;
    if (o != null && cursor != null) return Vec2(cursor.x + o.x, cursor.y + o.y);
    return source;
  }

  RetouchToolState copyWith({
    Map<RetouchToolKind, RetouchBrush>? brushes,
    Vec2? source,
    bool clearSource = false,
    Vec2? alignedOffset,
    bool clearAligned = false,
    bool? sampling,
  }) => RetouchToolState(
    brushes: brushes ?? this.brushes,
    source: clearSource ? null : (source ?? this.source),
    alignedOffset: clearSource || clearAligned ? null : (alignedOffset ?? this.alignedOffset),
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

  /// 设好源点后自动关掉取样按钮（与按住 Alt 松开的行为一致）。重新取样：下一笔重新定对齐偏移
  void setSource(Vec2 c) =>
      state = state.copyWith(source: c, clearAligned: true, sampling: false);

  /// 从 [first]（C 坐标）开始的一笔用的取样偏移（源 − 目标）。取样后的第一笔定下对齐偏移，之后
  /// 每一笔都用它（PS 的「对齐」，v1 的行为）；还没取样时为 null
  Vec2? offsetForStroke(Vec2 first) {
    final aligned = state.alignedOffset;
    if (aligned != null) return aligned;
    final src = state.source;
    if (src == null) return null;
    final o = Vec2(src.x - first.x, src.y - first.y);
    state = state.copyWith(alignedOffset: o);
    return o;
  }

  /// 一笔在 [last]（C 坐标）结束：取样点停在终点对应的位置（光标离开画面时显示在这里）
  void strokeEnded(Vec2 last) {
    final o = state.alignedOffset;
    if (o == null) return;
    state = state.copyWith(source: Vec2(last.x + o.x, last.y + o.y));
  }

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
