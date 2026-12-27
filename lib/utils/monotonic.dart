import 'package:flutter/foundation.dart';

final Stopwatch _clock = Stopwatch()..start();

/// Test hook: replaces the clock.
@visibleForTesting
Duration Function()? debugMonotonicNow;

/// Monotonic clock: time since its first use in the process.
///
/// Use it instead of `DateTime.now()` for elapsed time and deadlines. System time can be set back,
/// and a wait until a moment then takes that much longer.
Duration monotonicNow() => debugMonotonicNow?.call() ?? _clock.elapsed;
