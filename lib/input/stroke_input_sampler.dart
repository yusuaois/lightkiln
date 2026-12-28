import 'dart:collection';
import 'dart:math' show max, min, sqrt;
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

import '../core/document/stroke.dart';
import '../core/geometry/vec.dart';
import 'stroke_smoother.dart';

/// Distance in display coordinates below which the tip has caught up with the pointer.
const double _kCaughtUp = 0.01;

/// Turns the raw pointer events of one stroke into points.
///
/// Each event adds one point in O(1):
/// - Position: the local position of the event, mapped to canonical space by [toCanonical]. Points
///   without a preimage are dropped, also from the display list, so both lists share their indices.
/// - Time: milliseconds since the previous kept point, from the timestamps of the events, not their
///   arrival: a busy UI thread delivers events in batches.
/// - Pressure: `(pressure − min) / (max − min)` for pens. Fingers and mice get 1, their values are
///   useless.
///
/// The up event adds no point: it repeats the last move.
///
/// On Windows the pressure of a pen-down event is really the rotation ([firstPressureUntrusted]).
/// That point is held back, with [length] still 0, until the next event supplies the pressure or
/// [finish] adds it with 1. Points already handed out therefore never change.
///
/// With a [smoother], points are those of the tip, not of the pointer, and [finish] moves the tip
/// to the pointer. The first kept point is used as it is and starts the filter. The filter follows
/// the pointer even where it has no preimage; only tips without one are dropped. Events with
/// coordinates that are not finite do not reach it.
///
/// The buffers double in size. [points], [displayPoints] and [displayOffsets] are views without
/// copies, and the points they show never change, so they can be handed to a rasterization that is
/// still running. Use one sampler per stroke.
final class StrokeInputSampler {
  StrokeInputSampler({required this.toCanonical, this.smoother, int initialCapacity = 64})
    : assert(initialCapacity > 0),
      _xy = Float32List(2 * initialCapacity),
      _display = Float32List(2 * initialCapacity),
      _pressure = Uint8List(initialCapacity),
      _dt = Uint16List(initialCapacity);

  /// Maps display coordinates (local to the overlay) to canonical space. Null without a preimage.
  final Vec2? Function(Offset display) toCanonical;

  /// Smoothing, null for none.
  final StrokeSmoother? smoother;

  /// Whether [finish] ended a smoothed stroke. Later events are ignored.
  bool _finished = false;

  Float32List _xy;
  Float32List _display;
  Uint8List _pressure;
  Uint16List _dt;
  int _n = 0;

  /// Time of the first point and milliseconds up to the last one. Rounding each interval would
  /// drift.
  Duration? _t0;
  int _lastMs = 0;

  double _minX = double.infinity, _minY = double.infinity;
  double _maxX = double.negativeInfinity, _maxY = double.negativeInfinity;

  int _reallocations = 0;
  int _dropped = 0;

  /// The first point while it is held back (see the class comment).
  ({Offset display, Duration timeStamp})? _held;

  /// The lowest and the highest pressure that the pen can report. Null for fingers and mice.
  (double, double)? _penRange;

  /// Whether this run has logged the pressure of a pen.
  @visibleForTesting
  static bool debugPenLogged = false;

  /// Number of points kept.
  int get length => _n;
  bool get isEmpty => _n == 0;
  bool get isNotEmpty => _n != 0;

  /// How often the buffers were reallocated, for tests.
  int get debugReallocations => _reallocations;

  /// Number of events dropped: no preimage, or coordinates that are not finite.
  int get dropped => _dropped;

  /// Whether the event comes from a pen, tip or eraser.
  static bool isPen(PointerEvent event) =>
      event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus;

  /// Normalized pressure of the event: by the range of the device for pens, 1 for everything else.
  ///
  /// iOS reports 1 for an average press and about 4.17 for the strongest. The square root makes the average one about
  /// half, as on other systems.
  static double pressureOf(PointerEvent event) {
    if (!isPen(event)) return 1.0;
    final span = event.pressureMax - event.pressureMin;
    if (!(span > 0)) return 1.0;
    final v = (event.pressure - event.pressureMin) / span;
    if (!v.isFinite) return 1.0;
    return defaultTargetPlatform == TargetPlatform.iOS ? sqrt(v.clamp(0.0, 1.0)) : v.clamp(0.0, 1.0);
  }

  /// Whether the pressure of this event is wrong and that of the next must be used: pen down on
  /// Windows.
  static bool firstPressureUntrusted(PointerEvent event) =>
      event is PointerDownEvent && isPen(event) && defaultTargetPlatform == TargetPlatform.windows;

  /// Whether the first point is held back.
  bool get hasHeld => _held != null;

