// Who gets a stroke: StrokeInputRegion with its two recognizers inside an InteractiveViewer, driven
// by synthetic pointer events. The gesture settings are those of Android (touch slop 8 logical
// pixels, so a pan threshold of 16). Without them the inner layer uses the default of 36 and the
// outer InteractiveViewer wins first.
//
// - A stroke starts at pointer down and its first point is where the pointer landed. It is
//   confirmed once its path exceeds the threshold, or on release (a tap, one point).
// - A pen is accepted on down. When only a pen may draw, fingers stay out of the inner arena and
//   the outer layer starts at once.
// - A second finger before the confirmation gives the stroke up and the outer layer can zoom. After
//   it, later fingers are swallowed and the stroke goes on.
// - A pen that lands after a resting palm takes over.
// - Unmounting during a stroke neither calls back nor throws.
// - Taps go to the brush even when the outer layer handles tap and double tap, as in the preview
//   area.
// - Stylus mode: finger gestures all go to the outer layer, pen and mouse draw as usual.
// - Leaving the app ends a stroke with the points it has. A canceled pointer waits for
//   StrokeOwnership.leaveWait: the stroke ends the same way if the app is left within that time,
//   and is given up otherwise or when another pointer goes down.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/input/stroke_gestures.dart';

class _Log {
  int viewerStart = 0;
  double viewerScale = 1;
  Offset viewerPan = Offset.zero;
  int outerTap = 0, outerDoubleTap = 0;

  /// Callbacks in order.
  final events = <String>[];
  final starts = <Offset>[];
  final points = <Offset>[];
  final kinds = <PointerDeviceKind>[];
  bool? lastTap;

  /// Position of the pointer-up event of the last onEnd.
  Offset? endAt;

  int count(String what) => events.where((e) => e == what).length;
}

/// The structure of the preview area: an outer GestureDetector with tap and double tap
/// ([outerTaps]), an InteractiveViewer, and the input region of the brush inside. With [panEnabled]
/// false, as while a brush tool is active, one finger does not pan and two still zoom.
Widget _app(
  _Log log, {
  bool penOnly = false,
  bool viewer = true,
  bool outerTaps = false,
  bool panEnabled = true,
  DeviceGestureSettings settings = const DeviceGestureSettings(touchSlop: 8),
}) {
  Widget child = StrokeInputRegion(
    behavior: HitTestBehavior.opaque,
    penOnly: penOnly,
    onStart: (e) {
      log.events.add('start');
      log.starts.add(e.localPosition);
      log.kinds.add(e.kind);
    },
    onPoint: (e) {
      log.events.add('point');
      log.points.add(e.localPosition);
    },
    onConfirmed: () => log.events.add('confirmed'),
    onEnd: (e, {required tap}) {
      log.events.add('end');
      log.lastTap = tap;
      log.endAt = e.localPosition;
    },
    onGiveUp: () => log.events.add('giveUp'),
    child: const SizedBox.expand(),
  );
  if (viewer) {
    child = InteractiveViewer(
      maxScale: 8,
      panEnabled: panEnabled,
      onInteractionStart: (_) => log.viewerStart++,
      onInteractionUpdate: (d) {
        if (d.pointerCount >= 2) log.viewerScale = d.scale;
        log.viewerPan += d.focalPointDelta;
      },
      child: child,
    );
  }
  if (outerTaps) {
    child = GestureDetector(onTap: () => log.outerTap++, onDoubleTap: () => log.outerDoubleTap++, child: child);
  }
  return MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(size: const Size(800, 600), gestureSettings: settings),
      child: child,
    ),
  );
}

Future<void> _drag(WidgetTester tester, TestGesture g, Offset total, {int steps = 20}) async {
  for (var i = 0; i < steps; i++) {
    await g.moveBy(total / steps.toDouble());
    await tester.pump(const Duration(milliseconds: 8));
  }
}

