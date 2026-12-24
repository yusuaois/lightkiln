import 'dart:collection';
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

import '../core/document/stroke.dart';
import '../core/geometry/vec.dart';
import 'stroke_smoother.dart';

/// 笔尖离指针不到这么远（显示坐标）时算已经跟上
const double _kCaughtUp = 0.01;

/// 一笔的输入：原始指针事件 → 点（阶段 7a，`docs/plan/spikes/S7.md`）。
///
/// 每个指针事件追加一个点，O(1)：
/// - **位置**：事件在 overlay 里的本地坐标（显示坐标）经 [toCanonical] 换到规范空间 C；没有原像的点
///   （强桶形折叠区、地平线以外）丢弃——显示坐标的那一份也不留，两边的下标始终一一对应。
/// - **时间差**：与上一个**留下的点**之间、事件自己的时间戳之差（毫秒，0..65535；第一个点为 0）。
///   不是收到事件的时刻：界面忙的时候事件是攒着一起派发的。
/// - **压力**：只有手写笔（stylus / invertedStylus）取 `(pressure − min) / (max − min)`；手指、鼠标一律写 1。
///   这不是「不采用」：平板上手指的压力字段恒为 0.001、鼠标是 0，没有可用的值（S7）。
///
/// 抬起的事件不加点（它带的是最后一个 move 的位置和压力）。
///
/// **Windows 上笔落下那个事件的压力不可信**（引擎给的是笔的旋转角，[firstPressureUntrusted]）：落下的点先留着不交
/// （[length] 仍是 0），下一个事件到时按「落点的位置和时间 + 那个事件的压力」补成第一个点，再加那个事件自己；一直
/// 没有下一个事件就抬起时由 [finish] 补（压力按 1）。交出去的点因此仍然只增不改。
///
/// **平滑**（[smoother]）：每个事件仍是一个点，记的是笔尖的位置和压力，不是指针的；抬起时 [finish] 把笔尖补到指针那里。
/// 第一个留下的点原样，滤波从它开始；之后跟着指针走，不管指针那里有没有原像，算出来的笔尖没有原像时才丢。坐标不是有限数
/// 的事件不进滤波。没有 [smoother] 时每个点就是事件自己的。
///
/// 缓冲区成倍增长：追加不拷贝已有的点，N 个点一共重新分配 O(log N) 次。[points]、[displayPoints]、
/// [displayOffsets] 是到目前为止的视图，不拷贝：视图建好之后它看到的那些点不会再变（只在后面追加；缓冲区
/// 重新分配之后旧的那一块不再写），所以可以交给还没画完的光栅化。一笔一个采样器，不复用。
final class StrokeInputSampler {
  StrokeInputSampler({required this.toCanonical, this.smoother, int initialCapacity = 64})
    : assert(initialCapacity > 0),
      _xy = Float32List(2 * initialCapacity),
      _display = Float32List(2 * initialCapacity),
      _pressure = Uint8List(initialCapacity),
      _dt = Uint16List(initialCapacity);

  /// 显示坐标（overlay 的本地坐标）→ C；没有原像时为 null
  final Vec2? Function(Offset display) toCanonical;

  /// 平滑；null 时不平滑
  final StrokeSmoother? smoother;

  /// 平滑的一笔已经 [finish]，之后的事件不再收
  bool _finished = false;

  Float32List _xy;
  Float32List _display;
  Uint8List _pressure;
  Uint16List _dt;
  int _n = 0;

  /// 第一个点的时间戳、到上一个点为止累计的毫秒数（按累计值取整：逐点取整会漂）
  Duration? _t0;
  int _lastMs = 0;

  double _minX = double.infinity, _minY = double.infinity;
  double _maxX = double.negativeInfinity, _maxY = double.negativeInfinity;

  int _reallocations = 0;
  int _dropped = 0;

  /// 留着还没交的落点（见类的说明）
  ({Offset display, Duration timeStamp})? _held;

  /// 留下了几个点
  int get length => _n;
  bool get isEmpty => _n == 0;
  bool get isNotEmpty => _n != 0;

