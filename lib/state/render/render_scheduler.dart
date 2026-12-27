import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../render/graph/gpu_pacer.dart';
import '../../utils/monotonic.dart';
import '../interaction_state.dart';

/// Priority of a render task, low to high.
enum RenderLane {
  /// Work nobody sees yet: prefetching (tiles around the viewport, source regions, the next finer
  /// level) and a base fully covered by tiles.
  prefetch,

  /// Histogram and history thumbnails: visible, but may be late.
  background,

  /// Base, crop editor, comparison with the original, mask display.
  preview,

  /// Tiles visible in the viewport.
  visible,

  /// The live session while painting, from pointer down to the promotion of the stroke.
  ///
  /// Its passes are small and do not wait for the commit, and other rendering yields to it at
  /// checkpoints. A pointer can rest without lifting, so a stroke without new points gives the lane
  /// up and takes it again with the next point (`ViewportRenderNotifier.liveIdleYield`).
  live,
}

/// Decides the order of the independent render loops (visible tiles, base, prefetch, histogram) and
/// which yield while the user interacts. Starts no rendering itself.
///
/// - Yielding ([RenderTicket.pause]): at a checkpoint (between nodes or tiles) a task waits while
///   one of higher priority is running. It keeps its intermediate results, and throws on waking
///   when cancelled. A pass is never interrupted. For [kPresentGrace] after a task ends, lower
///   lanes still wait, so that the frame showing its result comes first.
/// - Interaction ([interactionBegan], [interactionEnded], dragging a slider or curve): prefetching
///   does not start ([canPrefetch]) and running prefetches are cancelled at their next checkpoint
///   ([RenderTicket.cancelled]). While painting, the GPU backlog is smaller
///   ([GpuPacer.kInteractiveBacklogMs]), so that traces wait less. Idle ([idleFor]) needs
///   [kIdleBeforePrefetch] without interaction or visible rendering.
/// - Hands off ([handsOff]): what would interrupt the user, such as switching to a new tethered
///   photo, waits until the hand has been away for a while.
///
/// How much is submitted at a time is up to `GpuPacer` and applies to all rendering.
final class RenderScheduler {
  /// Delay between the end of an interaction and prefetching.
  static const Duration kIdleBeforePrefetch = Duration(milliseconds: 500);

  /// Time after the end of a task in which lower lanes neither resume nor start, so that the frame
  /// showing its result comes first.
  ///
  /// That frame is built only at the next vsync. Without this, waiting tasks would resume at once,
  /// and their preparation on the UI thread and first passes would delay it by tens of
  /// milliseconds.
  static const Duration kPresentGrace = Duration(milliseconds: 40);

  final _running = List<int>.filled(RenderLane.values.length, 0);
  final _waiters = <({RenderLane lane, Completer<void> done})>[];

  /// End of the grace period and time of the last work, from the monotonic clock ([monotonicNow]).
  /// After system time is set back, lower lanes would stay blocked for that long.
  Duration _graceUntil = Duration.zero;
  RenderLane _graceLane = RenderLane.prefetch;
  Timer? _graceTimer;
  int _interactions = 0;
  int _handleDrags = 0;
  bool _dragging = false;

  /// Last busy moment on the monotonic clock, null before any.
  Duration? _lastBusy;

  /// The hand still counts as on the screen for this long after a release: the pause between two
  /// strokes is that short.
  static Duration handsOffDelay = const Duration(seconds: 1);

  /// Last release on the monotonic clock, null before any interaction.
  Duration? _releasedAt;
  Completer<void>? _handsOff;
  Timer? _handsOffTimer;

  /// Whether the user is painting or dragging a slider or curve.
  bool get interacting => _interactions > 0 || _handleDrags > 0 || _dragging;

  /// Whether work nobody waits for may run: no interaction, live session, visible tile or base.
  bool get canPrefetch =>
      !interacting &&
      _running[RenderLane.live.index] == 0 &&
      _running[RenderLane.visible.index] == 0 &&
      _running[RenderLane.preview.index] == 0;

  /// Number of unfinished tasks. For tests: 0 when everything has settled.
  @visibleForTesting
  int get debugActiveTasks => _running.fold(0, (a, b) => a + b);

  /// Number of tasks waiting at a checkpoint.
  @visibleForTesting
  int get debugWaiting => _waiters.length;

  /// For tests that do not settle: running tasks per lane, waiting lanes, rest of the grace period
  /// and whether its timer is set.
  @visibleForTesting
  String get debugDescribe {
    final left = _graceUntil - monotonicNow();
    return "running ${[for (final l in RenderLane.values) if (_running[l.index] > 0) '${l.name}×${_running[l.index]}'].join(' ')}; "
        'waiting ${[for (final w in _waiters) w.lane.name].join(' ')}; '
        'grace ${_graceLane.name} ${left.inMicroseconds} µs left, timer ${_graceTimer == null ? 'none' : 'set'}; '
        'interactions $_interactions, handles $_handleDrags${_dragging ? ', dragging a slider' : ''}';
  }

