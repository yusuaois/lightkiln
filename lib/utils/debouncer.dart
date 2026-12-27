import 'dart:async';

/// Runs only the last of several quick calls of [run], after its delay.
class Debouncer {
  Timer? _timer;

  /// Runs [action] after [delay] and cancels a pending one.
  void run(Duration delay, void Function() action) {
    _timer?.cancel();
    _timer = Timer(delay, action);
  }

  /// Cancels the pending action.
  void cancel() {
    _timer?.cancel();
    _timer = null;
  }

  /// Cancels the timer, usually from [Ref.onDispose].
  void dispose() => cancel();
}

/// A debouncer with separate timers per key, for example per file.
class KeyedDebouncer<T> {
  final Duration _delay;
  final Map<T, Timer> _timers = {};
  final Map<T, void Function()> _actions = {};

  KeyedDebouncer(this._delay);

  /// Runs [action] for [key] after [delay], or the default delay. Replaces a pending one and starts
  /// over.
  void schedule(T key, void Function() action, {Duration? delay}) {
    _timers[key]?.cancel();
    _actions[key] = action;
    _timers[key] = Timer(delay ?? _delay, () => runPending(key));
  }

  /// Whether [key] has a pending action.
  bool contains(T key) => _actions.containsKey(key);

  /// Runs [action] now and cancels a pending one for [key].
  void runNow(T key, void Function() action) {
    cancel(key);
    action();
  }

  /// Runs the pending action of [key] now, if any.
  void runPending(T key) {
    _timers.remove(key)?.cancel();
    _actions.remove(key)?.call();
  }

  /// Runs all pending actions now.
  void runAllPending() {
    for (final key in _actions.keys.toList()) {
      runPending(key);
    }
  }

  /// Cancels the pending action of [key].
  void cancel(T key) {
    _timers.remove(key)?.cancel();
    _actions.remove(key);
  }

  /// Cancels all pending actions.
  void dispose() {
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    _actions.clear();
  }
}
