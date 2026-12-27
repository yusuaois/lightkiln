import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import '../geometry/vec.dart';
import 'node_id.dart';
import 'raw_json.dart';

enum StrokeMode { paint, erase }

/// Range of γ in a `gamma:<γ>` curve.
const double kPressureGammaMin = 0.1, kPressureGammaMax = 10.0;

/// How pressure changes a stroke.
///
/// `radius_i = radius · mix(minSize, 1, curve(p))`, `flow_i = flow · mix(minFlow, 1, curve(p))`.
/// The radius of a point never exceeds `radius`.
@immutable
final class PressureMapping {
  final bool size;
  final bool flow;

  /// Pressure curve: `linear` (c = p) or `gamma:<γ>` (c = p^γ).
  ///
  /// γ is within [kPressureGammaMin, kPressureGammaMax]. Unknown names are kept and treated as
  /// linear.
  final String curve;

  /// Remaining fraction of the size at zero pressure, 0–1.
  final double minSize;

  /// Remaining fraction of the flow at zero pressure, 0–1. With 0 the flow is multiplied by the
  /// curve value.
  final double minFlow;

  const PressureMapping({
    this.size = false,
    this.flow = false,
    this.curve = 'linear',
    this.minSize = 0.2,
    this.minFlow = 0.0,
  });

  /// Pressure has no effect: fingers, mice and strokes migrated from v1.
  static const none = PressureMapping();

  static const _gammaPrefix = 'gamma:';

  /// The γ of a `gamma:<γ>` name, not clamped. Null for other names or when γ is not positive and
  /// finite.
  static double? gammaOf(String curve) {
    if (!curve.startsWith(_gammaPrefix)) return null;
    final g = double.tryParse(curve.substring(_gammaPrefix.length));
    return g != null && g.isFinite && g > 0 ? g : null;
  }

  /// Name of the curve with [gamma], clamped and rounded to four decimals. A γ of 1 gives `linear`.
  static String gammaCurve(double gamma) {
    final g = (gamma.clamp(kPressureGammaMin, kPressureGammaMax) * 10000).round() / 10000;
    return g == 1.0 ? 'linear' : '$_gammaPrefix$g';
  }

  /// Curve name as read from a file: a γ out of range is clamped, other names are kept.
  static String normalizedCurve(String curve) {
    final g = gammaOf(curve);
    if (g == null || (g >= kPressureGammaMin && g <= kPressureGammaMax)) return curve;
    return gammaCurve(g);
  }

  /// The γ of this curve, 1 for `linear` and unknown names.
  double get gamma => (gammaOf(curve) ?? 1.0).clamp(kPressureGammaMin, kPressureGammaMax).toDouble();

  /// Curve value at pressure [p]. Rises from curve(0) = 0 to curve(1) = 1 without decreasing.
  static double curveValue(double p, double gamma) {
    final c = p.clamp(0.0, 1.0).toDouble();
    return gamma == 1.0 ? c : math.pow(c, gamma).toDouble();
  }

  /// Size factor `mix(minSize, 1, c)` at curve value [c], 1 when [size] is off.
  double sizeScaleOf(double c) {
    if (!size) return 1.0;
    final m = minSize.clamp(0.0, 1.0).toDouble();
    return m + (1 - m) * c;
  }

  /// Flow factor `mix(minFlow, 1, c)` at curve value [c], 1 when [flow] is off.
  double flowScaleOf(double c) {
    if (!flow) return 1.0;
    final m = minFlow.clamp(0.0, 1.0).toDouble();
    return m == 0 ? c : m + (1 - m) * c;
  }

  /// Size factor at pressure [p], 0–1.
  double sizeScale(double p) => size ? sizeScaleOf(curveValue(p, gamma)) : 1.0;

  /// Flow factor at pressure [p], 0–1.
  double flowScale(double p) => flow ? flowScaleOf(curveValue(p, gamma)) : 1.0;

  @override
  bool operator ==(Object other) =>
      other is PressureMapping &&
      other.size == size &&
      other.flow == flow &&
      other.curve == curve &&
      other.minSize == minSize &&
      other.minFlow == minFlow;

  @override
  int get hashCode => Object.hash(size, flow, curve, minSize, minFlow);
}

/// Packed attributes of the points of a stroke.
///
/// x, y in canonical pixels (float32), pressure p (0–255), and dt, the milliseconds since the
/// previous point (0–65535, 0 for the first). The file format `f32x2u8u16/1` holds exactly these
/// arrays, so encoding and decoding is bit-identical.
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
      throw ArgumentError('point counts differ: xy ${xy.length}, p $n, dt ${dt.length}');
    }
    for (final v in xy) {
      if (!v.isFinite) throw ArgumentError('coordinate is not finite: $v');
    }
    return StrokePoints._(xy, pressure, dt);
  }

  /// Uses the arrays as they are, without checks or copies.
  ///
  /// For `StrokeInputSampler`, which hands over the points so far on every event. The caller
  /// guarantees equal counts and finite coordinates, and must not change the arrays afterwards.
  factory StrokePoints.trusted({
    required Float32List xy,
    required Uint8List pressure,
    required Uint16List dt,
  }) {
    assert(xy.length == 2 * pressure.length && dt.length == pressure.length);
    return StrokePoints._(xy, pressure, dt);
  }

  /// Creates points with one pressure [pressure01] (0–1) and one interval [dtMs] in milliseconds.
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

  /// Pressure of point [i], 0–1.
  double pressureAt(int i) => pressure[i] / 255;

  /// Milliseconds since the first point.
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

  /// Bounding box of the points without the radius, null without points.
  ///
  /// Memoized because every render builds a spatial index of all strokes from it on the UI thread.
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

  /// Multiplies every coordinate by (sx, sy).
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

/// A stroke: path, point attributes and brush dynamics. Used by brush components and retouch
/// layers.
@immutable
final class Stroke {
  final NodeId id;
  final StrokeMode mode;

  /// Canonical pixels.
  final double radius;

  /// Hardness 0–1. All brushes share one falloff curve.
  final double hardness;

  /// Amount deposited per reference length (0.25 × diameter), independent of the dab spacing.
  final double flow;

  /// Upper limit of the stroke, like opacity in Photoshop.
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

  /// Covered area in canonical pixels, including the radius. Null without points.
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