  /// Starts a task. [RenderTicket.end] must follow in every case, also after a cancel or an error.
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
    // The end of a live session brings nothing new to the screen, since promotion yields the pixels
    // of its last frame: waiting tasks continue at once. The same for tasks without anything to
    // show ([presents] is false).
    if (presents && lane.index > RenderLane.prefetch.index && lane != RenderLane.live) {
      // Its result goes to the screen: lower lanes wait first ([kPresentGrace]).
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

  /// Whether a higher lane than [lane] ended within [kPresentGrace].
  ///
  /// [now] must be the same time for this check and for the timer in [_armGraceTimer], so the
  /// caller reads the clock once. With separate readings the grace period could end in between: the
  /// first says wait, the second sets no timer, and the task never wakes.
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

  /// Sets a timer for tasks that wait only for [kPresentGrace]. [now] is the time used to decide
  /// who waits, see [_held].
  void _armGraceTimer(Duration now) {
    if (_graceTimer != null || _waiters.isEmpty) return;
    final left = _graceUntil - now;
    if (left.isNegative) return;
    _graceTimer = Timer(left + const Duration(milliseconds: 1), () {
      _graceTimer = null;
      _wake();
    });
  }

  /// Sets the GPU backlog: smaller while painting, and when only work nobody sees is running. The
  /// next action has to wait for what is already submitted, and a slower prefetch bothers nobody.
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

  /// A stroke starts (pointer down). Pairs with [interactionEnded].
  void interactionBegan() {
    _interactions++;
    _applyInteraction();
  }

  void interactionEnded() {
    if (_interactions > 0) _interactions--;
    _applyInteraction();
  }

  /// The user starts to drag a control with its own transaction, such as a curve point. Pairs with
  /// [handleDragEnded].
  ///
  /// Counts only as interaction: as for sliders, the backlog is not reduced, and the preview is not
  /// drawn at a coarser level either.
  void handleDragBegan() {
    _handleDrags++;
    _applyInteraction();
  }

  void handleDragEnded() {
    if (_handleDrags > 0) _handleDrags--;
    _applyInteraction();
  }

  /// Dragging a slider (`isUserDraggingSliderProvider`).
  void setDragging(bool dragging) {
    if (_dragging == dragging) return;
    _dragging = dragging;
    _applyInteraction();
  }

  void _applyInteraction() {
    _touchBusy();
    // Reduce it only while painting: with a slider the renders are the interaction, and a smaller
    // backlog would slow them.
    _applyBacklog();
    if (!interacting) _releasedAt = monotonicNow();
    _armHandsOff();
  }

  /// Completes when the hand has been away for [handsOffDelay]. Null when it already has or was
  /// never down. A new press starts the wait over from its release.
  Future<void>? handsOff() {
    final released = _releasedAt;
    if (!interacting && (released == null || monotonicNow() - released >= handsOffDelay)) return null;
    final waiting = _handsOff;
    if (waiting != null) return waiting.future;
    final done = _handsOff = Completer<void>();
    _armHandsOff();
    return done.future;
  }

  /// Sets the timer only while someone waits and nothing is pressed. When it fires, it completes
  /// without checking the clock.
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

  /// Whether nothing (interaction, visible tile, base) has been busy for [d], including now.
  bool idleFor(Duration d) {
    final last = _lastBusy;
    return canPrefetch && (last == null || monotonicNow() - last >= d);
  }
}

/// Registration of a running task ([RenderScheduler.begin]).
final class RenderTicket {
  final RenderScheduler _scheduler;
  final RenderLane lane;
  bool _ended = false;

  RenderTicket._(this._scheduler, this.lane);

  /// For checkpoints (`DocRenderRequest.pause`): completes when all tasks of higher priority have
  /// ended, null when there are none.
  Future<void>? pause() => _ended ? null : _scheduler._pauseFor(lane);

  /// Waits for tasks of higher priority before rendering starts.
  ///
  /// The first checkpoint ([pause]) comes only after the preparation (building the graph, planning
  /// retouch strokes, computing keys), which would otherwise block the UI thread in the middle of
  /// visible tiles.
  Future<void> turn() async {
    for (var wait = pause(); wait != null; wait = pause()) {
      await wait;
    }
  }

  /// Whether to give up now: prefetching does when the user starts to interact, other lanes never.
  bool get cancelled => lane == RenderLane.prefetch && _scheduler.interacting;

  /// Ends the task.
  ///
  /// [presents]: a result goes to the screen, so lower lanes wait a little
  /// ([RenderScheduler.kPresentGrace]). Pass false when nothing was replaced, for example when all
  /// keys of a batch of tiles are unchanged.
  void end({bool presents = true}) {
    if (_ended) return;
    _ended = true;
    _scheduler._end(lane, presents: presents);
  }
}

/// The one scheduler of the app. Dragging a slider counts as interaction.
final renderSchedulerProvider = Provider<RenderScheduler>((ref) {
  final s = RenderScheduler();
  ref.onDispose(s.dispose);
  ref.listen<bool>(isUserDraggingSliderProvider, (_, next) => s.setDragging(next), fireImmediately: true);
  return s;
});
