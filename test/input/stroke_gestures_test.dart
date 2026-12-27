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

import 'package:e4pix/input/stroke_gestures.dart';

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
  testWidgets('① 手指：点从落下那一刻起，起点是落点；路程过阈值（16）才认定；外层不动', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
    expect(log.events, ['start'], reason: '落下那一刻就开始（待定）');
    expect(log.starts.single, const Offset(200, 300));
    // 3 px per step: at step 5 the path is 15 and not confirmed, at step 6 it is 18 > 16 and
    // confirmed.
    await _drag(tester, g, const Offset(15, 0), steps: 5);
    expect(log.count('confirmed'), 0);
    expect(log.count('point'), 5, reason: '没认定的时候点也照常交出来');
    await _drag(tester, g, const Offset(3, 0), steps: 1);
    expect(log.count('confirmed'), 1);
    // The point of the confirming event is delivered first, then the confirmation.
    expect(log.events.sublist(log.events.length - 2), ['point', 'confirmed']);
    await _drag(tester, g, const Offset(42, 0), steps: 14);
    await g.up();
    await tester.pump();
    expect(log.count('point'), 20, reason: '每个移动事件一个点，一个不少');
    expect(log.points.first, const Offset(203, 300));
    expect(log.points.last, const Offset(260, 300));
    expect(log.events.last, 'end');
    expect(log.lastTap, isFalse);
    expect(log.count('giveUp'), 0);
    expect(log.viewerStart, 0, reason: '外层没有拿到这个指针');
  });

  testWidgets('① 补：阈值跟着设备的手势设置走：默认 36，Android（touch slop 8）16——与外层同一个值，里层先到', (tester) async {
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
      expect(log.count('confirmed'), 0, reason: '阈值 $slop');
      await g.moveBy(const Offset(1, 0));
      await tester.pump();
      expect(log.count('confirmed'), 1, reason: '阈值 $slop');
      expect(log.viewerStart, 0);
      await g.up();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('① 补：路程按走过的长度算，来回画（净位移小）也认定', (tester) async {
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
    expect(log.lastTap, isFalse, reason: '路程过了阈值，不是点一下');
  });

  testWidgets('② 笔：落下即认定，没有阈值；笔和手指都能画', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus);
    expect(log.events, ['start', 'confirmed'], reason: '落下的那一个事件里就认定');
    expect(log.kinds.single, PointerDeviceKind.stylus);
    await _drag(tester, pen, const Offset(60, 0));
    await pen.up();
    await tester.pump();
    expect(log.count('point'), 20);
    expect(log.events.last, 'end');
    expect(log.viewerStart, 0, reason: '笔不平移画面');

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

  testWidgets('② 只有笔能画：笔落下即归里层；手指不进里层的竞技场，外层马上开始', (tester) async {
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
    expect(log.events.length, n, reason: '手指不画');
    expect(log.viewerStart, 1, reason: '外层拿到手指');
    await finger.up();
    await tester.pump();

    // A finger (palm) that lands while the pen draws is swallowed and the outer layer stays still.
    final pen2 = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 6);
    await _drag(tester, pen2, const Offset(20, 0), steps: 5);
    final palm = await tester.startGesture(const Offset(500, 400), kind: PointerDeviceKind.touch, pointer: 7);
    await _drag(tester, palm, const Offset(40, 10));
    expect(log.viewerStart, 1, reason: '笔在画的时候手掌不平移画面');
    await _drag(tester, pen2, const Offset(20, 0), steps: 5);
    await palm.up();
    await pen2.up();
    await tester.pump();
    expect(log.events.last, 'end');
    expect(log.count('giveUp'), 0);
  });

  testWidgets('③ 认定之前第二根手指落下：放弃，外层拿到两根手指能缩放，不留笔画', (tester) async {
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
    expect(log.events.length, n, reason: '放弃之后这两个指针的事件都不再交给画笔');
    expect(log.count('confirmed'), 0);
    expect(log.count('end'), 0, reason: '捏合没有留下笔画');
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

  testWidgets('③ 认定之后落下的手指被吃掉：这一笔继续，外层不动，半笔不提交', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
    await _drag(tester, g, const Offset(24, 0), steps: 12);
    expect(log.count('confirmed'), 1);
    final g2 = await tester.startGesture(const Offset(400, 300), kind: PointerDeviceKind.touch, pointer: 2);
    await _drag(tester, g2, const Offset(80, 0));
    expect(log.viewerStart, 0, reason: '画着的时候别的手指被吃掉');
    expect(log.count('giveUp'), 0);
    expect(log.count('end'), 0, reason: '第二根手指落下不结束这一笔（原来是把半笔提交）');
    expect(log.count('point'), 12, reason: '第二根手指的移动不是这一笔的点');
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

  testWidgets('④ 点一下：抬起时认定，是一笔（只有落点）', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log));
    final g = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 3);
    await tester.pump(const Duration(milliseconds: 40));
    expect(log.events, ['start']);
    await g.up();
    await tester.pump();
    expect(log.events, ['start', 'confirmed', 'end']);
    expect(log.lastTap, isTrue);
    expect(log.count('point'), 0, reason: '抬起的事件不是一个点');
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

  testWidgets('⑤ 指针被取消：待定的、认定了的一笔都不作数', (tester) async {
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

  testWidgets('⑥ 鼠标：阈值 2 逻辑像素；只认左键', (tester) async {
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

  testWidgets('⑦ 手掌先落（还没认定），笔后到：手掌的那一笔放弃，笔的这一笔开始', (tester) async {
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
    expect(log.count('point'), pointsBefore, reason: '手掌的移动不进笔的这一笔');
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
    expect(log.viewerStart, 0, reason: '手掌没有平移 / 缩放画面');
    expect(tester.takeException(), isNull);
  });

  testWidgets('⑦ 补：手指的一笔已经认定之后落下的笔被吃掉（一次只有一笔）', (tester) async {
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

  testWidgets('⑧ 一笔中途控件被卸载：不回调，不抛异常；指针之后的事件没有去处', (tester) async {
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
        expect(log.events.length, n, reason: '$kind confirm=$confirm：卸载之后没有回调（调用方在自己的 dispose 里收尾）');
      }
    }
  });

  testWidgets('⑨ 没有外层（竞技场里只有自己）：落下之后马上认定', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log, viewer: false));
    final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(log.events, ['start', 'confirmed']);
    await g.moveBy(const Offset(2, 0));
    await g.up();
    await tester.pump();
    expect(log.events, ['start', 'confirmed', 'point', 'end']);
    expect(log.lastTap, isTrue, reason: '路程没过阈值仍然算点一下');
  });

  testWidgets('⑨ 外层有点击 / 双击（预览区的结构）：点一下归画笔，马上结束，不等双击的超时', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log, outerTaps: true, panEnabled: false));
    var g = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 1);
    await tester.pump(const Duration(milliseconds: 30));
    await g.up();
    await tester.pump();
    expect(log.events, ['start', 'confirmed', 'end'], reason: '抬起时就是一笔，不等 300 ms');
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

  testWidgets('⑩ 触控笔模式：手指单指拖动、双指捏合交给外层（平移、缩放），都不画；笔落下即画；鼠标照常画', (tester) async {
    final log = _Log();
    // In stylus mode the preview area pans with one finger as usual (panEnabled is true).
    await tester.pumpWidget(_app(log, penOnly: true));
    final f = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
    await tester.pump();
    await _drag(tester, f, const Offset(60, 20));
    await f.up();
    await tester.pump();
    expect(log.events, isEmpty, reason: '手指不画');
    expect(log.viewerStart, 1, reason: '单指拖动交给外层平移');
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
    expect(log.events, isEmpty, reason: '捏合不画');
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
    expect(log.viewerStart, starts, reason: '笔、鼠标的笔画没有交给外层');
  });

  testWidgets('⑩ 补：触控笔模式、外层有点击 / 双击：手指双击、点一下落到外层，不画；笔点一下是一笔', (tester) async {
    final log = _Log();
    await tester.pumpWidget(_app(log, penOnly: true, outerTaps: true));
    await tester.tapAt(const Offset(200, 300));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(const Offset(202, 300));
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.outerDoubleTap, 1, reason: '双击落到外层（预览区：放大时复位）');
    expect(log.events, isEmpty, reason: '不留点');
    await tester.tapAt(const Offset(100, 100));
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.outerTap, 1);
    expect(log.events, isEmpty);

    final pen = await tester.startGesture(const Offset(150, 150), kind: PointerDeviceKind.stylus, pointer: 9);
    await pen.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.events, ['start', 'confirmed', 'end']);
    expect(log.lastTap, isTrue);
    expect(log.outerTap, 1, reason: '笔点一下归画笔');
    expect(log.outerDoubleTap, 1);
  });

  group('⑪ 离开应用', () {
    /// Leaves or returns to the app. Tests end in resumed.
    Future<void> lifecycle(WidgetTester tester, AppLifecycleState state) async {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }

    testWidgets('离开：认定了的一笔马上按已有的点结束（onEnd，补的抬起在最后一个点上）；之后这个指针的事件都不算', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      final log = _Log();
      await tester.pumpWidget(_app(log));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
      await _drag(tester, g, const Offset(40, 0), steps: 10);
      expect(log.count('confirmed'), 1);
      await lifecycle(tester, AppLifecycleState.inactive);
      expect(log.events.last, 'end');
      expect(log.lastTap, isFalse);
      expect(log.endAt, const Offset(240, 300), reason: '抬起补在最后一个点上，不是新的点');
      expect(log.count('point'), 10);
      // As with the notification shade: after returning, the pointer still sends move and up, which
      // are ignored.
      await lifecycle(tester, AppLifecycleState.resumed);
      final n = log.events.length;
      await _drag(tester, g, const Offset(30, 0), steps: 5);
      await g.up();
      await tester.pump();
      expect(log.events.length, n, reason: '离开之后这个指针的事件不再交给画笔');
      expect(log.viewerStart, 0, reason: '外层也没有拿到它');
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

    testWidgets('离开：没认定的一笔（手指路程没过阈值）和抬起一样，这时认定、按点一下结束；笔的一笔同样', (tester) async {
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
      expect(log.viewerStart, 0, reason: '这个指针归了画笔：外层的平移拿不到它');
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

    testWidgets('取消（没有离开）：等 leaveWait，期间什么都不回调，之后放弃', (tester) async {
      final log = _Log();
      await tester.pumpWidget(_app(log));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 1);
      await _drag(tester, g, const Offset(40, 0), steps: 10);
      final n = log.events.length;
      await g.cancel();
      await tester.pump(StrokeOwnership.leaveWait - const Duration(milliseconds: 10));
      expect(log.events.length, n, reason: '还在等：画面不动');
      await tester.pump(const Duration(milliseconds: 10));
      expect(log.events.last, 'giveUp');
      expect(log.count('end'), 0);
    });

    testWidgets('先取消后离开（在 leaveWait 之内）：按已有的点结束；取消之后过了 leaveWait 才离开：已经放弃', (tester) async {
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
        expect(log.count('giveUp'), 0, reason: '$kind：等的计时已经撤掉');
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

    testWidgets('取消之后又有落下：那一笔马上放弃，新的一笔照常（笔模式下手指落下不进竞技场也算）', (tester) async {
      for (final penOnly in [false, true]) {
        final log = _Log();
        await tester.pumpWidget(_app(log, penOnly: penOnly));
        final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 1);
        await _drag(tester, pen, const Offset(40, 0), steps: 10);
        await pen.cancel();
        await tester.pump(const Duration(milliseconds: 20));
        final n = log.events.length;
        final finger = await tester.startGesture(const Offset(100, 100), kind: PointerDeviceKind.touch, pointer: 2);
        expect(log.events[n], 'giveUp', reason: 'penOnly=$penOnly：落下的那一刻就放弃');
        expect(log.events.sublist(n + 1), penOnly ? isEmpty : ['start'], reason: 'penOnly=$penOnly');
        await finger.up();
        await tester.pump(const Duration(seconds: 1));
        expect(log.count('giveUp'), 1);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('取消之后控件被卸载：不再回调；离开时没有正在画的笔：什么都不发生', (tester) async {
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
