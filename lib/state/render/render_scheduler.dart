import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../render/graph/gpu_pacer.dart';
import '../../utils/monotonic.dart';
import '../interaction_state.dart';

/// 渲染任务的优先级，低 → 高（阶段 6 子步骤 h）：可见的 tile > 整图预览 > 直方图、缩略图 > 预加载
enum RenderLane {
  /// 还没有人看的工作：预加载（视口外一圈的 tile、源图区域、细一层的层级）、被 tile 完全盖住的整图预览
  prefetch,

  /// 直方图、历史记录的缩略图：看得见，但是晚一点没关系——让可见的 tile 和整图预览先画
  background,

  /// 整图预览（基层）、裁剪编辑、对比原图、蒙版显示
  preview,

  /// 视口里看得见的 tile
  visible,
}

/// 渲染调度（阶段 6 子步骤 h）：几个各自为政的渲染循环（可见的 tile、整图预览、预加载、直方图……）之间的
/// **先后**，和**交互期间谁让路**。它不自己发起渲染，只回答两件事：
///
/// 1. **让路**（[RenderTicket.pause]）：一个任务在检查点（节点之间、tile 之间）问一次；这时如果有优先级更高的任务
///    在进行，就在这里等到它们都结束再继续（等的时候手里的中间结果留着；被取消的话醒来就抛）。所以可见的 tile
///    开始画的时候，正在画的整图预览、预加载、直方图在下一个节点停下，把 GPU 让给它。
///    低优先级的任务只在检查点停，不会被抢断在一个 pass 中间。一个任务结束之后 [kPresentGrace] 里，比它低的几档
///    仍然等着：显示它的结果的那一帧先走。
/// 2. **交互**（[interactionBegan] / [interactionEnded]，以及拖滑块）：用户正在画一笔、拖滑块。这期间
///    - 预加载不开始（[canPrefetch]），正在做的在下一个检查点取消（[RenderTicket.cancelled]）；
///    - 画笔期间按帧限量的积压上限调小（[GpuPacer.kInteractiveBacklogMs]）：还在画的重的渲染（上一笔的 tile）
///      积在 GPU 上的工作更少，笔迹的示意等得更短。
///    交互结束、并且之后 [kIdleBeforePrefetch] 里没有新的交互和可见的渲染，才算空闲（[whenIdle]）。
///
/// 按帧限量本身（每一段提交多少）在 `GpuPacer` 里，对所有渲染都生效，不经过这里
final class RenderScheduler {
  /// 交互结束之后隔多久才开始预加载
  static const Duration kIdleBeforePrefetch = Duration(milliseconds: 500);

  /// 一个任务结束之后这么久里，比它低的几档还不恢复、不开始：显示它的结果的那一帧先走（那一帧要到下一个 vsync
  /// 才开始构建）。不留的话，等着的直方图、缩略图、覆盖率的预备在可见的一批结束的同一刻恢复，它们开头的准备
  /// （N = 500 的文档在手机上十几毫秒的界面线程）和头几个 pass 正好挡在那一帧前面：tile 画完了，上屏却晚几十毫秒
  static const Duration kPresentGrace = Duration(milliseconds: 40);

  final _running = List<int>.filled(RenderLane.values.length, 0);
  final _waiters = <({RenderLane lane, Completer<void> done})>[];

  /// 宽限期到什么时候、上一次忙是什么时候：都按单调时钟（[monotonicNow]）记，不按系统时间——系统时间往回调
  /// 之后，按它记的「到这一刻之前都让着」会一直成立，低优先级的任务被挡住那么久
  Duration _graceUntil = Duration.zero;
  RenderLane _graceLane = RenderLane.prefetch;
  Timer? _graceTimer;
  int _interactions = 0;
  bool _dragging = false;
  int _busyStamp = 0;

  /// 上一次「忙」的时刻（单调时钟）；还没有忙过时为 null
  Duration? _lastBusy;

  /// 用户正在画一笔 / 拖滑块
  bool get interacting => _interactions > 0 || _dragging;

  /// 现在可以做预加载这一类「没有人在等」的工作：没有交互，也没有可见的 tile、整图预览在画
  bool get canPrefetch =>
      !interacting && _running[RenderLane.visible.index] == 0 && _running[RenderLane.preview.index] == 0;

  /// 还没有结束的任务数（测试：全部静止之后应当是 0）
  @visibleForTesting
  int get debugActiveTasks => _running.fold(0, (a, b) => a + b);

  /// 等在检查点上的任务数（测试）
  @visibleForTesting
  int get debugWaiting => _waiters.length;

  /// 每次「忙」的状态变化（交互开始 / 结束、高优先级的任务开始 / 结束）加一：预加载用它判断这段时间里是不是
  /// 一直空闲
  int get busyStamp => _busyStamp;

  /// 开始一个任务。结束时（无论成功、取消、出错）必须 [RenderTicket.end]
  RenderTicket begin(RenderLane lane) {
    _running[lane.index]++;
    if (lane.index >= RenderLane.preview.index) _touchBusy();
    _applyBacklog();
    return RenderTicket._(this, lane);
  }

  void _end(RenderLane lane) {
    _running[lane.index]--;
    assert(_running[lane.index] >= 0);
    if (lane.index >= RenderLane.preview.index) _touchBusy();
    if (lane.index > RenderLane.prefetch.index) {
      // 它的结果要上屏：比它低的先等一等（[kPresentGrace]）
      final now = monotonicNow();
      if (now > _graceUntil || lane.index >= _graceLane.index) {
        _graceLane = lane;
        _graceUntil = now + kPresentGrace;
      }
    }
    _applyBacklog();
    _wake();
  }

