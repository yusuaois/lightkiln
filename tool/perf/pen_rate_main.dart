// 7b 收尾：笔的采样比。真实的 app（lib/main.dart 的 main），另外在 GestureBinding 的 PointerRouter 上挂一条全局路由，
// 数每一笔（触控笔从落下到抬起）app 收到的 move 事件数和它们的时间戳（事件自己的，不是收到的时刻），每一笔一行
// `PENRATE {json}` 打到 logcat（print，不经过 app 改过的 debugPrint）。和同一时段 `getevent -lt` 的内核上报对着看：
// docs/plan/perf/7b/tools/pen_rate.py。只读事件，不改 app 的行为
import 'dart:convert';

import 'package:e4pix/main.dart' as app;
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
