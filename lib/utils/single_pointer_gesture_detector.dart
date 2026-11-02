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

  @override
  State<SinglePointerGestureDetector> createState() =>
      _SinglePointerGestureDetectorState();
}

class _SinglePointerGestureDetectorState
    extends State<SinglePointerGestureDetector> {
  int _count = 0;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        if (!mounted) return;
        if (_count == 1) widget.onPanCancel?.call();
        setState(() => _count++);
      },
      onPointerUp: (_) {
        if (!mounted) return;
        if (_count > 0) setState(() => _count--);
      },
      onPointerCancel: (_) {
        if (!mounted) return;
        if (_count > 0) setState(() => _count--);
      },
      child: _count >= 2
          ? IgnorePointer(child: widget.child)
          : GestureDetector(
              behavior: widget.behavior,
              dragStartBehavior: widget.dragStartBehavior,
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
