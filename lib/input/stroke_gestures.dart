import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// Decides which gestures are brush strokes.
///
/// The overlay sits inside an `InteractiveViewer`. Drag callbacks of `GestureDetector` would drop
/// the points before the drag threshold and give neither pressure nor timestamps, so points and
/// ownership are separate:
/// - Points are passed on from pointer down, without a threshold ([StrokeInputRegion.onStart], then
///   [StrokeInputRegion.onPoint] for each move).
/// - Ownership is decided by two recognizers in the gesture arena. A pen is accepted at once
///   ([ImmediateStrokeRecognizer]). A finger or mouse is accepted when its path exceeds the drag
///   threshold or when it lifts before that, a tap ([StrokeOwnershipRecognizer]).
///
/// A second finger before acceptance gives the stroke up ([StrokeInputRegion.onGiveUp]) and leaves
/// both fingers to the viewer for zooming. Pointers that arrive after acceptance are swallowed. The
/// part painted before acceptance is shown live; the caller removes it when the stroke is given up.
///
/// When the app loses focus, a running stroke ends with the points it has, as if lifted, and later
/// events of that pointer are ignored. A cancelled pointer is neither committed nor given up at
/// first, because the cancel can arrive before the lifecycle change: the stroke waits
/// [StrokeOwnership.leaveWait], ends normally if the app leaves, and is given up otherwise or when
/// another pointer goes down.

/// Pointer kinds the brush overlays accept in stylus mode. Fingers pan, zoom and double-tap the
/// preview.
const Set<PointerDeviceKind> kStylusModeOverlayDevices = {
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.mouse,
};

/// State shared by the two recognizers, for one stroke at a time, and the callbacks to the owner.
///
/// Order: [onStart], [onPoint]…, [onConfirmed], [onPoint]…, [onEnd]. [onGiveUp] can end it at any
/// time: before confirmation when a second finger goes down or another recognizer wins, later when
/// the system cancels the pointer and the app does not leave within [leaveWait]. A cancel first
/// calls [onSuspended], then [onEnd] or [onGiveUp].
final class StrokeOwnership {
  StrokeOwnership({
    required this.onStart,
    this.onConfirmed,
    required this.onEnd,
    required this.onGiveUp,
    this.onSuspended,
  });

  /// How long to wait after a cancel to see whether the app is leaving.
  static Duration leaveWait = const Duration(milliseconds: 150);

  /// Pointer down: a stroke starts, not confirmed yet. `event.localPosition` is local to the
  /// recognizer's widget.
  void Function(PointerDownEvent event) onStart;

  /// The stroke is confirmed, and the viewer no longer gets this pointer.
  VoidCallback? onConfirmed;

  /// A confirmed stroke was lifted. [tap] means that its path stayed below the drag threshold.
  void Function(PointerUpEvent event, {required bool tap}) onEnd;

  /// The stroke does not count: remove what is shown and commit nothing.
  VoidCallback onGiveUp;

  /// The pointer was cancelled and the app may be leaving. [onEnd] or [onGiveUp] follows. Do not
  /// commit if the widget is unmounted meanwhile.
  VoidCallback? onSuspended;

  int? _pointer;
  bool _confirmed = false;
  double _travel = 0;
  double _slop = 0;

  /// Latest down or move event of this pointer, from which a pointer up is made when the app
  /// leaves.
  PointerEvent? _last;

  /// Lets the recognizer that started a pending stroke give way (see [dropPending],
  /// [absorbPending]).
  void Function(int pointer)? _release;
  void Function(int pointer)? _absorb;

  /// Lets the recognizer that started the stroke end it when the app leaves (see [leave]).
  void Function(int pointer)? _leave;

  /// The cancelled stroke that waits to see whether the app leaves.
  ({bool confirmed, bool tap, PointerEvent last})? _waiting;
  Timer? _waitTimer;

  /// Pointer of the current stroke, pending or confirmed. Null when there is none.
  int? get pointer => _pointer;
  bool get isActive => _pointer != null;
  bool get isConfirmed => _pointer != null && _confirmed;
  bool owns(int pointer) => pointer == _pointer;