void main() {
  testWidgets('finger: the stroke starts at pointer down where the finger landed, is confirmed once its path exceeds 16, and the outer layer stays still', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
    expect(log.events, ['start'], reason: 'starts at pointer down, unconfirmed');
    expect(log.starts.single, const Offset(200, 300));
    // 3 px per step: at step 5 the path is 15 and not confirmed, at step 6 it is 18 > 16 and
    // confirmed.
    await _drag(tester, g, const Offset(15, 0), steps: 5);
    expect(log.count('confirmed'), 0);
    expect(log.count('point'), 5, reason: 'points are delivered before the confirmation too');
    await _drag(tester, g, const Offset(3, 0), steps: 1);
    expect(log.count('confirmed'), 1);
    // The point of the confirming event is delivered first, then the confirmation.
    expect(log.events.sublist(log.events.length - 2), ['point', 'confirmed']);
    await _drag(tester, g, const Offset(42, 0), steps: 14);
    await g.up();
    await tester.pump();
    expect(log.count('point'), 20, reason: 'one point per move event, none missing');
    expect(log.points.first, const Offset(203, 300));
    expect(log.points.last, const Offset(260, 300));
    expect(log.events.last, 'end');
    expect(log.lastTap, isFalse);
    expect(log.count('giveUp'), 0);
    expect(log.viewerStart, 0, reason: 'the outer layer did not get this pointer');
  });

  testWidgets("the threshold follows the gesture settings of the device: 36 by default, 16 on Android (touch slop 8), the same as the outer layer's, and the inner layer gets there first", (tester) async {
    for (final (settings, slop) in [
      // Platforms without the setting (Windows) use the default: touch slop 18, pan threshold 36.
      (const DeviceGestureSettings(touchSlop: kTouchSlop), 36.0),
      (const DeviceGestureSettings(touchSlop: 8), 16.0),
    ]) {
      final log = _Log();
      await tester.pumpWidget(_app(log, settings: settings));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
      // One step exactly to the threshold does not confirm, since it must be exceeded. One more
      // pixel does.
      await g.moveBy(Offset(slop, 0));
      await tester.pump();
      expect(log.count('confirmed'), 0, reason: 'threshold $slop');
      await g.moveBy(const Offset(1, 0));
      await tester.pump();
      expect(log.count('confirmed'), 1, reason: 'threshold $slop');
      expect(log.viewerStart, 0);
      await g.up();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('the path length counts, so scribbling back and forth with little net movement is confirmed too', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
    for (var i = 0; i < 6; i++) {
      await g.moveBy(Offset(i.isEven ? 4 : -4, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    // A path of 24 px with a net movement of 0.
    expect(log.count('confirmed'), 1);
    expect(log.viewerStart, 0);
    await g.up();
    await tester.pump();
    expect(log.events.last, 'end');
    expect(log.lastTap, isFalse, reason: 'the path exceeds the threshold, so it is not a tap');
  });

  testWidgets('pen: confirmed on down without a threshold; pen and finger can both draw', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus);
    expect(log.events, ['start', 'confirmed'], reason: 'confirmed in the down event itself');
    expect(log.kinds.single, PointerDeviceKind.stylus);
    await _drag(tester, pen, const Offset(60, 0));
    await pen.up();
    await tester.pump();
    expect(log.count('point'), 20);
    expect(log.events.last, 'end');
    expect(log.viewerStart, 0, reason: 'the pen does not pan the picture');

    // The eraser end counts as a pen.
    final eraser = await tester.startGesture(
      const Offset(100, 100),
      kind: PointerDeviceKind.invertedStylus,
      pointer: 3,
    );
    expect(log.events.sublist(log.events.length - 2), ['start', 'confirmed']);
    await eraser.up();
    await tester.pump();

    // A finger can draw too, since stylus mode is off here.
    final finger = await tester.startGesture(const Offset(300, 300), kind: PointerDeviceKind.touch, pointer: 5);
    await _drag(tester, finger, const Offset(60, 0));
    await finger.up();
    await tester.pump();
    expect(log.count('start'), 3);
    expect(log.count('end'), 3);
    expect(log.viewerStart, 0);
  });

  testWidgets('pen only: the pen is accepted on down, while fingers stay out of the inner arena and the outer layer starts at once', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log, penOnly: true));
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus);
    expect(log.events, ['start', 'confirmed']);
    await _drag(tester, pen, const Offset(60, 0));
    await pen.up();
    await tester.pump();
    expect(log.viewerStart, 0);
    final n = log.events.length;
    final finger = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 5);
    await tester.pump();
    await _drag(tester, finger, const Offset(60, 0));
    expect(log.events.length, n, reason: 'a finger does not draw');
    expect(log.viewerStart, 1, reason: 'the outer layer gets the finger');
    await finger.up();
    await tester.pump();

    // A finger (palm) that lands while the pen draws is swallowed and the outer layer stays still.
    final pen2 = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 6);
    await _drag(tester, pen2, const Offset(20, 0), steps: 5);
    final palm = await tester.startGesture(const Offset(500, 400), kind: PointerDeviceKind.touch, pointer: 7);
    await _drag(tester, palm, const Offset(40, 10));
    expect(log.viewerStart, 1, reason: 'the palm does not pan the picture while the pen draws');
    await _drag(tester, pen2, const Offset(20, 0), steps: 5);
    await palm.up();
    await pen2.up();
    await tester.pump();
    expect(log.events.last, 'end');
    expect(log.count('giveUp'), 0);
  });

  testWidgets('a second finger before the confirmation: the stroke is given up without a trace, and the outer layer gets both fingers and can zoom', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(300, 300), kind: PointerDeviceKind.touch, pointer: 4);
    await _drag(tester, g, const Offset(4, 0), steps: 2);
    expect(log.events, ['start', 'point', 'point']);
    final h = await tester.startGesture(const Offset(400, 300), kind: PointerDeviceKind.touch, pointer: 6);
    await tester.pump();
    expect(log.events.last, 'giveUp');
    final n = log.events.length;
    for (var i = 0; i < 20; i++) {
      await g.moveBy(const Offset(-4, 0));
      await h.moveBy(const Offset(4, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(log.events.length, n, reason: 'after giving up, no event of either pointer reaches the brush');
    expect(log.count('confirmed'), 0);
    expect(log.count('end'), 0, reason: 'the pinch left no stroke');
    expect(log.viewerStart, 1);
    expect(log.viewerScale, greaterThan(1.5));
    await g.up();
    await h.up();
    await tester.pump();
    expect(log.events.length, n);

    // The next stroke works as usual.
    final again = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 8);
    expect(log.events.last, 'start');
    await again.up();
    await tester.pump();
    expect(log.events.last, 'end');
  });

  testWidgets('a finger that lands after the confirmation is swallowed: the stroke goes on, the outer layer stays still, and no half stroke is committed', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
    await _drag(tester, g, const Offset(24, 0), steps: 12);
    expect(log.count('confirmed'), 1);
    final g2 = await tester.startGesture(const Offset(400, 300), kind: PointerDeviceKind.touch, pointer: 2);
    await _drag(tester, g2, const Offset(80, 0));
    expect(log.viewerStart, 0, reason: 'other fingers are swallowed while painting');
    expect(log.count('giveUp'), 0);
    expect(log.count('end'), 0, reason: 'a second finger does not end the stroke');
    expect(log.count('point'), 12, reason: 'moves of the second finger are not points of this stroke');
    // The stroke goes on.
    await _drag(tester, g, const Offset(24, 0), steps: 12);
    expect(log.count('point'), 24);
    await g2.up();
    await tester.pump();
    expect(log.count('end'), 0);
    await g.up();
    await tester.pump();
    expect(log.count('end'), 1);
    expect(log.events.last, 'end');
    expect(log.viewerStart, 0);
  });

  testWidgets('a tap is confirmed on release and is a stroke with one point', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 3);
    await tester.pump(const Duration(milliseconds: 40));
    expect(log.events, ['start']);
    await g.up();
    await tester.pump();
    expect(log.events, ['start', 'confirmed', 'end']);
    expect(log.lastTap, isTrue);
    expect(log.count('point'), 0, reason: 'the up event is not a point');
    expect(log.viewerStart, 0);

    // The same after holding still for long: there is no long-press timeout.
    final log2 = _Log();
    await tester.pumpWidget(_app(log2));
    final h = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 4);
    await tester.pump(const Duration(seconds: 2));
    await h.up();
    await tester.pump();
    expect(log2.events, ['start', 'confirmed', 'end']);
  });

  testWidgets('a canceled pointer discards its stroke, confirmed or not', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    var g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
    await _drag(tester, g, const Offset(6, 0), steps: 3);
    await g.cancel();
    await tester.pump();
    await tester.pump(StrokeOwnership.leaveWait); // A canceled stroke is discarded only after this wait, in case the app is being left.
    expect(log.events, ['start', 'point', 'point', 'point', 'giveUp']);

    log.events.clear();
    g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 2);
    await _drag(tester, g, const Offset(40, 0), steps: 10);
    expect(log.count('confirmed'), 1);
    await g.cancel();
    await tester.pump();
    await tester.pump(StrokeOwnership.leaveWait); // A canceled stroke is discarded only after this wait, in case the app is being left.
    expect(log.events.last, 'giveUp');
    expect(log.count('end'), 0);

    // The same for a pen.
    log.events.clear();
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 3);
    await _drag(tester, pen, const Offset(40, 0), steps: 10);
    await pen.cancel();
    await tester.pump();
    await tester.pump(StrokeOwnership.leaveWait); // A canceled stroke is discarded only after this wait, in case the app is being left.
    expect(log.events.first, 'start');
    expect(log.events.last, 'giveUp');
    expect(log.count('end'), 0);

    // The next stroke after a cancel works as usual.
    final next = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 4);
    await next.up();
    await tester.pump();
    expect(log.events.sublist(log.events.length - 3), ['start', 'confirmed', 'end']);
  });

  testWidgets('mouse: a threshold of 2 logical pixels, left button only', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.mouse, pointer: 1);
    expect(log.events, ['start']);
    await g.moveBy(const Offset(1.5, 0));
    await tester.pump();
    expect(log.count('confirmed'), 0);
    await g.moveBy(const Offset(1.5, 0));
    await tester.pump();
    expect(log.count('confirmed'), 1);
    await _drag(tester, g, const Offset(40, 0), steps: 10);
    await g.up();
    await tester.pump();
    expect(log.count('point'), 12);
    expect(log.events.last, 'end');
    expect(log.viewerStart, 0);

    // The right button does not draw.
    final n = log.events.length;
    final right = await tester.startGesture(
      const Offset(200, 300),
      kind: PointerDeviceKind.mouse,
      pointer: 2,
      buttons: kSecondaryMouseButton,
    );
    await _drag(tester, right, const Offset(40, 0), steps: 10);
    await right.up();
    await tester.pump();
    expect(log.events.length, n);
  });

  testWidgets("a pen that lands after an unconfirmed palm: the palm's stroke is given up and the pen's starts", (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final palm = await tester.startGesture(const Offset(500, 400), kind: PointerDeviceKind.touch, pointer: 1);
    await _drag(tester, palm, const Offset(4, 2), steps: 2);
    expect(log.events, ['start', 'point', 'point']);
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 2);
    expect(log.events.sublist(3), ['giveUp', 'start', 'confirmed']);
    expect(log.starts.last, const Offset(200, 300));
    final pointsBefore = log.count('point');
    await _drag(tester, palm, const Offset(10, 5), steps: 5);
    expect(log.count('point'), pointsBefore, reason: "moves of the palm do not enter the pen's stroke");
    await _drag(tester, pen, const Offset(40, 0), steps: 10);
    expect(log.count('point'), pointsBefore + 10);
    await palm.up();
    await tester.pump();
    expect(log.count('end'), 0);
    await pen.up();
    await tester.pump();
    expect(log.events.last, 'end');
    expect(log.count('giveUp'), 1);
    // The palm's pointer is swallowed, not released to the outer layer. There the scale recognizer
    // would accept the pen's pointer and be rejected at once, and its next update would have a
    // scale of 0: InteractiveViewer asserts in debug builds and zooms out fully in release builds.
    expect(log.viewerStart, 0, reason: 'the palm did not pan or zoom the picture');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a pen that lands after a finger stroke is confirmed is swallowed, since there is one stroke at a time', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final finger = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
    await _drag(tester, finger, const Offset(24, 0), steps: 12);
    expect(log.count('confirmed'), 1);
    final pen = await tester.startGesture(const Offset(400, 300), kind: PointerDeviceKind.stylus, pointer: 2);
    await _drag(tester, pen, const Offset(40, 0), steps: 10);
    expect(log.count('start'), 1);
    expect(log.count('point'), 12);
    await pen.up();
    await finger.up();
    await tester.pump();
    expect(log.count('end'), 1);
    expect(log.viewerStart, 0);
  });

  testWidgets('unmounting during a stroke: no callback, no error, and later pointer events go nowhere', (tester) async {
    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
      for (final confirm in [false, true]) {
        final log = _Log();
        await tester.pumpWidget(_app(log));
        final g = await tester.startGesture(const Offset(200, 300), kind: kind);
        await _drag(tester, g, Offset(confirm ? 40 : 4, 0), steps: 4);
        final n = log.events.length;
        await tester.pumpWidget(const SizedBox());
        expect(tester.takeException(), isNull);
        await g.moveBy(const Offset(10, 0));
        await g.up();
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(log.events.length, n, reason: '$kind confirm=$confirm: no callback after unmounting (the caller cleans up in its own dispose)');
      }
    }
  });

  testWidgets('without an outer layer (alone in the arena) a stroke is confirmed right after pointer down', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log, viewer: false));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(log.events, ['start', 'confirmed']);
    await g.moveBy(const Offset(2, 0));
    await g.up();
    await tester.pump();
    expect(log.events, ['start', 'confirmed', 'point', 'end']);
    expect(log.lastTap, isTrue, reason: 'a path below the threshold still counts as a tap');
  });

  testWidgets('with tap and double tap on the outer layer, as in the preview area, a tap goes to the brush and ends at once without waiting for a double tap', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log, outerTaps: true, panEnabled: false));
    var g = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 1);
    await tester.pump(const Duration(milliseconds: 30));
    await g.up();
    await tester.pump();
    expect(log.events, ['start', 'confirmed', 'end'], reason: 'a stroke as soon as it is released, without waiting 300 ms');
    // Another tap soon after is a second stroke, not a double tap.
    await tester.pump(const Duration(milliseconds: 60));
    g = await tester.startGesture(const Offset(102, 100), kind: PointerDeviceKind.touch, pointer: 2);
    await tester.pump(const Duration(milliseconds: 30));
    await g.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.count('end'), 2);
    expect(log.outerTap, 0);
    expect(log.outerDoubleTap, 0);
    // A drag goes to the brush too: the preview area does not pan with one finger while a brush
    // tool is active.
    g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 3);
    await _drag(tester, g, const Offset(60, 0));
    await g.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.count('end'), 3);
    expect(log.viewerStart, 0);
    expect(log.viewerPan, Offset.zero);
  });

  testWidgets('stylus mode: one-finger drags and pinches go to the outer layer (pan, zoom) and do not draw; the pen draws on down and the mouse as usual', (tester) async {
    final log = _Log();
    // In stylus mode the preview area pans with one finger as usual (panEnabled is true).
    await tester.pumpWidget(_app(log, penOnly: true));
    final f = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
    await tester.pump();
    await _drag(tester, f, const Offset(60, 20));
    await f.up();
    await tester.pump();
    expect(log.events, isEmpty, reason: 'a finger does not draw');
    expect(log.viewerStart, 1, reason: 'a one-finger drag pans the outer layer');
    expect(log.viewerPan.dx, greaterThan(50));

    final a = await tester.startGesture(const Offset(300, 300), kind: PointerDeviceKind.touch, pointer: 2);
    final b = await tester.startGesture(const Offset(400, 300), kind: PointerDeviceKind.touch, pointer: 3);
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      await a.moveBy(const Offset(-4, 0));
      await b.moveBy(const Offset(4, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await a.up();
    await b.up();
    await tester.pump();
    expect(log.events, isEmpty, reason: 'a pinch does not draw');
    expect(log.viewerStart, greaterThan(1));
    expect(log.viewerScale, greaterThan(1.5));
    final starts = log.viewerStart;

    // Pen: confirmed on down.
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 4);
    expect(log.events, ['start', 'confirmed']);
    await _drag(tester, pen, const Offset(40, 0), steps: 10);
    await pen.up();
    await tester.pump();
    expect(log.events.last, 'end');
    expect(log.count('point'), 10);

    // Mouse: as usual with a threshold of 2 logical pixels, and the outer layer stays still.
    log.events.clear();
    final m = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.mouse, pointer: 5);
    expect(log.events, ['start']);
    await m.moveBy(const Offset(3, 0));
    await tester.pump();
    expect(log.count('confirmed'), 1);
    await _drag(tester, m, const Offset(30, 0), steps: 6);
    await m.up();
    await tester.pump();
    expect(log.events.last, 'end');
    expect(log.viewerStart, starts, reason: 'strokes of the pen and the mouse did not reach the outer layer');
  });

  testWidgets('stylus mode with tap and double tap on the outer layer: finger taps and double taps go there without drawing, a pen tap is a stroke', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log, penOnly: true, outerTaps: true));
    await tester.tapAt(const Offset(200, 300));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(const Offset(202, 300));
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.outerDoubleTap, 1, reason: 'the double tap reaches the outer layer (in the preview area it resets the zoom)');
    expect(log.events, isEmpty, reason: 'no point left behind');
    await tester.tapAt(const Offset(100, 100));
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.outerTap, 1);
    expect(log.events, isEmpty);

    final pen = await tester.startGesture(const Offset(150, 150), kind: PointerDeviceKind.stylus, pointer: 9);
    await pen.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.events, ['start', 'confirmed', 'end']);
    expect(log.lastTap, isTrue);
    expect(log.outerTap, 1, reason: 'a pen tap goes to the brush');
    expect(log.outerDoubleTap, 1);
  });

  group('leaving the app', () {
    /// Leaves or returns to the app. Tests end in resumed.
    Future<void> lifecycle(WidgetTester tester, AppLifecycleState state) async {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }

    testWidgets('leaving ends a confirmed stroke at once with the points it has (onEnd, with an up event at the last point), and later events of that pointer are ignored', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      final log = _Log();
      await tester.pumpWidget(_app(log));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
      await _drag(tester, g, const Offset(40, 0), steps: 10);
      expect(log.count('confirmed'), 1);
      await lifecycle(tester, AppLifecycleState.inactive);
      expect(log.events.last, 'end');
      expect(log.lastTap, isFalse);
      expect(log.endAt, const Offset(240, 300), reason: 'the up event is placed on the last point and is not a new point');
      expect(log.count('point'), 10);
      // As with the notification shade: after returning, the pointer still sends move and up, which
      // are ignored.
      await lifecycle(tester, AppLifecycleState.resumed);
      final n = log.events.length;
      await _drag(tester, g, const Offset(30, 0), steps: 5);
      await g.up();
      await tester.pump();
      expect(log.events.length, n, reason: 'after leaving, no event of this pointer reaches the brush');
      expect(log.viewerStart, 0, reason: 'the outer layer did not get it either');
      // The next pointer down works as usual.
      final h = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 2);
      await _drag(tester, h, const Offset(40, 0), steps: 10);
      await h.up();
      await tester.pump();
      expect(log.events.sublist(n).first, 'start');
      expect(log.count('start'), 2);
      expect(log.events.last, 'end');
      expect(log.endAt, const Offset(140, 100));
    });

    testWidgets('leaving confirms an unconfirmed finger stroke like a release and ends it as a tap, and the same goes for a pen stroke', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      final log = _Log();
      await tester.pumpWidget(_app(log));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
      await _drag(tester, g, const Offset(6, 0), steps: 3);
      expect(log.count('confirmed'), 0);
      await lifecycle(tester, AppLifecycleState.hidden);
      expect(log.events, ['start', 'point', 'point', 'point', 'confirmed', 'end']);
      expect(log.lastTap, isTrue);
      await _drag(tester, g, const Offset(40, 0), steps: 10);
      await g.up();
      await tester.pump();
      expect(log.viewerStart, 0, reason: 'the pointer belongs to the brush, so the outer layer cannot pan with it');
      expect(log.count('point'), 3);

      await lifecycle(tester, AppLifecycleState.resumed);
      log.events.clear();
      final pen = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.stylus, pointer: 5);
      await _drag(tester, pen, const Offset(20, 0), steps: 4);
      await lifecycle(tester, AppLifecycleState.inactive);
      expect(log.events, ['start', 'confirmed', 'point', 'point', 'point', 'point', 'end']);
      await pen.up();
      await tester.pump();
      expect(log.count('end'), 1);
    });

    testWidgets('a cancel without leaving the app waits for leaveWait without any callback, then gives the stroke up', (tester) async {
      final log = _Log();
      await tester.pumpWidget(_app(log));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
      await _drag(tester, g, const Offset(40, 0), steps: 10);
      final n = log.events.length;
      await g.cancel();
      await tester.pump(StrokeOwnership.leaveWait - const Duration(milliseconds: 10));
      expect(log.events.length, n, reason: 'still waiting, the picture stays still');
      await tester.pump(const Duration(milliseconds: 10));
      expect(log.events.last, 'giveUp');
      expect(log.count('end'), 0);
    });

    testWidgets('leaving within leaveWait after a cancel ends the stroke with the points it has; leaving later finds it given up', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
        final log = _Log();
        await tester.pumpWidget(_app(log));
        final g = await tester.startGesture(const Offset(200, 300), kind: kind);
        await _drag(tester, g, const Offset(40, 0), steps: 10);
        await g.cancel();
        await tester.pump(const Duration(milliseconds: 60));
        await lifecycle(tester, AppLifecycleState.inactive);
        expect(log.events.last, 'end', reason: '$kind');
        expect(log.count('giveUp'), 0);
        expect(log.count('point'), 10);
        await tester.pump(const Duration(seconds: 1));
        expect(log.count('giveUp'), 0, reason: '$kind: the wait timer has been canceled');
        await lifecycle(tester, AppLifecycleState.resumed);
        await tester.pumpWidget(const SizedBox());
      }
      // Canceled before the confirmation, then left: confirmed like a release.
      final log = _Log();
      await tester.pumpWidget(_app(log));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
      await _drag(tester, g, const Offset(4, 0), steps: 2);
      await g.cancel();
      await tester.pump(const Duration(milliseconds: 30));
      await lifecycle(tester, AppLifecycleState.inactive);
      expect(log.events, ['start', 'point', 'point', 'confirmed', 'end']);
      expect(log.lastTap, isTrue);
      await lifecycle(tester, AppLifecycleState.resumed);

      // Left after leaveWait: already given up, so there is nothing to end.
      log.events.clear();
      final h = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 9);
      await _drag(tester, h, const Offset(40, 0), steps: 10);
      await h.cancel();
      await tester.pump(StrokeOwnership.leaveWait);
      await lifecycle(tester, AppLifecycleState.inactive);
      expect(log.events.last, 'giveUp');
      expect(log.count('end'), 0);
    });

    testWidgets('a pointer down after a cancel gives that stroke up at once and starts a new one as usual, also when it is a finger outside the arena in stylus mode', (tester) async {
      for (final penOnly in [false, true]) {
        final log = _Log();
        await tester.pumpWidget(_app(log, penOnly: penOnly));
        final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 1);
        await _drag(tester, pen, const Offset(40, 0), steps: 10);
        await pen.cancel();
        await tester.pump(const Duration(milliseconds: 20));
        final n = log.events.length;
        final finger = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 2);
        expect(log.events[n], 'giveUp', reason: 'penOnly=$penOnly: given up at that pointer down');
        expect(log.events.sublist(n + 1), penOnly ? isEmpty : ['start'], reason: 'penOnly=$penOnly');
        await finger.up();
        await tester.pump(const Duration(seconds: 1));
        expect(log.count('giveUp'), 1);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('unmounting after a cancel does not call back, and leaving the app without a stroke in progress does nothing', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      final log = _Log();
      await tester.pumpWidget(_app(log));
      await lifecycle(tester, AppLifecycleState.inactive);
      await lifecycle(tester, AppLifecycleState.resumed);
      expect(log.events, isEmpty);
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
      await _drag(tester, g, const Offset(40, 0), steps: 10);
      await g.cancel();
      await tester.pump();
      final n = log.events.length;
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      await lifecycle(tester, AppLifecycleState.inactive);
      expect(log.events.length, n);
      expect(tester.takeException(), isNull);
    });
  });
}
