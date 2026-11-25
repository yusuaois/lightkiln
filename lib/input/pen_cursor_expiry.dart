import 'dart:async';

import 'package:flutter/gestures.dart';

/// 笔的光标什么时候该收起来。
///
/// 笔离开感应范围时没有任何事件（平板上实测，`docs/plan/spikes/S7.md`），`MouseRegion.onExit` 不会来：光标圈就留在
/// 笔离开的地方。所以光标来自笔的事件（悬停、落下、移动）时，[timeout] 里没有新的笔事件就当作笔离开了，调用
/// [onExpired]（由调用方把光标收起来；一笔还没画完——笔按着不动时也没有事件——时调用方自己不收）。
/// 鼠标的光标不受影响：它离开时有 `onExit`
final class PenCursorExpiry {
  PenCursorExpiry(this.onExpired);

  /// 多久没有新的笔事件算离开
  static const Duration timeout = Duration(milliseconds: 150);

  final void Function() onExpired;

  Timer? _timer;
  bool _pen = false;

  static bool _isPen(PointerDeviceKind kind) =>
      kind == PointerDeviceKind.stylus || kind == PointerDeviceKind.invertedStylus;

  /// 光标刚被一个 [kind] 的事件更新：是笔就重新计时，不是笔（鼠标）就不再计时
  void seen(PointerDeviceKind kind) {
    _timer?.cancel();
    _timer = null;
    _pen = _isPen(kind);
    if (_pen) _timer = Timer(timeout, onExpired);
  }

  /// 没有带着事件的时刻（一笔结束、被放弃）：上一个更新光标的是笔的话重新计时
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