  void _begin(
    PointerDownEvent event, {
    required double slop,
    void Function(int pointer)? release,
    void Function(int pointer)? absorb,
    required void Function(int pointer) leave,
  }) {
    assert(_pointer == null);
    downSeen();
    _pointer = event.pointer;
    _confirmed = false;
    _travel = 0;
    _slop = slop;
    _last = event;
    _release = release;
    _absorb = absorb;
    _leave = leave;
    onStart(event);
  }

  void _moved(PointerMoveEvent event, double distance) {
    if (event.pointer != _pointer) return;
    _travel += distance;
    _last = event;
  }

  void _confirm(int pointer) {
    if (pointer != _pointer || _confirmed) return;
    _confirmed = true;
    _release = null;
    _absorb = null;
    onConfirmed?.call();
  }

  void _end(PointerUpEvent event) {
    if (event.pointer != _pointer) return;
    final confirmed = _confirmed;
    final tap = _travel <= _slop;
    _clear();
    confirmed ? onEnd(event, tap: tap) : onGiveUp();
  }

  void _giveUp(int pointer) {
    if (pointer != _pointer) return;
    _clear();
    onGiveUp();
  }

  /// The system cancelled the pointer: wait [leaveWait] before deciding.
  void _cancelled(int pointer) {
    if (pointer != _pointer) return;
    _waiting = (confirmed: _confirmed, tap: _travel <= _slop, last: _last!);
    _clear();
    _waitTimer = Timer(leaveWait, () => _finishWaiting(left: false));
    onSuspended?.call();
  }

  void _finishWaiting({required bool left}) {
    final w = _waiting;
    if (w == null) return;
    _waiting = null;
    _waitTimer?.cancel();
    _waitTimer = null;
    if (!left) {
      onGiveUp();
      return;
    }
    if (!w.confirmed) onConfirmed?.call();
    onEnd(_upAt(w.last), tap: w.tap);
  }

  /// Ends the stroke with a pointer up made from its latest event. A pending stroke is confirmed.
  void _endLeft(int pointer) {
    final last = _last;
    if (pointer != _pointer || last == null) return;
    if (!_confirmed) {
      _confirmed = true;
      onConfirmed?.call();
    }
    _end(_upAt(last));
  }

  static PointerUpEvent _upAt(PointerEvent e) => PointerUpEvent(
    viewId: e.viewId,
    timeStamp: e.timeStamp,
    pointer: e.pointer,
    kind: e.kind,
    device: e.device,
    position: e.position,
    pressure: e.pressure,
    pressureMin: e.pressureMin,
    pressureMax: e.pressureMax,
    distance: e.distance,
    distanceMax: e.distanceMax,
    size: e.size,
    radiusMajor: e.radiusMajor,
    radiusMinor: e.radiusMinor,
    radiusMin: e.radiusMin,
    radiusMax: e.radiusMax,
    orientation: e.orientation,
    tilt: e.tilt,
    embedderId: e.embedderId,
  ).transformed(e.transform);

  /// Ends a running or waiting stroke with the points it has ([onEnd]) because the app is leaving.
  /// Later events of the pointer are ignored.
  void leave() {
    final p = _pointer, hook = _leave;
    if (p != null && hook != null) {
      hook(p);
    } else {
      _finishWaiting(left: true);
    }
  }

  /// Call for every pointer down of any kind: a cancelled stroke that is still waiting is given up.
  void downSeen() => _finishWaiting(left: false);

  /// The recognizer is disposed. No callback: the tree is locked, and the owner cleans up in its
  /// own dispose.
  void _forget(int pointer) {
    if (pointer == _pointer) _clear();
  }

  /// The widget is unmounted: a waiting stroke gets no more callbacks.
  void dispose() {
    _waiting = null;
    _waitTimer?.cancel();
    _waitTimer = null;
  }

  void _clear() {
    _pointer = null;
    _confirmed = false;
    _last = null;
    _release = null;
    _absorb = null;
    _leave = null;
  }

  /// Gives up a pending stroke and takes its pointer out of the arena.
  ///
  /// For a second finger: the viewer then gets both and zooms. A confirmed stroke is not affected.
  void dropPending() {
    final p = _pointer, release = _release;
    if (p == null || _confirmed) return;
    if (release != null) {
      release(p);
    } else {
      _giveUp(p);
    }
  }