  /// Adds the point of a down or move event. Returns whether it was kept.
  ///
  /// Points without a preimage are dropped. A point that is held back also returns false.
  bool add(PointerEvent event) {
    if (_finished) return false;
    if (_n == 0 && isPen(event)) _penRange = (event.pressureMin, event.pressureMax);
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

  /// Adds the point that was held back, with [pressure01]. Returns false when there is none.
  bool takeHeld([double pressure01 = 1.0]) {
    final h = _held;
    if (h == null) return false;
    _held = null;
    return _follow(h.display, h.timeStamp, pressure01);
  }

  /// Ends the stroke when the pointer lifts at [timeStamp]. Returns whether points were added.
  ///
  /// Adds the point that was held back. A smoothed stroke also gets a point at the last pointer
  /// position, unless the tip is already there.
  bool finish(Duration timeStamp) {
    final held = takeHeld();
    _logPen();
    final f = smoother;
    if (f == null || _finished) return held;
    _finished = true;
    if (!f.started || (f.pointer - f.tip).distance <= _kCaughtUp) return held;
    return addAt(f.pointer, timeStamp, f.pointerPressure) || held;
  }

  /// Logs the pressure of the first pen stroke of a run, because it depends on the device and its driver. A dot says too
  /// little and is not counted.
  void _logPen() {
    final range = _penRange;
    if (debugPenLogged || range == null || _n < 5) return;
    debugPenLogged = true;
    final levels = Uint8List.sublistView(_pressure, 0, _n);
    String share(int level) => (level / 255).toStringAsFixed(2);
    debugPrint(
      '[Pen] first stroke: $_n points in $_lastMs ms, pressure ${share(levels.reduce(min))} to '
      '${share(levels.reduce(max))}, the pen reports ${range.$1} to ${range.$2}',
    );
  }

  /// Adds the point for a pointer at [display]: that of the tip with smoothing, else its own.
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

  /// Adds a point as it is: display coordinates, timestamp and normalized pressure.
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

  /// The points so far in canonical coordinates, as a view.
  StrokePoints get points => StrokePoints.trusted(
    xy: Float32List.sublistView(_xy, 0, 2 * _n),
    pressure: Uint8List.sublistView(_pressure, 0, _n),
    dt: Uint16List.sublistView(_dt, 0, _n),
  );

  /// The points so far in display coordinates, as a view.
  StrokePoints get displayPoints => StrokePoints.trusted(
    xy: Float32List.sublistView(_display, 0, 2 * _n),
    pressure: Uint8List.sublistView(_pressure, 0, _n),
    dt: Uint16List.sublistView(_dt, 0, _n),
  );

  /// The same as a `List<Offset>`, for painting a polyline before the rasterized result arrives.
  List<Offset> get displayOffsets => _OffsetView(Float32List.sublistView(_display, 0, 2 * _n));

  /// Position of the smoothed tip in display coordinates. Null without smoothing or points.
  Offset? get smoothedTip =>
      smoother == null || _n == 0 ? null : Offset(_display[2 * _n - 2], _display[2 * _n - 1]);

  /// Bounding box of the points in display coordinates, without the radius. Null without points.
  Rect? get displayBounds => _n == 0 ? null : Rect.fromLTRB(_minX, _minY, _maxX, _maxY);

  /// First and last point, in canonical coordinates.
  Vec2 get first => Vec2(_xy[0], _xy[1]);
  Vec2 get last => Vec2(_xy[2 * _n - 2], _xy[2 * _n - 1]);

  /// Point [i], in canonical coordinates.
  Vec2 operator [](int i) {
    RangeError.checkValidIndex(i, this, null, _n);
    return Vec2(_xy[2 * i], _xy[2 * i + 1]);
  }

  /// A copy for the document, without the spare capacity of the buffers.
  StrokePoints toStrokePoints() => StrokePoints.trusted(
    xy: Float32List.fromList(Float32List.sublistView(_xy, 0, 2 * _n)),
    pressure: Uint8List.fromList(Uint8List.sublistView(_pressure, 0, _n)),
    dt: Uint16List.fromList(Uint16List.sublistView(_dt, 0, _n)),
  );
}

/// Read-only `List<Offset>` over a float view of alternating x and y.
final class _OffsetView extends ListBase<Offset> {
  _OffsetView(this._xy);
  final Float32List _xy;

  @override
  int get length => _xy.length >> 1;

  @override
  set length(int _) => throw UnsupportedError('read-only');

  @override
  Offset operator [](int i) => Offset(_xy[2 * i], _xy[2 * i + 1]);

  @override
  void operator []=(int i, Offset v) => throw UnsupportedError('read-only');
}
