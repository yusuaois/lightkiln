import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../render/graph/gpu_pacer.dart';
import '../../utils/monotonic.dart';
import '../interaction_state.dart';

/// 渲染任务的优先级，低 → 高（阶段 6 子步骤 h）：可见的 tile > 整图预览 > 直方图、缩略图 > 预加载；
/// 阶段 7b 在最上面加了涂抹中的实时会话
enum RenderLane {
  /// 还没有人看的工作：预加载（视口外一圈的 tile、源图区域、细一层的层级）、被 tile 完全盖住的整图预览
  prefetch,

  /// 直方图、历史记录的缩略图：看得见，但是晚一点没关系——让可见的 tile 和整图预览先画
  background,

  /// 整图预览（基层）、裁剪编辑、对比原图、蒙版显示
  preview,

  /// 视口里看得见的 tile
  visible,

  /// 涂抹中的实时会话（阶段 7b，`ViewportRenderNotifier` 的 live*）：从落笔到这一笔晋升完。它每帧的 pass 很小、
  /// 不等提交，别的渲染（上一笔之后的补齐、直方图、整图预览）在检查点上给它让路。一笔按着不动、很久没有新的点时
  /// 先让出，来了新的点再登记（`ViewportRenderNotifier.liveIdleYield`）：指针可以一直不抬起也不取消
  live,
}

