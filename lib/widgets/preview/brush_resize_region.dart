import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// 有没有「按住 Alt 用鼠标右键拖」：安卓上没有，那里的右键常被系统当成返回
bool get brushDragSupported => defaultTargetPlatform != TargetPlatform.android;

/// 按住 Alt 用鼠标右键拖：左右改手里这支画笔的大小，上下改硬度（上软下硬）。包在画笔 overlay 的输入区域外面。
///
/// 大小跟着鼠标走：移动 1 个逻辑像素，圈在屏幕上的半径变 1 个，与缩放无关。先走满 [kSlop] 的方向定这一次改哪一样，
/// 从走满的那一点开始算。Alt 只在按下时看，之后松开也接着。不是一次编辑：不进历史，也不算拖滑块。
/// 松开、右键那一位没了、指针被取消（拖出窗口）、应用离开、换了工具，都结束，留住拖到的值
class BrushResizeRegion extends ConsumerStatefulWidget {
  /// 适应窗口时照片的显示宽（半径是相对它的）
  final double displayWidth;

  /// 按下：光标钉在这里（本地坐标），直到 [onEnd]
  final ValueChanged<Offset> onStart;

  /// 结束：指针现在的位置（本地坐标），不在这上面时为 null。控件在拖动中被卸载时不回调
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

  /// 上下移动这么多逻辑像素，硬度变 1 %
  static const double kHardnessStep = 2;

  @override
  ConsumerState<BrushResizeRegion> createState() => _BrushResizeRegionState();
}

class _BrushResizeRegionState extends ConsumerState<BrushResizeRegion> with WidgetsBindingObserver {
  _BrushDragRecognizer? _recognizer;

  /// 按下的地方（屏幕坐标）和那时的大小、硬度
  Offset _from = Offset.zero;
  double _radius = 0, _hardness = 0;

  /// 改的是大小；还没走满 [BrushResizeRegion.kSlop] 时为 null
  bool? _resizes;

  /// 走满的那一刻在哪一边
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

  /// 指针现在在这上面：在外面松开的不算，被别的控件盖住的也不算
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

/// 鼠标右键的拖动，落下就赢：外面平移、缩放画面的识别器不筛鼠标键，不先赢下来画面会跟着走
class _BrushDragRecognizer extends OneSequenceGestureRecognizer {
  _BrushDragRecognizer({super.debugOwner})
    : super(
        supportedDevices: const {PointerDeviceKind.mouse},
        allowedButtonsFilter: (buttons) => buttons == kSecondaryMouseButton,
      );

  late bool Function() accepts;
  late void Function(PointerDownEvent) onStart;
  late void Function(PointerMoveEvent) onMove;

  /// 最后的事件；不是由事件结束的（[stop]）为 null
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

  /// 不等抬起就结束，之后这个指针的事件都不算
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