  /// 缓冲区重新分配过几次（测试看的：N 个点是 O(log N) 次）
  int get debugReallocations => _reallocations;

  /// 丢弃了几个事件（没有原像，或坐标不是有限数）
  int get dropped => _dropped;

  /// 这个事件是手写笔的（笔尖或橡皮端）
  static bool isPen(PointerEvent event) =>
      event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus;

  /// 这个事件的归一化压力：手写笔按设备的范围归一，别的一律 1
  static double pressureOf(PointerEvent event) {
    if (!isPen(event)) return 1.0;
    final span = event.pressureMax - event.pressureMin;
    if (!(span > 0)) return 1.0;
    final v = (event.pressure - event.pressureMin) / span;
    return v.isFinite ? v.clamp(0.0, 1.0) : 1.0;
  }

  /// 这个事件的压力不可信、要用下一个事件的：Windows 上笔落下的那一个
  static bool firstPressureUntrusted(PointerEvent event) =>
      event is PointerDownEvent && isPen(event) && defaultTargetPlatform == TargetPlatform.windows;

  /// 有一个落点留着还没交
  bool get hasHeld => _held != null;

  /// 追加 [event]（落下或移动）这一个点。返回留下了没有（没有原像的点丢弃；压力不可信的落点先留着，也算没留下）
  bool add(PointerEvent event) {
    if (_finished) return false;
    if (_n == 0 && _held == null && firstPressureUntrusted(event)) {
      final d = event.localPosition;
      final c = d.isFinite ? toCanonical(d) : null;
      if (c == null || !c.x.isFinite || !c.y.isFinite) {
        _dropped++;
        return false;
      }
      _held = (display: d, timeStamp: event.timeStamp);
      return false;
    }
    final p = pressureOf(event);
    takeHeld(p);
    return _follow(event.localPosition, event.timeStamp, p);
  }

  /// 留着的落点补成第一个点，压力 [pressure01]（没有下一个事件可用时按 1）。没有留着的时返回 false
  bool takeHeld([double pressure01 = 1.0]) {
    final h = _held;
    if (h == null) return false;
    _held = null;
    return _follow(h.display, h.timeStamp, pressure01);
  }

  /// 指针在 [timeStamp] 抬起：补上留着的落点；平滑的一笔再补一个点到最后一个事件的位置（笔尖已经在那里的不补）。
  /// 返回加了点没有
  bool finish(Duration timeStamp) {
    final held = takeHeld();
    final f = smoother;
    if (f == null || _finished) return held;
    _finished = true;
    if (!f.started || (f.pointer - f.tip).distance <= _kCaughtUp) return held;
    return addAt(f.pointer, timeStamp, f.pointerPressure) || held;
  }

  /// 追加指针到了 [display] 这个事件的点：有平滑时是笔尖的，没有时是它自己的
  bool _follow(Offset display, Duration timeStamp, double pressure01) {
    final f = smoother;
    if (f == null) return addAt(display, timeStamp, pressure01);
    if (!display.isFinite) {
      _dropped++;
      return false;
    }
    if (!f.started) {
      if (!addAt(display, timeStamp, pressure01)) return false;
      f.start(display, timeStamp, pressure01);
      return true;
    }
    f.follow(display, timeStamp, pressure01);
    return addAt(f.tip, timeStamp, f.tipPressure);
  }

  /// 原样追加一个点：显示坐标 [display]、时间戳 [timeStamp]、归一化压力 [pressure01]
  bool addAt(Offset display, Duration timeStamp, double pressure01) {
    final c = display.isFinite ? toCanonical(display) : null;
    if (c == null || !c.x.isFinite || !c.y.isFinite) {
      _dropped++;
      return false;
    }
    if (_n == _pressure.length) _grow();
    final i = _n;
    _xy[2 * i] = c.x;
    _xy[2 * i + 1] = c.y;
    _display[2 * i] = display.dx;
    _display[2 * i + 1] = display.dy;
    _pressure[i] = (pressure01.clamp(0.0, 1.0) * 255).round();
    final t0 = _t0;
    if (t0 == null) {
      _t0 = timeStamp;
      _lastMs = 0;
      _dt[i] = 0;
    } else {
      final ms = ((timeStamp - t0).inMicroseconds / 1000).round();
      final d = ms - _lastMs;
      _dt[i] = d < 0 ? 0 : (d > 65535 ? 65535 : d);
      if (ms > _lastMs) _lastMs = ms;
    }
    if (display.dx < _minX) _minX = display.dx;
    if (display.dx > _maxX) _maxX = display.dx;
    if (display.dy < _minY) _minY = display.dy;
    if (display.dy > _maxY) _maxY = display.dy;
    _n = i + 1;
    return true;
  }

