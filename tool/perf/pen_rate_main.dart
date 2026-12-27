// Sampling rate of the pen. Runs the real app (`main` of lib/main.dart) with an extra global route
// on the PointerRouter of GestureBinding. For each stylus stroke, from down to up, it counts the
// move events that the app receives and prints their own timestamps, not the time of arrival, as a
// logcat line `PENRATE {json}`. It uses `print`, because the app replaces debugPrint. Compare them
// with the kernel events of `getevent -lt` in the same period. It only reads events and does not
// change the app.
import 'dart:convert';

import 'package:lightkiln/main.dart' as app;
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

class _Stroke {
  _Stroke(this.down);
  final PointerDownEvent down;
  int moves = 0;
  Duration? firstMove, lastMove;
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final open = <int, _Stroke>{};
  var n = 0;
  GestureBinding.instance.pointerRouter.addGlobalRoute((PointerEvent e) {
    if (e.kind != PointerDeviceKind.stylus && e.kind != PointerDeviceKind.invertedStylus) return;
    if (e is PointerDownEvent) {
      open[e.pointer] = _Stroke(e);
    } else if (e is PointerMoveEvent) {
      final s = open[e.pointer];
      if (s == null) return;
      s.moves++;
      s.firstMove ??= e.timeStamp;
      s.lastMove = e.timeStamp;
    } else if (e is PointerUpEvent || e is PointerCancelEvent) {
      final s = open.remove(e.pointer);
      if (s == null) return;
      n++;
      // ignore: avoid_print
      print('PENRATE ${jsonEncode({
        'i': n,
        'moves': s.moves,
        'downUs': s.down.timeStamp.inMicroseconds,
        'firstMoveUs': s.firstMove?.inMicroseconds,
        'lastMoveUs': s.lastMove?.inMicroseconds,
        'upUs': e.timeStamp.inMicroseconds,
        'cancel': e is PointerCancelEvent,
      })}');
    }
  });
  app.main();
}
