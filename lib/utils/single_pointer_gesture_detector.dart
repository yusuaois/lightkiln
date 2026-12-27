import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Works like GestureDetector with one finger. With two it is replaced by IgnorePointer, so that
/// the ScaleGestureRecognizer of the InteractiveViewer around it wins the arena for a pinch.
///
/// [onTapDown] comes only after the press timeout of 100 ms or on release. When the finger passes
/// the drag threshold before, the drag wins and [onTapDown] never comes, so [onPanStart] must not
/// depend on it. To paint from the touch point, use [DragStartBehavior.down]: [onPanStart] then
/// gives that point, followed at once by [onPanUpdate] with the current one.
class SinglePointerGestureDetector extends StatefulWidget {
  const SinglePointerGestureDetector({
    super.key,
    required this.child,
    this.onTapDown,
    this.onTapUp,
    this.onPanStart,
    this.onPanUpdate,
    this.onPanEnd,
    this.onPanCancel,
    this.behavior = HitTestBehavior.translucent,
    this.dragStartBehavior = DragStartBehavior.start,
    this.supportedDevices,
  });

  final Widget child;
  final GestureTapDownCallback? onTapDown;
  final GestureTapUpCallback? onTapUp;
  final GestureDragStartCallback? onPanStart;
  final GestureDragUpdateCallback? onPanUpdate;
  final GestureDragEndCallback? onPanEnd;
  final VoidCallback? onPanCancel;
  final HitTestBehavior behavior;
  final DragStartBehavior dragStartBehavior;

  /// Pointer kinds that count, null for all. Others neither enter the arena nor count as fingers,
  /// and reach the widgets around.
  final Set<PointerDeviceKind>? supportedDevices;

  @override
  State<SinglePointerGestureDetector> createState() =>
      _SinglePointerGestureDetectorState();
}

class _SinglePointerGestureDetectorState
    extends State<SinglePointerGestureDetector> {
  /// Pointers that are down and counted when they went down. Kept by pointer, so that the release
  /// matches even if [SinglePointerGestureDetector.supportedDevices] changed meanwhile.
  final _down = <int>{};

  bool _counts(PointerEvent e) => widget.supportedDevices?.contains(e.kind) ?? true;

  void _released(PointerEvent e) {
    if (!mounted) return;
    if (_down.remove(e.pointer)) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        if (!mounted || !_counts(e)) return;
        if (_down.length == 1) widget.onPanCancel?.call();
        setState(() => _down.add(e.pointer));
      },
      onPointerUp: _released,
      onPointerCancel: _released,
      child: _down.length >= 2
          ? IgnorePointer(child: widget.child)
          : GestureDetector(
              behavior: widget.behavior,
              dragStartBehavior: widget.dragStartBehavior,
              supportedDevices: widget.supportedDevices,
              onTapDown: widget.onTapDown,
              onTapUp: widget.onTapUp,
              onPanStart: widget.onPanStart,
              onPanUpdate: widget.onPanUpdate,
              onPanEnd: widget.onPanEnd,
              onPanCancel: widget.onPanCancel,
              child: widget.child,
            ),
    );
  }
}
