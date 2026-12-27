import 'dart:math' as math;
import 'dart:ui' show Offset;

/// Time constant at strength 1, in milliseconds.
const double kSmoothingTauMs = 300;

/// Largest lag of the tip behind the pointer at strength 1, in logical screen pixels.
const double kSmoothingMaxLag = 30;

/// Within this distance to the pointer, in logical screen pixels, the tip pressure follows more
/// closely the nearer it is, and equals the pointer pressure at distance 0.
const double kSmoothingPressureLag = 2;

/// Smoothing of a brush stroke: the tip follows the pointer with a limited lag.
///
/// Exponential smoothing in time with the constant `kSmoothingTauMs × strength`, and the tip is
/// pulled to at most `kSmoothingMaxLag × strength` behind. Distances are divided by the zoom at
/// pointer down, so the feel on screen does not depend on it. The pressure follows the tip, and
/// catches up when the tip is at the pointer, so that a tap reaches its full pressure.
///
/// Uses only present and past events. Use one per stroke.
final class StrokeSmoother {
  /// [strength] is in (0, 1], [zoom] the zoom at pointer down.
  StrokeSmoother({required double strength, required double zoom})
    : assert(strength > 0 && strength <= 1),
      assert(zoom > 0),
      _tauMs = kSmoothingTauMs * strength,
      maxLag = kSmoothingMaxLag * strength / zoom,
      _pressureLag = kSmoothingPressureLag / zoom;

  /// Null at strength 0.
  static StrokeSmoother? of(double strength, double zoom) =>
      strength > 0 ? StrokeSmoother(strength: strength, zoom: zoom) : null;

  final double _tauMs;
  final double _pressureLag;

  /// Largest lag of the tip behind the pointer, in local coordinates.
  final double maxLag;

  Offset _tip = Offset.zero;
  double _tipPressure = 1;
  Offset _pointer = Offset.zero;
  double _pointerPressure = 1;

  /// Latest event time so far.
  Duration _time = Duration.zero;
  bool _started = false;

  bool get started => _started;

  /// Position and pressure of the tip.
  Offset get tip => _tip;
  double get tipPressure => _tipPressure;

  /// Position and pressure of the last event.
  Offset get pointer => _pointer;
  double get pointerPressure => _pointerPressure;

  /// Starts a stroke with the tip at [position].
  void start(Offset position, Duration timeStamp, double pressure) {
    _tip = _pointer = position;
    _tipPressure = _pointerPressure = pressure;
    _time = timeStamp;
    _started = true;
  }

  /// Moves the tip toward a pointer at [position].
  ///
  /// Time that runs backward counts as no time, and the next interval starts at the latest time so
  /// far.
  void follow(Offset position, Duration timeStamp, double pressure) {
    final dtMs = math.max(0, (timeStamp - _time).inMicroseconds) / 1000;
    if (timeStamp > _time) _time = timeStamp;
    _pointer = position;
    _pointerPressure = pressure;
    final d = position - _tip;
    final distance = d.distance;
    var k = 1 - math.exp(-dtMs / _tauMs);
    if (distance * (1 - k) > maxLag) k = 1 - maxLag / distance;
    _tip += d * k;
    final lag = distance * (1 - k);
    _tipPressure += math.max(k, 1 - lag / _pressureLag) * (pressure - _tipPressure);
  }
}
