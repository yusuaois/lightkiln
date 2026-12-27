import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// Whether Alt + right-button drag is available. Not on Android, where the system often treats the
/// right button as back.
bool get brushDragSupported => defaultTargetPlatform != TargetPlatform.android;

/// Alt + right-button drag: left and right change the size of the active brush, up and down its
/// hardness (softer upwards). Wraps the input region of the brush overlay.
///
/// The size follows the mouse: one logical pixel changes the radius on screen by one, whatever the
/// zoom. The direction in which the drag first covers [kSlop] decides what changes, counted from
/// there. Alt matters only on press.
///
/// This is no edit: it does not enter the history or count as a slider drag. It ends on release,
/// when the right button is no longer reported, when the pointer is cancelled (dragged out of the
/// window), when the app loses focus or the tool changes, and keeps the value reached.
class BrushResizeRegion extends ConsumerStatefulWidget {
  /// Display width of the photo at fit, which the radius is relative to.
  final double displayWidth;

  /// Pressed: the cursor stays here (local coordinates) until [onEnd].
  final ValueChanged<Offset> onStart;

  /// Ended: the current position of the pointer in local coordinates, null when it is not over this
  /// widget. Not called when unmounted during a drag.
  final ValueChanged<Offset?> onEnd;

  final Widget child;

  const BrushResizeRegion({
    super.key,
    required this.displayWidth,
    required this.onStart,
    required this.onEnd,
    required this.child,
  });

  static const double kSlop = 8;

  /// Vertical distance in logical pixels that changes the hardness by 1%.
  static const double kHardnessStep = 2;

  @override
  ConsumerState<BrushResizeRegion> createState() => _BrushResizeRegionState();
}

class _BrushResizeRegionState extends ConsumerState<BrushResizeRegion> with WidgetsBindingObserver {
  _BrushDragRecognizer? _recognizer;

  /// Point of the press (screen coordinates), and size and hardness at that time.
  Offset _from = Offset.zero;
  double _radius = 0, _hardness = 0;

  /// Whether the drag changes the size. Null until it has covered [BrushResizeRegion.kSlop].
  bool? _resizes;

  /// On which side the threshold was reached.
  double _slop = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _recognizer?.stop();
  }

  bool _accepts() =>
      brushDragSupported &&
      ref.read(altHeldProvider) &&
      !ref.read(renderSchedulerProvider).interacting &&
      ref.read(activeBrushProvider).current != null;

  void _start(PointerDownEvent e) {
    final brush = ref.read(activeBrushProvider).current!;
    _from = e.position;
    _radius = brush.radius;
    _hardness = brush.hardness;
    _resizes = null;
    widget.onStart(e.localPosition);
  }

  void _move(PointerMoveEvent e) {
    final brush = ref.read(activeBrushProvider).current;
    if (brush == null) return;
    final d = e.position - _from;
    if (_resizes == null) {
      final sideways = d.dx.abs() >= d.dy.abs(), along = sideways ? d.dx : d.dy;
      if (along.abs() < BrushResizeRegion.kSlop) return;
      _resizes = sideways;
      _slop = BrushResizeRegion.kSlop * along.sign;
    }
    final hud = ref.read(brushHudProvider.notifier);
    if (_resizes!) {
      brush.setRadius((_radius + (d.dx - _slop) / widget.displayWidth).clamp(brush.radiusMin, brush.radiusMax));
      hud.size();
    } else {
      brush.setHardness((_hardness + (d.dy - _slop) / BrushResizeRegion.kHardnessStep / 100).clamp(0.0, 1.0));
      hud.hardness();
    }
  }

  void _end(PointerEvent? last) => widget.onEnd(last != null && _isOver(last) ? last.localPosition : null);

  /// Whether the pointer is over this widget now: not outside it, and not covered by another
  /// widget.
  bool _isOver(PointerEvent e) {
    final box = context.findRenderObject();
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, e.position, e.viewId);
    return result.path.any((entry) => entry.target == box);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(developToolProvider, (_, _) => _recognizer?.stop());
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        _BrushDragRecognizer: GestureRecognizerFactoryWithHandlers<_BrushDragRecognizer>(
          () => _recognizer = _BrushDragRecognizer(debugOwner: this),
          (r) => r
            ..accepts = _accepts
            ..onStart = _start
            ..onMove = _move
            ..onEnd = _end,
        ),
      },
      child: widget.child,
    );
  }
}

/// Recognizes a drag with the right mouse button and wins the arena on press: the recognizers that
/// pan and zoom the picture accept any button, so it would move too.
class _BrushDragRecognizer extends OneSequenceGestureRecognizer {
  _BrushDragRecognizer({super.debugOwner})
    : super(
        supportedDevices: const {PointerDeviceKind.mouse},
        allowedButtonsFilter: (buttons) => buttons == kSecondaryMouseButton,
      );

  late bool Function() accepts;
  late void Function(PointerDownEvent) onStart;
  late void Function(PointerMoveEvent) onMove;

  /// Called with the last event, or null when not ended by an event ([stop]).
  late void Function(PointerEvent?) onEnd;

  int? _pointer;

  @override
  bool isPointerAllowed(PointerDownEvent event) => _pointer == null && super.isPointerAllowed(event) && accepts();

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    _pointer = event.pointer;
    resolve(GestureDisposition.accepted);
    onStart(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent && event.buttons & kSecondaryMouseButton != 0) {
      onMove(event);
    } else if (event is PointerMoveEvent || event is PointerUpEvent) {
      _finish(event);
    } else if (event is PointerCancelEvent) {
      _finish(null);
    }
  }

  /// Ends before the release. Later events of this pointer are ignored.
  void stop() => _finish(null);

  void _finish(PointerEvent? last) {
    final pointer = _pointer;
    if (pointer == null) return;
    _pointer = null;
    stopTrackingPointer(pointer);
    onEnd(last);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'brushDrag';
}
