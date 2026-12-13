// 一笔归谁（阶段 7a）：StrokeInputRegion + 两个识别器，放在 InteractiveViewer 里面，合成指针事件。
//
// S7 的原型（docs/plan/spikes/probes/7/s7_arena_test.dart.txt）的三组搬过来，带 Android 的手势设置（系统的 touch slop
// 8 逻辑像素 → 平移阈值 16；不设的话里层是默认的 36，外层的 InteractiveViewer 先赢——平板上就是这样）：
//   ① 里层赢、点从落下那一刻起、起点是落点；
//   ② 笔落下即归里层；只有笔能画时手指不进里层的竞技场，外层马上开始；
//   ③ 认定之前第二根手指落下 → 放弃、外层能缩放、不留笔画；认定之后落下的手指被吃掉，这一笔继续；
//   ④ 点一下是一笔（一个点）；⑤ 指针被取消：这一笔不作数；⑥ 鼠标；⑦ 手掌先落、笔后到；
//   ⑧ 一笔中途控件被卸载：不回调、不抛异常；⑨ 外层有点击 / 双击（预览区的结构）时点一下仍然归画笔；
//   ⑩ 触控笔模式（预览区单指照常平移）：手指拖动、捏合、点击、双击都落到外层，不画；笔落下即画；鼠标照常画；
//   ⑪ 离开应用（生命周期不再是 resumed）：正在画的一笔按已有的点结束，之后这个指针的事件都不算；指针被系统取消时等
//      StrokeOwnership.leaveWait：等到离开就按已有的点结束，没等到、或者这期间又有落下就放弃。

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/input/stroke_gestures.dart';

class _Log {
  int viewerStart = 0;
  double viewerScale = 1;
  Offset viewerPan = Offset.zero;
  int outerTap = 0, outerDoubleTap = 0;

  /// 按次序记下的回调
  final events = <String>[];
  final starts = <Offset>[];
  final points = <Offset>[];
  final kinds = <PointerDeviceKind>[];
  bool? lastTap;

  /// 最后一次 onEnd 的抬起事件的位置
  Offset? endAt;

  int count(String what) => events.where((e) => e == what).length;
}

/// 预览区的结构：外层一个带点击 / 双击的 GestureDetector（[outerTaps]），里面 InteractiveViewer，再里面是画笔的输入区域。
/// [panEnabled] = false：画笔工具激活时预览区就是这样（单指不平移，双指缩放照常）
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
    // 每步 3 px：第 5 步路程 15，还没认定；第 6 步 18 > 16，认定
    await _drag(tester, g, const Offset(15, 0), steps: 5);
    expect(log.count('confirmed'), 0);
    expect(log.count('point'), 5, reason: '没认定的时候点也照常交出来');
    await _drag(tester, g, const Offset(3, 0), steps: 1);
    expect(log.count('confirmed'), 1);
    // 认定的那个事件的点先交出去，再认定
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
      // 没有这个设置的平台（Windows）：框架的默认值，touch slop 18 → 平移阈值 36
      (const DeviceGestureSettings(touchSlop: kTouchSlop), 36.0),
      (const DeviceGestureSettings(touchSlop: 8), 16.0),
    ]) {
      final log = _Log();
      await tester.pumpWidget(_app(log, settings: settings));
      final g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch);
      // 一步走到阈值：不认定（判据是「超过」）；再走 1 px：认定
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
    // 走了 24 px，净位移 0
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

    // 橡皮端按笔处理
    final eraser = await tester.startGesture(
      const Offset(100, 100),
      kind: PointerDeviceKind.invertedStylus,
      pointer: 3,
    );
    expect(log.events.sublist(log.events.length - 2), ['start', 'confirmed']);
    await eraser.up();
    await tester.pump();

    // 手指也能画（这一步没有「触控笔模式」）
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

    // 笔在画的时候落下的手指（手掌）被吃掉，外层不动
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

    // 之后的一笔照常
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
    // 这一笔接着画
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

    // 按住不动很久再抬起，也一样（没有长按超时）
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
    await tester.pump(StrokeOwnership.leaveWait); // 取消之后等这么久看是不是离开应用，才作废
    expect(log.events, ['start', 'point', 'point', 'point', 'giveUp']);

    log.events.clear();
    g = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.touch, pointer: 2);
    await _drag(tester, g, const Offset(40, 0), steps: 10);
    expect(log.count('confirmed'), 1);
    await g.cancel();
    await tester.pump();
    await tester.pump(StrokeOwnership.leaveWait); // 取消之后等这么久看是不是离开应用，才作废
    expect(log.events.last, 'giveUp');
    expect(log.count('end'), 0);

    // 笔也一样
    log.events.clear();
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 3);
    await _drag(tester, pen, const Offset(40, 0), steps: 10);
    await pen.cancel();
    await tester.pump();
    await tester.pump(StrokeOwnership.leaveWait); // 取消之后等这么久看是不是离开应用，才作废
    expect(log.events.first, 'start');
    expect(log.events.last, 'giveUp');
    expect(log.count('end'), 0);

    // 取消之后下一笔照常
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

    // 右键不画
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
    // 手掌的指针被吃掉，没有让给外层：让给外层的话，外层的缩放识别器先收下笔的指针、马上又被拒绝，
    // 下一次更新的缩放比例是 0（调试构建里 InteractiveViewer 断言失败，正式构建里画面缩到最小）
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
    // 很快再点一下：是第二笔，不是双击
    await tester.pump(const Duration(milliseconds: 60));
    g = await tester.startGesture(const Offset(102, 100), kind: PointerDeviceKind.touch, pointer: 2);
    await tester.pump(const Duration(milliseconds: 30));
    await g.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(log.count('end'), 2);
    expect(log.outerTap, 0);
    expect(log.outerDoubleTap, 0);
    // 拖动也归画笔（预览区在画笔工具激活时单指不平移）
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
    // 预览区在触控笔模式下单指照常平移（panEnabled 为 true）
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

    // 笔：落下即认定
    final pen = await tester.startGesture(const Offset(200, 300), kind: PointerDeviceKind.stylus, pointer: 4);
    expect(log.events, ['start', 'confirmed']);
    await _drag(tester, pen, const Offset(40, 0), steps: 10);
    await pen.up();
    await tester.pump();
    expect(log.events.last, 'end');
    expect(log.count('point'), 10);

    // 鼠标：照常（阈值 2 逻辑像素），外层不动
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
    /// 应用离开 / 回来（测试结束时回到 resumed）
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
      // 通知栏那种：回来之后这个指针还有 move、up——都不算
      await lifecycle(tester, AppLifecycleState.resumed);
      final n = log.events.length;
      await _drag(tester, g, const Offset(30, 0), steps: 5);
      await g.up();
      await tester.pump();
      expect(log.events.length, n, reason: '离开之后这个指针的事件不再交给画笔');
      expect(log.viewerStart, 0, reason: '外层也没有拿到它');
      // 下一次落下照常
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
      // 没有认定就被取消、再离开：和抬起一样，这时认定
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

      // 过了 leaveWait 才离开：已经放弃，离开时没有可结束的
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
