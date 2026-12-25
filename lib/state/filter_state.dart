import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models/tethered_shot.dart';
import 'providers.dart';

enum FlagFilter { all, pickOnly, rejectHidden }

@immutable
class ShotFilter {
  final int minRating; // 0 = 不限
  final FlagFilter flag; // all = 不限

  const ShotFilter({this.minRating = 0, this.flag = FlagFilter.all});

  bool get isActive => minRating > 0 || flag != FlagFilter.all;

  bool matches(TetheredShot s) {
    if (s.rating < minRating) return false;
    switch (flag) {
      case FlagFilter.pickOnly:
        if (s.flag != ShotFlag.pick) return false;
      case FlagFilter.rejectHidden:
        if (s.flag == ShotFlag.reject) return false;
      case FlagFilter.all:
        break;
    }
    return true;
  }

  ShotFilter copyWith({int? minRating, FlagFilter? flag}) => ShotFilter(
    minRating: minRating ?? this.minRating,
    flag: flag ?? this.flag,
  );
}

class ShotFilterNotifier extends Notifier<ShotFilter> {
  @override
  ShotFilter build() => const ShotFilter();
  void setMinRating(int r) => _set(state.copyWith(minRating: r));
  void setFlag(FlagFilter f) => _set(state.copyWith(flag: f));
  void reset() => _set(const ShotFilter());

  void _set(ShotFilter filter) {
    state = filter;
    ref.read(shotsNotifierProvider.notifier).leaveHidden();
  }
}

final shotFilterProvider = NotifierProvider<ShotFilterNotifier, ShotFilter>(
  ShotFilterNotifier.new,
);

/// 上一张 / 下一张：从 [active] 往 [delta]（±1）的方向走到第一张看得见的，到头绕回去。[active] 自己看不见时，从它在
/// 全表里的位置找起。一张都看不见、[active] 不在全表里时为 null
String? stepVisible(List<TetheredShot> all, List<TetheredShot> visible, String active, int delta) {
  final at = all.indexWhere((s) => s.path == active);
  if (at < 0) return null;
  final shown = {for (final s in visible) s.path};
  for (var i = 1; i <= all.length; i++) {
    final path = all[(at + i * delta) % all.length].path;
    if (shown.contains(path)) return path;
  }
  return null;
}

/// [active] 看不见了换到哪一张：全表里它后面第一张看得见的，后面没有就往前找。一张都看不见、[active] 不在全表里时为 null
String? nearestVisible(List<TetheredShot> all, List<TetheredShot> visible, String active) {
  final at = all.indexWhere((s) => s.path == active);
  if (at < 0) return null;
  final shown = {for (final s in visible) s.path};
  for (final s in all.skip(at + 1).followedBy(all.take(at).toList().reversed)) {
    if (shown.contains(s.path)) return s.path;
  }
  return null;
}

/// 过滤后的 shots
final filteredShotsProvider = Provider<List<TetheredShot>>((ref) {
  final shots = ref.watch(shotsNotifierProvider);
  final filter = ref.watch(shotFilterProvider);
  if (!filter.isActive) return shots;
  return shots.where(filter.matches).toList();
});
