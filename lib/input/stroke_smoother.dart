import 'dart:math' as math;
import 'dart:ui' show Offset;

/// 强度 1 时的时间常数（毫秒）
const double kSmoothingTauMs = 300;

/// 强度 1 时笔尖最多落后指针多远（屏幕上的逻辑像素）
const double kSmoothingMaxLag = 30;

/// 笔尖离指针不到这么远时，越近压力跟得越紧，贴着时直接等于指针的（屏幕上的逻辑像素）
const double kSmoothingPressureLag = 2;

/// 画笔的平滑：笔尖跟着指针走，慢一点，但落后不超过一个上限。
///
/// 按时间的指数平滑，时间常数 `kSmoothingTauMs × 强度`；落后超过 `kSmoothingMaxLag × 强度` 时直接拉到上限处。在 overlay
/// 的本地坐标里算，两个距离除以落笔时的缩放，屏幕上的手感因此与缩放无关。压力跟着笔尖走（笔尖还在后面，粗细也该是
/// 那里的）；笔尖贴着指针时直接跟上，点一下的压力才升得上去。
///
/// 只用当前和之前的事件。一笔一个，不复用。
final class StrokeSmoother {
  /// [strength] 0..1（大于 0），[zoom] 是落笔时的缩放
  StrokeSmoother({required double strength, required double zoom})
    : assert(strength > 0 && strength <= 1),
      assert(zoom > 0),
      _tauMs = kSmoothingTauMs * strength,
      maxLag = kSmoothingMaxLag * strength / zoom,
      _pressureLag = kSmoothingPressureLag / zoom;

  /// 强度是 0 时没有滤波
  static StrokeSmoother? of(double strength, double zoom) =>
      strength > 0 ? StrokeSmoother(strength: strength, zoom: zoom) : null;

  final double _tauMs;
  final double _pressureLag;

  /// 笔尖最多落后指针多远（本地坐标）
  final double maxLag;

  Offset _tip = Offset.zero;
  double _tipPressure = 1;
  Offset _pointer = Offset.zero;
  double _pointerPressure = 1;

  /// 事件到过的最晚时刻
  Duration _time = Duration.zero;
  bool _started = false;

  bool get started => _started;

  /// 笔尖的位置和压力
  Offset get tip => _tip;
  double get tipPressure => _tipPressure;

  /// 最后一个事件的位置和压力
  Offset get pointer => _pointer;
  double get pointerPressure => _pointerPressure;

  /// 一笔的第一个点：笔尖就在那里
  void start(Offset position, Duration timeStamp, double pressure) {
    _tip = _pointer = position;
    _tipPressure = _pointerPressure = pressure;
    _time = timeStamp;
    _started = true;
  }

  /// 指针到了 [position]：笔尖跟过去一段。时间倒退的按没有过时间算，后面的从到过的最晚时刻算起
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
