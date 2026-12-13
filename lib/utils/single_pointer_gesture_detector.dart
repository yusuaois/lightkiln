import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// 单指时等价于普通 GestureDetector；
/// 双指时替换为 IgnorePointer，使父级 InteractiveViewer 的
/// ScaleGestureRecognizer 无竞争地赢得 arena 以接管捏合缩放
///
/// 注意 [onTapDown] 要等 100 ms 按压超时（或抬起）才触发：触摸落下后 100 ms 内就
/// 移动超过拖动阈值时，拖动先赢，[onTapDown] 根本不会触发。[onPanStart] 不能依赖
/// [onTapDown] 留下的状态；画笔要从落点开始画时用 [DragStartBehavior.down]，
/// [onPanStart] 给出的就是落点（之后立即补一次 [onPanUpdate] 到当前位置）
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

  /// 只响应这些种类的指针（null：都响应）。别的种类不进这里的竞技场、也不算进「几根手指」，外层照常拿到
  final Set<PointerDeviceKind>? supportedDevices;

  @override
  State<SinglePointerGestureDetector> createState() =>
      _SinglePointerGestureDetectorState();
}

class _SinglePointerGestureDetectorState
    extends State<SinglePointerGestureDetector> {
  /// 按着的、落下时算数的指针。按指针记：[SinglePointerGestureDetector.supportedDevices] 在它按着的时候变了，
  /// 抬起时照样对得上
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