  /// Gives up a pending stroke but keeps its pointer, so the viewer never gets it.
  ///
  /// For a palm that was down before the pen. Releasing the palm as in [dropPending] breaks the
  /// viewer's scale recognizer: with one of its two pointers accepted and the other rejected, its
  /// next update has scale 0, which asserts in debug builds and shrinks the picture to the minimum
  /// in release builds (Flutter 3.44.1).
  void absorbPending() {
    final p = _pointer, absorb = _absorb;
    if (p == null || _confirmed) return;
    if (absorb != null) {
      absorb(p);
    } else {
      _giveUp(p);
    }
  }
}

/// Decides whether a finger or mouse gesture is a stroke.
///
/// Confirmed when the path of the first pointer exceeds the drag threshold ([computePanSlop]) or
/// when it lifts before that, a tap. A second finger before confirmation gives the stroke up and
/// leaves both to the viewer. Pointers after confirmation are swallowed.
///
/// Always set [gestureSettings] (`MediaQuery.maybeGestureSettingsOf`): the viewer uses the device
/// threshold on Android, and with the larger default here it would win every stroke. At equal
/// thresholds this one is not later, because it measures the path and the viewer the net distance,
/// and it receives events first.
class StrokeOwnershipRecognizer extends OneSequenceGestureRecognizer {
  StrokeOwnershipRecognizer({
    required this.ownership,
    super.debugOwner,
    super.supportedDevices = const {PointerDeviceKind.touch, PointerDeviceKind.mouse, PointerDeviceKind.unknown},
  }) : super(allowedButtonsFilter: _primaryOnly);

  /// Only the left mouse button. The `buttons` of a touch equal [kPrimaryButton].
  static bool _primaryOnly(int buttons) => buttons == kPrimaryButton;

  final StrokeOwnership ownership;

  /// Whether new touch pointers are accepted. Off in stylus mode, where fingers belong to the
  /// viewer.
  ///
  /// Unknown kinds count as touch. The mouse and a stroke already running are not affected.
  bool touchEnabled = true;

  /// Pointer of the stroke started by this recognizer, not by the one for pens.
  int? _mine;
  Offset _last = Offset.zero;
  bool _disposing = false;

  @override
  bool isPointerAllowed(PointerDownEvent event) {
    // With a stroke running, every later pointer must come here: it is swallowed after
    // confirmation, and before it both are left to the viewer.
    if (!touchEnabled && !ownership.isActive && event.kind != PointerDeviceKind.mouse) return false;
    return super.isPointerAllowed(event);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (!ownership.isActive) {
      super.addAllowedPointer(event);
      _mine = event.pointer;
      _last = event.position;
      ownership._begin(
        event,
        slop: computePanSlop(event.kind, gestureSettings),
        release: _releasePending,
        absorb: _absorbPending,
        leave: _left,
      );
    } else if (ownership.isConfirmed) {
      // A stroke is running: win this pointer and ignore it, so the viewer is rejected.
      super.addAllowedPointer(event);
      resolvePointer(event.pointer, GestureDisposition.accepted);
    } else {
      // A second pointer before confirmation: give the stroke up and keep this one out of the
      // arena.
      ownership.dropPending();
    }
  }

  /// Leaves the arena of the pending stroke. [rejectGesture] then reports that it was given up.
  void _releasePending(int pointer) {
    if (pointer != _mine) return;
    resolvePointer(pointer, GestureDisposition.rejected);
    // Without an entry in the arena (not expected) rejectGesture does not come, so clean up here.
    if (_mine == pointer) {
      _mine = null;
      stopTrackingPointer(pointer);
      ownership._giveUp(pointer);
    }
  }

  /// Gives up the pending stroke and keeps its pointer, whose events are swallowed from now on.
  void _absorbPending(int pointer) {
    if (pointer != _mine) return;
    _mine = null;
    ownership._giveUp(pointer);
    resolvePointer(pointer, GestureDisposition.accepted);
  }