  bool _higherActive(RenderLane lane) {
    for (var i = lane.index + 1; i < _running.length; i++) {
      if (_running[i] > 0) return true;
    }
    return false;
  }

  /// 比 [lane] 高的一档刚结束（[kPresentGrace] 之内）
  bool _held(RenderLane lane) => lane.index < _graceLane.index && monotonicNow() < _graceUntil;

  Future<void>? _pauseFor(RenderLane lane) {
    if (!_higherActive(lane) && !_held(lane)) return null;
    final done = Completer<void>();
    _waiters.add((lane: lane, done: done));
    _armGraceTimer();
    return done.future;
  }

  void _wake() {
    if (_waiters.isEmpty) return;
    for (final w in _waiters.toList()) {
      if (_higherActive(w.lane) || _held(w.lane)) continue;
      _waiters.remove(w);
      w.done.complete();
    }
    _armGraceTimer();
  }

  /// 还有只因为 [kPresentGrace] 等着的任务：到点叫醒（没有人等就不设定时器）
  void _armGraceTimer() {
    if (_graceTimer != null || _waiters.isEmpty) return;
    final left = _graceUntil - monotonicNow();
    if (left.isNegative) return;
    _graceTimer = Timer(left + const Duration(milliseconds: 1), () {
      _graceTimer = null;
      _wake();
    });
  }

  /// 按帧限量的积压上限：画笔期间调小；只有「还没有人看的工作」在画（预加载、被盖住的基层）时也调小——
  /// 这时来的操作（平移、改参数）要等的是已经提交给 GPU 的那些，越少越好，而它们自己慢一点没有人在等
  void _applyBacklog() {
    final wanted =
        _running[RenderLane.visible.index] > 0 ||
        _running[RenderLane.preview.index] > 0 ||
        _running[RenderLane.background.index] > 0;
    final unseenOnly = !wanted && _running[RenderLane.prefetch.index] > 0;
    GpuPacer.backlogMs = _interactions > 0 || unseenOnly ? GpuPacer.kInteractiveBacklogMs : GpuPacer.kDefaultBacklogMs;
  }

  void _touchBusy() {
    _busyStamp++;
    _lastBusy = monotonicNow();
  }

  /// 用户开始画一笔（指针落下）。与 [interactionEnded] 成对
  void interactionBegan() {
    _interactions++;
    _applyInteraction();
  }

  void interactionEnded() {
    if (_interactions > 0) _interactions--;
    _applyInteraction();
  }

  /// 拖滑块（`isUserDraggingSliderProvider`）
  void setDragging(bool dragging) {
    if (_dragging == dragging) return;
    _dragging = dragging;
    _applyInteraction();
  }

  void _applyInteraction() {
    _touchBusy();
    // 只在画笔期间调小：拖滑块时那些渲染本身就是交互的内容，一段调小只会让预览更新得更慢
    _applyBacklog();
  }

  /// 从上一次「忙」（交互、可见的 tile、整图预览）到现在是不是已经过了 [d]，而且现在也不忙
  bool idleFor(Duration d) {
    final last = _lastBusy;
    return canPrefetch && (last == null || monotonicNow() - last >= d);
  }

  /// 等到空闲了 [d]（见 [idleFor]）。期间每次又忙起来就重新计时
  Future<void> whenIdle([Duration d = kIdleBeforePrefetch]) async {
    while (!idleFor(d)) {
      final left = d - (monotonicNow() - (_lastBusy ?? Duration.zero));
      await Future<void>.delayed(left > const Duration(milliseconds: 20) ? left : const Duration(milliseconds: 20));
    }
  }
}

/// 一个进行中的渲染任务在调度器里的登记（[RenderScheduler.begin]）
final class RenderTicket {
  final RenderScheduler _scheduler;
  final RenderLane lane;
  bool _ended = false;

  RenderTicket._(this._scheduler, this.lane);

  /// 检查点上调用（`DocRenderRequest.pause`）：有优先级更高的任务在进行时返回一个等它们结束的 future，否则 null
  Future<void>? pause() => _ended ? null : _scheduler._pauseFor(lane);

  /// 开始渲染之前调用：有优先级更高的任务在进行就等到它们都结束。检查点（[pause]）在渲染内部——节点之间；
  /// 而一次渲染开头的准备（建图、规划修饰笔画、算键：N = 500 的文档在手机上占界面线程十几毫秒）在第一个检查点
  /// 之前，不先排队的话它正好插在可见的那一批 tile 中间
  Future<void> turn() async {
    for (var wait = pause(); wait != null; wait = pause()) {
      await wait;
    }
  }

  /// 这个任务现在应当放弃：预加载在用户开始交互时让路（别的不因为交互取消）
  bool get cancelled => lane == RenderLane.prefetch && _scheduler.interacting;

  void end() {
    if (_ended) return;
    _ended = true;
    _scheduler._end(lane);
  }
}

/// 整个 app 一个调度器。拖滑块算交互
final renderSchedulerProvider = Provider<RenderScheduler>((ref) {
  final s = RenderScheduler();
  ref.listen<bool>(isUserDraggingSliderProvider, (_, next) => s.setDragging(next), fireImmediately: true);
  return s;
});
