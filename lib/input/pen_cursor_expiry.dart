import 'dart:async';

import 'package:flutter/gestures.dart';

/// Decides when to hide the cursor of a pen.
///
/// A pen that leaves the hover range sends no event, not even `MouseRegion.onExit`, so its cursor
/// would stay behind. Without a new pen event within [timeout] the pen counts as gone and
/// [onExpired] is called. The caller must ignore that during a stroke, because a pen held still
/// sends nothing either. Mice have `onExit` and are not affected.
final class PenCursorExpiry {
  PenCursorExpiry(this.onExpired);

  /// Time without pen events after which the pen counts as gone.
  static const Duration timeout = Duration(milliseconds: 150);

  final void Function() onExpired;

  Timer? _timer;
  bool _pen = false;

  static bool _isPen(PointerDeviceKind kind) =>
      kind == PointerDeviceKind.stylus || kind == PointerDeviceKind.invertedStylus;

  /// Call when an event of [kind] moved the cursor. A pen restarts the timer, other kinds stop it.
  void seen(PointerDeviceKind kind) {
    _timer?.cancel();
    _timer = null;
    _pen = _isPen(kind);
    if (_pen) _timer = Timer(timeout, onExpired);
  }

  /// Restarts the timer at moments without an event, such as the end of a stroke, if a pen moved
  /// the cursor last.
  void touch() {
    if (!_pen) return;
    _timer?.cancel();
    _timer = Timer(timeout, onExpired);
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