  /// The app is leaving: like a lift. A pending stroke is confirmed, then the pointer is no longer
  /// tracked.
  void _left(int pointer) {
    if (pointer != _mine) return;
    if (!ownership.isConfirmed) resolvePointer(pointer, GestureDisposition.accepted);
    _mine = null;
    stopTrackingPointer(pointer);
    ownership._endLeft(pointer);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _mine) {
      // Swallowed pointer: forget it when it lifts.
      if (event is PointerUpEvent || event is PointerCancelEvent) stopTrackingPointer(event.pointer);
      return;
    }
    if (event is PointerMoveEvent) {
      final d = (event.position - _last).distance;
      _last = event.position;
      ownership._moved(event, d);
      if (!ownership.isConfirmed && ownership._travel > ownership._slop) {
        resolvePointer(event.pointer, GestureDisposition.accepted);
      }
    } else if (event is PointerUpEvent) {
      // Lifted below the threshold: a tap is a stroke too.
      if (!ownership.isConfirmed) resolvePointer(event.pointer, GestureDisposition.accepted);
      _mine = null;
      stopTrackingPointer(event.pointer);
      ownership._end(event);
    } else if (event is PointerCancelEvent) {
      // The cancel may come before the lifecycle change: wait before deciding (see
      // [StrokeOwnership.leaveWait]).
      _mine = null;
      stopTrackingPointer(event.pointer);
      resolvePointer(event.pointer, GestureDisposition.rejected);
      ownership._cancelled(event.pointer);
    }
  }

  @override
  void acceptGesture(int pointer) {
    if (pointer == _mine) ownership._confirm(pointer);
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer != _mine) return;
    _mine = null;
    stopTrackingPointer(pointer);
    _disposing ? ownership._forget(pointer) : ownership._giveUp(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  void dispose() {
    _disposing = true;
    final p = _mine;
    super.dispose();
    if (p != null) ownership._forget(p);
    _mine = null;
  }

  @override
  String get debugDescription => 'strokeOwnership';
}

/// Accepts a pen at pointer down, without a threshold.
///
/// A palm stroke that is still pending is given up and its pointer swallowed
/// ([StrokeOwnership.absorbPending]). While a confirmed stroke is running, the pen is swallowed.
class ImmediateStrokeRecognizer extends OneSequenceGestureRecognizer {
  ImmediateStrokeRecognizer({
    required this.ownership,
    super.debugOwner,
    super.supportedDevices = const {PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus},
  });

  final StrokeOwnership ownership;

  int? _mine;
  Offset _last = Offset.zero;
  bool _disposing = false;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    ownership.absorbPending();
    super.addAllowedPointer(event);
    if (ownership.isActive) {
      // Another pointer has a confirmed stroke: swallow this one.
      resolvePointer(event.pointer, GestureDisposition.accepted);
      return;
    }
    _mine = event.pointer;
    _last = event.position;
    ownership._begin(event, slop: computePanSlop(event.kind, gestureSettings), leave: _left);
    // The arena is still open: this recognizer becomes the eager winner, and acceptGesture follows
    // when it closes.
    resolve(GestureDisposition.accepted);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _mine) {
      if (event is PointerUpEvent || event is PointerCancelEvent) stopTrackingPointer(event.pointer);
      return;
    }
    if (event is PointerMoveEvent) {
      ownership._moved(event, (event.position - _last).distance);
      _last = event.position;
    } else if (event is PointerUpEvent) {
      _mine = null;
      stopTrackingPointer(event.pointer);
      ownership._end(event);
    } else if (event is PointerCancelEvent) {
      _mine = null;
      stopTrackingPointer(event.pointer);
      ownership._cancelled(event.pointer);
    }
  }

  /// The app is leaving: end with the points there are and stop tracking the pointer.
  void _left(int pointer) {
    if (pointer != _mine) return;
    _mine = null;
    stopTrackingPointer(pointer);
    ownership._endLeft(pointer);
  }

  @override
  void acceptGesture(int pointer) {
    if (pointer == _mine) ownership._confirm(pointer);
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer != _mine) return;
    _mine = null;
    stopTrackingPointer(pointer);
    _disposing ? ownership._forget(pointer) : ownership._giveUp(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  void dispose() {
    _disposing = true;
    final p = _mine;
    super.dispose();
    if (p != null) ownership._forget(p);
    _mine = null;
  }

  @override
  String get debugDescription => 'immediateStroke';
}

