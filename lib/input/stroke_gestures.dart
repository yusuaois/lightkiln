import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// 一笔归谁（阶段 7a，`docs/plan/spikes/S7.md`）。
///
/// 画笔的 overlay 在 `InteractiveViewer`（平移、缩放）里面。原来用 `GestureDetector` 的拖动回调：触摸要走过
/// 拖动阈值才开始，之前的点丢掉、接受时一下跳过去（每一笔的开头是一段直线，落笔后约 100 ms 才出第一帧）；
/// 拿不到压力和事件的时间戳；第二根手指落下时把已经画的半笔提交。
///
/// 现在点和归属分开：
/// - **点**从指针落下那一刻起逐个事件交出去（[StrokeInputRegion.onStart] 是落点，之后每个移动事件一次
///   [StrokeInputRegion.onPoint]），不等任何阈值；
/// - **归属**由竞技场里的两个识别器定：手写笔落下即接受（[ImmediateStrokeRecognizer]）；手指、鼠标的
///   路程过了拖动阈值、或者没过阈值就抬起（点一下）才认定（[StrokeOwnershipRecognizer]）。认定之前第二根
///   手指落下 → 放弃这一笔（[StrokeInputRegion.onGiveUp]），外层拿到两根手指去缩放；认定之后落下的指针吃掉，
///   这一笔照常继续。
///
/// 没认定的那一小段照常实时显示，放弃时由调用方撤掉。
///
/// **离开应用**（应用失去焦点、进后台：生命周期不再是 resumed）时正在画的一笔按已有的点结束，和抬起一样（没认定的这时
/// 认定）；之后这个指针的事件都不算，直到下一次落下。指针被系统取消时先不作数也不提交：离开应用时取消可能比生命周期的
/// 变化先到，等 [StrokeOwnership.leaveWait]，等到离开就按已有的点结束，没等到、或者这期间又有指针落下就放弃。

/// 触控笔模式下画面上的画笔 overlay 响应的指针种类：笔和鼠标。手指留给预览区平移、缩放、双击复位
const Set<PointerDeviceKind> kStylusModeOverlayDevices = {
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.mouse,
};

/// 一次只有一笔：两个识别器共用的状态（哪个指针在画、认定了没有）和对外的回调。
///
/// 回调的次序：[onStart] →（[onPoint]…）→ [onConfirmed] →（[onPoint]…）→ [onEnd]；或者在 [onConfirmed] 之前、
/// 之后的任何时候以 [onGiveUp] 结束（之前：第二根手指落下、被别的识别器拿走；任何时候：指针被系统取消、等了
/// [leaveWait] 没有离开应用）。指针被系统取消时先 [onSuspended]，之后以 [onEnd]（离开应用）或 [onGiveUp] 结束
final class StrokeOwnership {
  StrokeOwnership({
    required this.onStart,
    this.onConfirmed,
    required this.onEnd,
    required this.onGiveUp,
    this.onSuspended,
  });

  /// 指针被系统取消之后最多等多久看是不是离开应用
  static Duration leaveWait = const Duration(milliseconds: 150);

  /// 指针落下：一笔开始（还没认定）。`event.localPosition` 是识别器所在控件的本地坐标
  void Function(PointerDownEvent event) onStart;

  /// 认定：这一笔归我们了（外层不会再拿到这个指针）
  VoidCallback? onConfirmed;

  /// 认定过的一笔抬起。[tap]：从落下到抬起的路程没有超过拖动阈值（点一下）
  void Function(PointerUpEvent event, {required bool tap}) onEnd;

  /// 这一笔不作数：调用方撤掉已经显示的部分，不提交
  VoidCallback onGiveUp;

  /// 指针被系统取消，在等是不是离开应用：之后以 [onEnd] 或 [onGiveUp] 结束；这期间控件被卸载的话不该提交
  VoidCallback? onSuspended;

  int? _pointer;
  bool _confirmed = false;
  double _travel = 0;
  double _slop = 0;

  /// 这个指针最近的事件（落下或移动，识别器所在控件的坐标）：离开应用时按它补一个抬起
  PointerEvent? _last;

  /// 待定的一笔由开始它的识别器让路（见 [dropPending]、[absorbPending]）
  void Function(int pointer)? _release;
  void Function(int pointer)? _absorb;

  /// 离开应用时由开始它的识别器收尾（见 [leave]）
  void Function(int pointer)? _leave;

  /// 被取消、在等是不是离开应用的那一笔
  ({bool confirmed, bool tap, PointerEvent last})? _waiting;
  Timer? _waitTimer;

  /// 正在画的指针（待定或已认定）；没有时为 null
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

  /// 指针被系统取消：先不作数也不提交，等 [leaveWait] 看是不是离开应用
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

