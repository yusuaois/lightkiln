import 'dart:async';

/// Runs at most once per interval with the latest value. Unlike [Debouncer], further calls do not
/// restart the timer.
class Throttler<T> {
  final Duration _interval;
  Timer? _timer;
  T? _pending;

  Throttler({Duration interval = const Duration(milliseconds: 33)})
    : _interval = interval;

  /// Commits the last [value] passed within an interval.
  void throttle(T value, void Function(T) commit) {
    _pending = value;
    if (_timer != null) return;
    _timer = Timer(_interval, () {
      _timer = null;
      final c = _pending;
      if (c != null) {
        _pending = null;
        commit(c);
      }
    });
  }

  /// Commits the pending value now.
  void flush(void Function(T) commit) {
    _timer?.cancel();
    _timer = null;
    final c = _pending;
    if (c != null) {
      _pending = null;
      commit(c);
    }
  }

  /// Drops the pending value.
  void cancel() {
    _timer?.cancel();
    _timer = null;
    _pending = null;
  }

  /// Cancels the timer.
  void dispose() => cancel();
}
