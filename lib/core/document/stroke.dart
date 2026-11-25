import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import '../geometry/vec.dart';
import 'node_id.dart';
import 'raw_json.dart';

enum StrokeMode { paint, erase }

/// 压力怎样影响这一笔（D10）：`radius_i = radius · mix(minSize, 1, curve(p))`，flow 同理
@immutable
final class PressureMapping {
  final bool size;
  final bool flow;

  /// 映射曲线：`linear` | 以后的曲线名（读到不认识的名字原样保留，按 linear 处理）
  final String curve;
  final double minSize;

  const PressureMapping({
    this.size = false,
    this.flow = false,
    this.curve = 'linear',
    this.minSize = 0.2,
  });

  /// 压力不影响任何东西（手指、鼠标、v1 迁移来的笔画）
  static const none = PressureMapping();

  @override
  bool operator ==(Object other) =>
      other is PressureMapping &&
      other.size == size &&
      other.flow == flow &&
      other.curve == curve &&
      other.minSize == minSize;

  @override
  int get hashCode => Object.hash(size, flow, curve, minSize);
}

/// 笔画的逐点属性，打包存放：x、y（C 像素，float32）、压力 p（0..255）、
/// 与上一点的时间差 dt（毫秒，0..65535；第一个点为 0）
///
/// 持久化格式 `f32x2u8u16/1` 正好就是这几个数组，所以编码 → 解码逐位不变
@immutable
final class StrokePoints {
  final Float32List xy;
  final Uint8List pressure;
  final Uint16List dt;

  StrokePoints._(this.xy, this.pressure, this.dt);

  factory StrokePoints({
    required Float32List xy,
    required Uint8List pressure,
    required Uint16List dt,
  }) {
    final n = pressure.length;
    if (xy.length != 2 * n || dt.length != n) {
      throw ArgumentError('点数不一致：xy ${xy.length}，p $n，dt ${dt.length}');
    }
    for (final v in xy) {
      if (!v.isFinite) throw ArgumentError('坐标不是有限数：$v');
    }
    return StrokePoints._(xy, pressure, dt);
  }

  /// 直接用这三个数组，不逐点检查、不拷贝：给 `StrokeInputSampler`（涂抹中每个事件交一次「到目前为止的点」，
  /// O(1)）。调用方保证点数一致、坐标都是有限数（采样器追加时逐点查过），并且交出去之后这些数组的内容不再改
  factory StrokePoints.trusted({
    required Float32List xy,
    required Uint8List pressure,
    required Uint16List dt,
  }) {
    assert(xy.length == 2 * pressure.length && dt.length == pressure.length);
    return StrokePoints._(xy, pressure, dt);
  }

  /// 由点列构造：压力 [pressure01]（0..1，缺省为 1），相邻点的时间差 [dtMs]（缺省每点 1 ms）
  factory StrokePoints.fromVecs(
    List<Vec2> points, {
    List<double>? pressure01,
    List<int>? dtMs,
  }) {
    final n = points.length;
    final xy = Float32List(2 * n);
    final p = Uint8List(n);
    final dt = Uint16List(n);
    for (var i = 0; i < n; i++) {
      xy[2 * i] = points[i].x;
      xy[2 * i + 1] = points[i].y;
      final pi = pressure01 == null ? 1.0 : pressure01[i];
      p[i] = (pi.clamp(0.0, 1.0) * 255).round();
      dt[i] = i == 0 ? 0 : (dtMs == null ? 1 : dtMs[i].clamp(0, 65535));
    }
    return StrokePoints(xy: xy, pressure: p, dt: dt);
  }

  int get length => pressure.length;
  bool get isEmpty => length == 0;

  Vec2 operator [](int i) => Vec2(xy[2 * i], xy[2 * i + 1]);
  double x(int i) => xy[2 * i];
  double y(int i) => xy[2 * i + 1];

  /// 压力 0..1
  double pressureAt(int i) => pressure[i] / 255;