  void _grow() {
    final cap = _pressure.length * 2;
    _xy = Float32List(2 * cap)..setRange(0, 2 * _n, _xy);
    _display = Float32List(2 * cap)..setRange(0, 2 * _n, _display);
    _pressure = Uint8List(cap)..setRange(0, _n, _pressure);
    _dt = Uint16List(cap)..setRange(0, _n, _dt);
    _reallocations++;
  }

  /// 到目前为止的点（C 坐标）：视图，不拷贝
  StrokePoints get points => StrokePoints.trusted(
    xy: Float32List.sublistView(_xy, 0, 2 * _n),
    pressure: Uint8List.sublistView(_pressure, 0, _n),
    dt: Uint16List.sublistView(_dt, 0, _n),
  );

  /// 到目前为止的点，坐标是显示坐标（涂抹中的示意在显示坐标里画；7b / 7c 之后不再需要）：视图，不拷贝
  StrokePoints get displayPoints => StrokePoints.trusted(
    xy: Float32List.sublistView(_display, 0, 2 * _n),
    pressure: Uint8List.sublistView(_pressure, 0, _n),
    dt: Uint16List.sublistView(_dt, 0, _n),
  );

  /// 同上，作为 `List<Offset>`（给 painter：光栅化结果到达之前的折线）
  List<Offset> get displayOffsets => _OffsetView(Float32List.sublistView(_display, 0, 2 * _n));

  /// 平滑的笔尖现在在哪里（最后一个点，显示坐标）；不平滑、还没有点时为 null
  Offset? get smoothedTip =>
      smoother == null || _n == 0 ? null : Offset(_display[2 * _n - 2], _display[2 * _n - 1]);

  /// 显示坐标里点的外包（不含半径）；没有点时为 null。逐点维护，不遍历
  Rect? get displayBounds => _n == 0 ? null : Rect.fromLTRB(_minX, _minY, _maxX, _maxY);

  /// 第一个 / 最后一个点（C）
  Vec2 get first => Vec2(_xy[0], _xy[1]);
  Vec2 get last => Vec2(_xy[2 * _n - 2], _xy[2 * _n - 1]);

  /// 第 [i] 个点（C）
  Vec2 operator [](int i) {
    RangeError.checkValidIndex(i, this, null, _n);
    return Vec2(_xy[2 * i], _xy[2 * i + 1]);
  }

  /// 交给文档的那一份：恰好这么大的拷贝（不带着缓冲区多出来的那一半）
  StrokePoints toStrokePoints() => StrokePoints.trusted(
    xy: Float32List.fromList(Float32List.sublistView(_xy, 0, 2 * _n)),
    pressure: Uint8List.fromList(Uint8List.sublistView(_pressure, 0, _n)),
    dt: Uint16List.fromList(Uint16List.sublistView(_dt, 0, _n)),
  );
}

/// (x, y) 交替存放的 float 视图当作 `List<Offset>`，只读
final class _OffsetView extends ListBase<Offset> {
  _OffsetView(this._xy);
  final Float32List _xy;

  @override
  int get length => _xy.length >> 1;

  @override
  set length(int _) => throw UnsupportedError('只读');

  @override
  Offset operator [](int i) => Offset(_xy[2 * i], _xy[2 * i + 1]);

  @override
  void operator []=(int i, Offset v) => throw UnsupportedError('只读');
}
