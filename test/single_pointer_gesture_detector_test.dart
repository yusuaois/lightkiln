// SinglePointerGestureDetector 的「几根手指」：按指针记，不按落下 / 抬起各自那一刻的种类过滤。
//   ① 手指按着的时候 supportedDevices 收窄（触控笔模式被打开），手指抬起之后：鼠标、笔照常能点、能拖；
//   ② 反过来（按着的时候放宽）：抬起不多减，之后两根手指照常让给外层；
//   ③ 没有变过的情形照旧：一根手指是点 / 拖，第二根落下时取消、让给外层，都抬起之后恢复。

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/input/stroke_gestures.dart';
import 'package:e4pix/utils/single_pointer_gesture_detector.dart';

Widget _host(List<String> log, {Set<PointerDeviceKind>? devices}) => Directionality(
  textDirection: TextDirection.ltr,
  child: SinglePointerGestureDetector(
    behavior: HitTestBehavior.opaque,
    dragStartBehavior: DragStartBehavior.down,
    supportedDevices: devices,
    onTapUp: (d) => log.add('tap ${d.kind.name}'),
    onPanStart: (d) => log.add('panStart ${d.kind?.name}'),
    onPanEnd: (_) => log.add('panEnd'),
    onPanCancel: () => log.add('panCancel'),
    child: const SizedBox.expand(),
  ),
);

/// 点一下时拖动识别器自己也会报一次取消（它没有成为拖动）：不看
List<String> _taps(List<String> log) => [
  for (final e in log)
    if (e != 'panCancel') e,
];

void main() {
  const at = Offset(200, 200);

  testWidgets('① 手指按着时收窄到笔和鼠标：手指抬起之后鼠标、笔照常能点、能拖', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_host(log));
    final finger = await tester.startGesture(at, kind: PointerDeviceKind.touch);
    await tester.pump();
    await tester.pumpWidget(_host(log, devices: kStylusModeOverlayDevices));
    await finger.up();
    await tester.pump();
    log.clear();

    final mouse = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await mouse.up();
    await tester.pump();
    expect(_taps(log), ['tap mouse']);
    log.clear();

    final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
    await tester.pump();
    await pen.moveBy(const Offset(60, 0));
    await tester.pump();
    await pen.up();
    await tester.pump();
    expect(log, ['panStart stylus', 'panEnd']);
  });

  testWidgets('② 手指按着时放宽：抬起不多减，之后两根手指照常让给外层', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_host(log, devices: kStylusModeOverlayDevices));
    final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
    await tester.pump();
    final early = await tester.startGesture(at + const Offset(40, 0), kind: PointerDeviceKind.touch);
    await tester.pump();
    await tester.pumpWidget(_host(log));
    await early.up();
    await tester.pump();
    // 笔还按着：再来一根手指是第二个指针
    final second = await tester.startGesture(at + const Offset(80, 0), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(find.byType(IgnorePointer), findsOneWidget);
    await second.up();
    await pen.up();
    await tester.pump();
    expect(find.byType(IgnorePointer), findsNothing);
  });

  testWidgets('③ 一根手指是点 / 拖；第二根落下时取消、让给外层；都抬起之后恢复', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_host(log));
    final a = await tester.startGesture(at, kind: PointerDeviceKind.touch);
    await tester.pump();
    await a.moveBy(const Offset(60, 0));
    await tester.pump();
    expect(log, ['panStart touch']);
    final b = await tester.startGesture(at + const Offset(0, 80), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(log, contains('panCancel'));
    expect(find.byType(IgnorePointer), findsOneWidget);
    await a.up();
    await b.up();
    await tester.pump();
    expect(find.byType(IgnorePointer), findsNothing);
    log.clear();
    final c = await tester.startGesture(at, kind: PointerDeviceKind.touch);
    await tester.pump();
    await c.up();
    await tester.pump();
    expect(_taps(log), ['tap touch']);
  });
}