  /// 从第一个点起的毫秒数
  int timeMs(int i) {
    var t = 0;
    for (var k = 1; k <= i; k++) {
      t += dt[k];
    }
    return t;
  }

  Iterable<Vec2> get points sync* {
    for (var i = 0; i < length; i++) {
      yield this[i];
    }
  }

  static final _boundsMemo = Expando<Rect>('strokePointBounds');

  /// 点的外包（不含半径）；没有点时为 null。算一次记在对象上（点列不可变）：每次渲染都要按外包给每个画笔
  /// 组件建空间索引，2000 笔的文档每次把二三十万个点重新走一遍要好几毫秒的界面线程
  Rect? get pointBounds {
    if (isEmpty) return null;
    return _boundsMemo[this] ??= _computePointBounds();
  }

  Rect _computePointBounds() {
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = 0; i < length; i++) {
      minX = math.min(minX, xy[2 * i]);
      maxX = math.max(maxX, xy[2 * i]);
      minY = math.min(minY, xy[2 * i + 1]);
      maxY = math.max(maxY, xy[2 * i + 1]);
    }
    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  /// 每个坐标乘以 (sx, sy)（[StrokePoints] 的 retarget）
  StrokePoints scaled(double sx, double sy) {
    final out = Float32List(xy.length);
    for (var i = 0; i < length; i++) {
      out[2 * i] = xy[2 * i] * sx;
      out[2 * i + 1] = xy[2 * i + 1] * sy;
    }
    return StrokePoints._(out, pressure, dt);
  }

  late final int _hash = Object.hash(
    Object.hashAll(xy),
    Object.hashAll(pressure),
    Object.hashAll(dt),
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is StrokePoints &&
          other._hash == _hash &&
          listEquals(other.xy, xy) &&
          listEquals(other.pressure, pressure) &&
          listEquals(other.dt, dt));

  @override
  int get hashCode => _hash;
}

/// 一笔（§3.1.4）：路径 + 逐点属性 + 笔刷动态。局部调整的画笔组件和修饰层共用
@immutable
final class Stroke {
  final NodeId id;
  final StrokeMode mode;

  /// C 像素
  final double radius;

  /// 0..1，全系统只有一条衰减曲线（§3.1.7）
  final double hardness;

  /// 每参考长度（0.25 × 直径）的沉积量；与光栅化间距无关
  final double flow;

  /// 本笔上限（PS 的不透明度）
  final double opacity;
  final PressureMapping pressure;
  final StrokePoints points;

  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const Stroke({
    required this.id,
    this.mode = StrokeMode.paint,
    required this.radius,
    this.hardness = 0.8,
    this.flow = 1.0,
    this.opacity = 1.0,
    this.pressure = PressureMapping.none,
    required this.points,
    JsonExtras? extras,
  }) : _extras = extras;

  /// 覆盖范围（C 像素，含半径）；没有点时为 null
  Rect? get bounds => points.pointBounds?.inflate(radius);

  Stroke copyWith({
    NodeId? id,
    StrokeMode? mode,
    double? radius,
    double? hardness,
    double? flow,
    double? opacity,
    PressureMapping? pressure,
    StrokePoints? points,
  }) => Stroke(
    id: id ?? this.id,
    mode: mode ?? this.mode,
    radius: radius ?? this.radius,
    hardness: hardness ?? this.hardness,
    flow: flow ?? this.flow,
    opacity: opacity ?? this.opacity,
    pressure: pressure ?? this.pressure,
    points: points ?? this.points,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is Stroke &&
          id == other.id &&
          mode == other.mode &&
          radius == other.radius &&
          hardness == other.hardness &&
          flow == other.flow &&
          opacity == other.opacity &&
          pressure == other.pressure &&
          points == other.points &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(
    id,
    mode,
    radius,
    hardness,
    flow,
    opacity,
    pressure,
    points,
    extras,
  );
}