/// 渲染调度（阶段 6 子步骤 h）：几个各自为政的渲染循环（可见的 tile、整图预览、预加载、直方图……）之间的
/// **先后**，和**交互期间谁让路**。它不自己发起渲染，只回答两件事：
///
/// 1. **让路**（[RenderTicket.pause]）：一个任务在检查点（节点之间、tile 之间）问一次；这时如果有优先级更高的任务
///    在进行，就在这里等到它们都结束再继续（等的时候手里的中间结果留着；被取消的话醒来就抛）。所以可见的 tile
///    开始画的时候，正在画的整图预览、预加载、直方图在下一个节点停下，把 GPU 让给它。
///    低优先级的任务只在检查点停，不会被抢断在一个 pass 中间。一个任务结束之后 [kPresentGrace] 里，比它低的几档
///    仍然等着：显示它的结果的那一帧先走。
/// 2. **交互**（[interactionBegan] / [interactionEnded]，以及拖滑块、拖曲线）：用户正在画一笔、拖滑块、拖曲线。这期间
///    - 预加载不开始（[canPrefetch]），正在做的在下一个检查点取消（[RenderTicket.cancelled]）；
///    - 画笔期间按帧限量的积压上限调小（[GpuPacer.kInteractiveBacklogMs]）：还在画的重的渲染（上一笔的 tile）
///      积在 GPU 上的工作更少，笔迹的示意等得更短。
///    交互结束、并且之后 [kIdleBeforePrefetch] 里没有新的交互和可见的渲染，才算空闲（[idleFor]）。
/// 3. **手离开了没有**（[handsOff]）：会打断用户的事（联机来了新照片，切过去）等到手离开一会儿再做。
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
  int _handleDrags = 0;
  bool _dragging = false;

  /// 上一次「忙」的时刻（单调时钟）；还没有忙过时为 null
  Duration? _lastBusy;

  /// 松手之后这么久里还算手没有离开：一笔接一笔地画，中间就这么短
  static Duration handsOffDelay = const Duration(seconds: 1);

  /// 上一次松手的时刻（单调时钟）；还没有交互过时为 null
  Duration? _releasedAt;
  Completer<void>? _handsOff;
  Timer? _handsOffTimer;

  /// 用户正在画一笔 / 拖滑块 / 拖曲线
  bool get interacting => _interactions > 0 || _handleDrags > 0 || _dragging;

  /// 现在可以做预加载这一类「没有人在等」的工作：没有交互，也没有实时会话、可见的 tile、整图预览在画
  bool get canPrefetch =>
      !interacting &&
      _running[RenderLane.live.index] == 0 &&
      _running[RenderLane.visible.index] == 0 &&
      _running[RenderLane.preview.index] == 0;

  /// 还没有结束的任务数（测试：全部静止之后应当是 0）
  @visibleForTesting
  int get debugActiveTasks => _running.fold(0, (a, b) => a + b);

  /// 等在检查点上的任务数（测试）
  @visibleForTesting
  int get debugWaiting => _waiters.length;

  /// 测试：静止不下来时打出来看——各档在进行的任务数、等着的各是哪一档、宽限期还剩多久、到点叫醒的定时器在不在
  @visibleForTesting
  String get debugDescribe {
    final left = _graceUntil - monotonicNow();
    return '在进行 ${[for (final l in RenderLane.values) if (_running[l.index] > 0) '${l.name}×${_running[l.index]}'].join(' ')}；'
        '在等 ${[for (final w in _waiters) w.lane.name].join(' ')}；'
        '宽限期 ${_graceLane.name} 还剩 ${left.inMicroseconds} µs，定时器${_graceTimer == null ? '没有' : '在'}；'
        '交互 $_interactions、拖着的点 $_handleDrags${_dragging ? '、在拖滑块' : ''}';
  }

  /// 开始一个任务。结束时（无论成功、取消、出错）必须 [RenderTicket.end]
  RenderTicket begin(RenderLane lane) {
    _running[lane.index]++;
    if (lane.index >= RenderLane.preview.index) _touchBusy();
    _applyBacklog();
    return RenderTicket._(this, lane);
  }

  void _end(RenderLane lane, {bool presents = true}) {
    _running[lane.index]--;
    assert(_running[lane.index] >= 0);
    if (lane.index >= RenderLane.preview.index) _touchBusy();
    // 实时会话结束时没有新的画面要上屏（晋升出来的与涂抹中最后一帧是同样的像素），不用让别的等：等着的
    // （上一笔之后的补齐、直方图、蒙版提示）马上接着做。别的任务说明自己没有东西要上屏（[presents] 为 false）时同样
    if (presents && lane.index > RenderLane.prefetch.index && lane != RenderLane.live) {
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

  /// 比 [lane] 高的一档刚结束（[kPresentGrace] 之内）。[now]：这一次判断用的时刻。
  ///
  /// **「要不要等」和「定时器还要多久」（[_armGraceTimer]）必须按同一个时刻算**，所以时钟由调用方读一次传进来。
  /// 各读各的话，宽限期在两次读之间到头时，前一次判成要等、后一次算出来已经过了点而不设定时器：等着的任务没有人
  /// 叫醒，之后没有别的任务结束就一直停着（基层、会话的备料停在检查点上）。这不只是几微秒的巧合——定时器是按
  /// 设它那一刻的宽限期到点的，宽限期之后被另一个任务的结束延长一两毫秒时（一批全部命中缓存的 tile 紧接着上一批
  /// 结束），它到点的时刻正好落在延长后的宽限期到头的前后
  bool _held(RenderLane lane, Duration now) => lane.index < _graceLane.index && now < _graceUntil;

  Future<void>? _pauseFor(RenderLane lane) {
    final now = monotonicNow();
    if (!_higherActive(lane) && !_held(lane, now)) return null;
    final done = Completer<void>();
    _waiters.add((lane: lane, done: done));
    _armGraceTimer(now);
    return done.future;
  }

  void _wake() {
    if (_waiters.isEmpty) return;
    final now = monotonicNow();
    for (final w in _waiters.toList()) {
      if (_higherActive(w.lane) || _held(w.lane, now)) continue;
      _waiters.remove(w);
      w.done.complete();
    }
    _armGraceTimer(now);
  }

  /// 还有只因为 [kPresentGrace] 等着的任务：到点叫醒（没有人等就不设定时器）。[now]：刚才判断谁要等时用的那个
  /// 时刻（见 [_held]）：有任务按它判成了要等，这里按它算出来的就一定还没过点
  void _armGraceTimer(Duration now) {
    if (_graceTimer != null || _waiters.isEmpty) return;
    final left = _graceUntil - now;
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
        _running[RenderLane.live.index] > 0 ||
        _running[RenderLane.visible.index] > 0 ||
        _running[RenderLane.preview.index] > 0 ||
        _running[RenderLane.background.index] > 0;
    final unseenOnly = !wanted && _running[RenderLane.prefetch.index] > 0;
    GpuPacer.backlogMs = _interactions > 0 || unseenOnly ? GpuPacer.kInteractiveBacklogMs : GpuPacer.kDefaultBacklogMs;
  }

  void _touchBusy() => _lastBusy = monotonicNow();

  /// 用户开始画一笔（指针落下）。与 [interactionEnded] 成对
  void interactionBegan() {
    _interactions++;
    _applyInteraction();
  }

  void interactionEnded() {
    if (_interactions > 0) _interactions--;
    _applyInteraction();
  }

  /// 用户开始拖一个自己开事务的控件（曲线上的点）。与 [handleDragEnded] 成对。只算「正在交互」：积压上限和拖滑块时
  /// 一样不调小，预览也不画粗一级
  void handleDragBegan() {
    _handleDrags++;
    _applyInteraction();
  }

  void handleDragEnded() {
    if (_handleDrags > 0) _handleDrags--;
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
    if (!interacting) _releasedAt = monotonicNow();
    _armHandsOff();
  }

  /// 手离开满 [handsOffDelay] 时完成；已经离开这么久、或者没有按过时返回 null。等的时候又按下了，从那一次松手重新算
  Future<void>? handsOff() {
    final released = _releasedAt;
    if (!interacting && (released == null || monotonicNow() - released >= handsOffDelay)) return null;
    final waiting = _handsOff;
    if (waiting != null) return waiting.future;
    final done = _handsOff = Completer<void>();
    _armHandsOff();
    return done.future;
  }

  /// 有人等、手松开了才设定时器。到点直接完成，不再对时刻
  void _armHandsOff() {
    _handsOffTimer?.cancel();
    _handsOffTimer = null;
    final released = _releasedAt;
    if (_handsOff == null || interacting || released == null) return;
    final left = handsOffDelay - (monotonicNow() - released);
    _handsOffTimer = Timer(left.isNegative ? Duration.zero : left, () {
      _handsOffTimer = null;
      final done = _handsOff;
      _handsOff = null;
      done?.complete();
    });
  }

  void dispose() {
    _handsOffTimer?.cancel();
    _handsOffTimer = null;
  }

  /// 从上一次「忙」（交互、可见的 tile、整图预览）到现在是不是已经过了 [d]，而且现在也不忙
  bool idleFor(Duration d) {
    final last = _lastBusy;
    return canPrefetch && (last == null || monotonicNow() - last >= d);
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

  /// [presents]：这个任务有结果要上屏，结束之后比它低的几档先等一等（[RenderScheduler.kPresentGrace]）。什么都没有
  /// 换上（一批 tile 的键都没变、只是核对了一遍）时给 false：没有要先走的那一帧，等着的马上接着做
  void end({bool presents = true}) {
    if (_ended) return;
    _ended = true;
    _scheduler._end(lane, presents: presents);
  }
}

/// 整个 app 一个调度器。拖滑块算交互
final renderSchedulerProvider = Provider<RenderScheduler>((ref) {
  final s = RenderScheduler();
  ref.onDispose(s.dispose);
  ref.listen<bool>(isUserDraggingSliderProvider, (_, next) => s.setDragging(next), fireImmediately: true);
  return s;
});