  /// 识别器离开应用时收尾之后：按最近的事件补一个抬起结束这一笔（和抬起一样：没认定的这时认定）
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

  /// 离开应用（应用失去焦点、进后台）：正在画的一笔、被取消之后还在等的一笔按已有的点结束（[onEnd]）；之后这个
  /// 指针的事件都不算
  void leave() {
    final p = _pointer, hook = _leave;
    if (p != null && hook != null) {
      hook(p);
    } else {
      _finishWaiting(left: true);
    }
  }

  /// 有指针落下（任何种类，进不进竞技场都算）：被取消之后还在等的那一笔作废
  void downSeen() => _finishWaiting(left: false);

  /// 识别器被销毁（控件卸载）：不再回调——这时控件树锁着，调用方在自己的 dispose 里收尾
  void _forget(int pointer) {
    if (pointer == _pointer) _clear();
  }

  /// 控件卸载：还在等的那一笔不再回调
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

  /// 还没认定的一笔放弃，**它的指针退出竞技场**（留给外层）：第二根手指落下时用，外层拿到两根手指去缩放。
  /// 已经认定的不动
  void dropPending() {
    final p = _pointer, release = _release;
    if (p == null || _confirmed) return;
    if (release != null) {
      release(p);
    } else {
      _giveUp(p);
    }
  }

  /// 还没认定的一笔放弃，**它的指针仍然归我们**（吃掉，外层收不到）：手写笔落下时手掌的那一笔。
  ///
  /// 不能像 [dropPending] 那样把手掌的指针让给外层：外层的缩放识别器这时刚把笔的指针也加进去、马上又被拒绝，
  /// 它的状态机不处理「两个指针里一个被接受、一个被拒绝」，下一次更新给出的缩放比例是 0——`InteractiveViewer`
  /// 在调试构建里断言失败，在正式构建里画面一下缩到最小（Flutter 3.44.1，`scale.dart` 的 `rejectGesture` 不重算跨度）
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

/// 手指、鼠标：这是不是一笔。
///
/// 第一根手指的**路程**超过拖动阈值（[computePanSlop]，带设备的手势设置）才认定；没超过就抬起也认定（点一下）。
/// 认定之前第二根手指落下 → 放弃，这两个指针都留给外层（缩放）。认定之后落下的指针吃掉（外层收不到）。
///
/// 一定要设 [gestureSettings]（`MediaQuery.maybeGestureSettingsOf`）：Android 上外层的 `InteractiveViewer` 用的是
/// 设备的阈值（2 × 系统的 touch slop，通常 16 逻辑像素），不设的话这里是默认的 36，外层先赢（S7 在平板上就是这样）。
/// 外层按净位移算、这里按路程算，阈值相同时这里不晚于外层；同一个事件上两边都到了的话，里层先收到事件
class StrokeOwnershipRecognizer extends OneSequenceGestureRecognizer {
  StrokeOwnershipRecognizer({
    required this.ownership,
    super.debugOwner,
    super.supportedDevices = const {PointerDeviceKind.touch, PointerDeviceKind.mouse, PointerDeviceKind.unknown},
  }) : super(allowedButtonsFilter: _primaryOnly);

  /// 鼠标只认左键；触摸的 `buttons` 就是 [kPrimaryButton]
  static bool _primaryOnly(int buttons) => buttons == kPrimaryButton;

  final StrokeOwnership ownership;

  /// 关掉之后不再接受新的触摸指针（触控笔模式：手指不画，留给外层平移、缩放；种类不明的按触摸算）。鼠标照常。
  /// 已经在画的一笔照常画完
  bool touchEnabled = true;

  /// 这一笔是不是本识别器开始的（另一个是手写笔的识别器）
  int? _mine;
  Offset _last = Offset.zero;
  bool _disposing = false;

  @override
  bool isPointerAllowed(PointerDownEvent event) {
    // 已经有一笔时，后来的指针不管开关都要过来：认定了就吃掉，没认定就一起让给外层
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
      // 已经在画：这个指针归我们（什么都不做），外层收到 reject
      super.addAllowedPointer(event);
      resolvePointer(event.pointer, GestureDisposition.accepted);
    } else {
      // 还没认定就来了第二根：放弃这一笔；这一根不进竞技场，外层拿到两根
      ownership.dropPending();
    }
  }

  /// 待定的那一笔让路：退出它的竞技场（[rejectGesture] 里通知放弃）
  void _releasePending(int pointer) {
    if (pointer != _mine) return;
    resolvePointer(pointer, GestureDisposition.rejected);
    // 竞技场里已经没有我们的条目时（正常不会）rejectGesture 不会来：自己收尾
    if (_mine == pointer) {
      _mine = null;
      stopTrackingPointer(pointer);
      ownership._giveUp(pointer);
    }
  }

