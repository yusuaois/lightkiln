// How SinglePointerGestureDetector counts fingers: per pointer, not filtered by the kinds allowed
// at the down and at the up event.
//
// - supportedDevices narrows while a finger is down (stylus mode turned on): after it is up, mouse
//   and pen can still tap and drag.
// - It widens while a finger is down: the up event does not subtract too much, and two fingers
//   still go to the outer detector.
// - Without a change one finger taps or drags, a second one cancels and goes to the outer detector,
//   and it works again when all are up.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/input/stroke_gestures.dart';
import 'package:lightkiln/utils/single_pointer_gesture_detector.dart';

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

/// On a tap the drag recognizer also reports a cancel, since it did not become a drag. Ignore it.
List<String> _taps(List<String> log) => [
  for (final e in log)
    if (e != 'panCancel') e,
];

void main() {
  const at = Offset(200, 200);

  testWidgets('narrowed to pen and mouse while a finger is down: after it is up, mouse and pen can tap and drag', (tester) async {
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

  testWidgets('widened while a finger is down: the up event does not subtract too much, and two fingers still go to the outer detector', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_host(log, devices: kStylusModeOverlayDevices));
    final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
    await tester.pump();
    final early = await tester.startGesture(at + const Offset(40, 0), kind: PointerDeviceKind.touch);
    await tester.pump();
    await tester.pumpWidget(_host(log));
    await early.up();
    await tester.pump();
    // The pen is still down, so another finger is the second pointer.
    final second = await tester.startGesture(at + const Offset(80, 0), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(find.byType(IgnorePointer), findsOneWidget);
    await second.up();
    await pen.up();
    await tester.pump();
    expect(find.byType(IgnorePointer), findsNothing);
  });

  testWidgets('one finger taps or drags; a second one cancels and goes to the outer detector; it works again when all are up', (tester) async {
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