/// Input area of a brush: a [Listener] for the points and a [RawGestureDetector] for the ownership.
///
/// Events are in local coordinates of this widget. For the order of callbacks see
/// [StrokeOwnership]. No callback comes when the widget is unmounted during a stroke, because the
/// tree is locked: the owner cleans up in its own `dispose`. When the app leaves, a running stroke
/// ends ([onEnd]) at its last point.
class StrokeInputRegion extends StatefulWidget {
  const StrokeInputRegion({
    super.key,
    required this.child,
    required this.onStart,
    required this.onPoint,
    this.onConfirmed,
    required this.onEnd,
    required this.onGiveUp,
    this.onSuspended,
    this.penOnly = false,
    this.behavior = HitTestBehavior.translucent,
  });

  final Widget child;

  /// Pointer down: a pending stroke starts, and this is its first point.
  final void Function(PointerDownEvent event) onStart;

  /// Every later move of the pointer, also while the stroke is pending.
  final void Function(PointerMoveEvent event) onPoint;

  /// The stroke is confirmed.
  final VoidCallback? onConfirmed;

  /// A confirmed stroke was lifted. [tap] means that its path stayed below the drag threshold. The
  /// event is not a new point.
  final void Function(PointerUpEvent event, {required bool tap}) onEnd;

  /// The stroke was given up: remove what is shown and commit nothing.
  final VoidCallback onGiveUp;

  /// The pointer was cancelled and the app may be leaving ([StrokeOwnership.leaveWait]).
  ///
  /// [onEnd] or [onGiveUp] follows. Do not commit if the widget is unmounted meanwhile.
  final VoidCallback? onSuspended;

  /// Stylus mode: fingers go straight to the viewer, pens and mice paint.
  ///
  /// Affects only pointers that go down later; a running stroke is finished.
  final bool penOnly;

  final HitTestBehavior behavior;

  @override
  State<StrokeInputRegion> createState() => _StrokeInputRegionState();
}

class _StrokeInputRegionState extends State<StrokeInputRegion> with WidgetsBindingObserver {
  late final StrokeOwnership _ownership = StrokeOwnership(
    onStart: (e) => widget.onStart(e),
    onConfirmed: () => widget.onConfirmed?.call(),
    onEnd: (e, {required tap}) => widget.onEnd(e, tap: tap),
    onGiveUp: () => widget.onGiveUp(),
    onSuspended: () => widget.onSuspended?.call(),
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ownership.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _ownership.leave();
  }

  @override
  Widget build(BuildContext context) {
    final settings = MediaQuery.maybeGestureSettingsOf(context);
    return RawGestureDetector(
      behavior: widget.behavior,
      gestures: <Type, GestureRecognizerFactory>{
        ImmediateStrokeRecognizer: GestureRecognizerFactoryWithHandlers<ImmediateStrokeRecognizer>(
          () => ImmediateStrokeRecognizer(ownership: _ownership, debugOwner: this),
          (r) => r.gestureSettings = settings,
        ),
        // Both recognizers are always present, and penOnly only keeps fingers out. Replacing them
        // would dispose a running stroke during build.
        StrokeOwnershipRecognizer: GestureRecognizerFactoryWithHandlers<StrokeOwnershipRecognizer>(
          () => StrokeOwnershipRecognizer(ownership: _ownership, debugOwner: this),
          (r) => r
            ..gestureSettings = settings
            ..touchEnabled = !widget.penOnly,
        ),
      },
      // The Listener is the inner one, so it gets a move before the recognizers do: the point is
      // already passed on when the move confirms the stroke.
      child: Listener(
        behavior: HitTestBehavior.translucent,
        // Before the recognizers: a cancelled stroke that still waits is given up before a new one
        // starts.
        onPointerDown: (_) => _ownership.downSeen(),
        onPointerMove: (e) {
          if (_ownership.owns(e.pointer)) widget.onPoint(e);
        },
        child: widget.child,
      ),
    );
  }
}