  /// 待定的那一笔放弃，指针留在我们手里：之后它的事件按「被吃掉的指针」处理
  void _absorbPending(int pointer) {
    if (pointer != _mine) return;
    _mine = null;
    ownership._giveUp(pointer);
    resolvePointer(pointer, GestureDisposition.accepted);
  }

  /// 离开应用：和抬起一样（待定的这时认定，外层收到 reject），然后不再看这个指针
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
      // 被吃掉的指针：抬起就不管了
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
      // 没过阈值就抬起：点一下，也是一笔
      if (!ownership.isConfirmed) resolvePointer(event.pointer, GestureDisposition.accepted);
      _mine = null;
      stopTrackingPointer(event.pointer);
      ownership._end(event);
    } else if (event is PointerCancelEvent) {
      // 系统取消：离开应用时可能比生命周期的变化先到，先等一下再定（见 [StrokeOwnership.leaveWait]）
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

/// 手写笔：落下即接受，没有阈值（笔没有「缩放还是画」的歧义）。
///
/// 笔落下时手掌的那一笔还没认定（手掌先落、没怎么动）就让它放弃、手掌的指针吃掉（[StrokeOwnership.absorbPending]）；
/// 已经认定的一笔在画时，笔的指针被吃掉（一次只有一笔。手掌先落并且已经画出东西的情况由触控笔模式处理，7e）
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
      // 别的指针已经认定在画：吃掉
      resolvePointer(event.pointer, GestureDisposition.accepted);
      return;
    }
    _mine = event.pointer;
    _last = event.position;
    ownership._begin(event, slop: computePanSlop(event.kind, gestureSettings), leave: _left);
    // 竞技场还开着：记成抢先的赢家，这个事件派发完、竞技场关上时 acceptGesture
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

  /// 离开应用：按已有的点结束，不再看这个指针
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

/// 画笔的输入区域：一个 [Listener]（给点，从落下那一刻起）+ 一个 [RawGestureDetector]（两个识别器定归属）。
///
/// 回调里的事件都已经换到这个控件的本地坐标（`event.localPosition`）。次序见 [StrokeOwnership]。
/// 控件在一笔中途被卸载时**不回调**：调用方在自己的 `dispose` 里收尾（那时控件树锁着，不能 setState）。
/// 应用离开（生命周期不再是 resumed）时正在画的一笔按已有的点结束（[onEnd]，补的抬起在最后一个点上）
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

  /// 指针落下：一笔开始（待定）。落点是这一笔的第一个点
  final void Function(PointerDownEvent event) onStart;

  /// 之后这个指针的每个移动事件（待定时也来）
  final void Function(PointerMoveEvent event) onPoint;

  /// 认定：这一笔归我们
  final VoidCallback? onConfirmed;

  /// 认定过的一笔抬起（[tap]：路程没有超过拖动阈值）。抬起的事件不是一个新的点
  final void Function(PointerUpEvent event, {required bool tap}) onEnd;

  /// 放弃：撤掉已经显示的部分，不提交
  final VoidCallback onGiveUp;

  /// 指针被系统取消，在等是不是离开应用（[StrokeOwnership.leaveWait]）：之后以 [onEnd] 或 [onGiveUp] 结束，
  /// 这期间控件被卸载的话不提交
  final VoidCallback? onSuspended;

  /// 触控笔模式：手指（触摸）不进这里的竞技场，外层马上拿到（平移、缩放、双击复位）；笔落下即画，鼠标照常。
  /// 只对之后落下的指针起作用，已经在画的一笔照常画完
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
        // 两个识别器一直都在（penOnly 只是不让手指进来）：换掉识别器会在 build 途中销毁正在画的一笔
        StrokeOwnershipRecognizer: GestureRecognizerFactoryWithHandlers<StrokeOwnershipRecognizer>(
          () => StrokeOwnershipRecognizer(ownership: _ownership, debugOwner: this),
          (r) => r
            ..gestureSettings = settings
            ..touchEnabled = !widget.penOnly,
        ),
      },
      // Listener 在里面：命中测试的路径上它排在识别器的路由之前，这个移动事件的点先交出去，识别器再看
      // 路程够不够认定（认定的那一刻这一个点已经在里面了）
      child: Listener(
        behavior: HitTestBehavior.translucent,
        // 识别器之前：被取消之后还在等的那一笔先作废，新的一笔再开始
        onPointerDown: (_) => _ownership.downSeen(),
        onPointerMove: (e) {
          if (_ownership.owns(e.pointer)) widget.onPoint(e);
        },
        child: widget.child,
      ),
    );
  }
}
