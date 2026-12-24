// overlay 上的标记在屏幕上的大小不随缩放变（7a 的手测，2026-11-25：手机放到最大时仿制的取样十字和圈大得离谱）。
//
// 两个 overlay 在 InteractiveViewer 里面：painter 里写死的长度是 overlay 本地坐标的，放大 8 倍在屏幕上就是 8 倍。
// 判据（缩放 1 倍和 8 倍各画一次，像 InteractiveViewer 那样把画布放大之后量屏幕上的像素）：
//   ① 修饰工具：取样十字的臂长和线宽、取样处的圈的线宽、光标圈的线宽在屏幕上相同；
//   ② 局部调整：光标圈的线宽、点选十字（智能选区 / 主体）的臂长和线宽、渐变手柄的圆点和连线在屏幕上相同；
//   ③ 圈的半径代表笔的大小：按笔的设置在屏幕上不变（本来就是，这里核对没有改坏）。
// 经过真实的控件（缩放从 zoomScaleProvider 来）；量的是画出来的像素，不是 painter 的字段。

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/retouch/retouch_overlay.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

/// overlay 的显示尺寸，与源图同比例：显示坐标 × 2 = C 坐标（没有几何）
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

/// 截下来的那一块的半边长（屏幕像素）
const _half = 60;

/// 光标圈在屏幕上的半径：笔的设置 0.075 × 显示宽度 400
const _ringRadius = 30.0;
const _brushRadius = 0.075;

/// 屏幕上的一块 RGBA，边长 2 × [_half]，中心是要量的那个标记
class _Shot {
  final Uint8List px;
  const _Shot(this.px);

  static const _n = 2 * _half;

  double _a(int x, int y) => px[(y * _n + x) * 4 + 3] / 255;

  /// 第 [y] 行里 x ∈ [x0, x1) 的不透明度之和（一条竖着穿过去的线：≈ 线宽 × 它的不透明度，与抗锯齿怎么分无关）
  double rowSum(int y, int x0, int x1) {
    var s = 0.0;
    for (var x = x0; x < x1; x++) {
      s += _a(x, y);
    }
    return s;
  }

  /// 第 [x] 列里 y ∈ [y0, y1) 的不透明度之和
  double colSum(int x, int y0, int y1) {
    var s = 0.0;
    for (var y = y0; y < y1; y++) {
      s += _a(x, y);
    }
    return s;
  }

  /// 从中心往右，第 [y] 行里连续有东西（不透明度 > 0.25）的像素数，最多数到 [limit]
  int runRight(int y, {int limit = 25}) {
    var n = 0;
    while (n < limit && _a(_half + n, y) > 0.25) {
      n++;
    }
    return n;
  }
}

/// 把 [painter] 像在 InteractiveViewer 里那样放大 [zoom] 倍画出来，截屏幕上以 [center]（overlay 本地坐标）为中心的一块
Future<_Shot> _shoot(WidgetTester tester, CustomPainter painter, double zoom, Offset center) async {
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.translate(_half - center.dx * zoom, _half - center.dy * zoom);
  canvas.scale(zoom);
  painter.paint(canvas, _size);
  final pic = rec.endRecording();
  late Uint8List px;
  await tester.runAsync(() async {
    final img = await pic.toImage(2 * _half, 2 * _half);
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    px = bd!.buffer.asUint8List();
    img.dispose();
  });
  pic.dispose();
  return _Shot(px);
}

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_mark_scale_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  Widget host(Widget overlay) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(size: _size, child: overlay),
        ),
      ),
    ),
  );

  CustomPainter painterOf(WidgetTester tester, Type overlay) => tester
      .widget<CustomPaint>(find.descendant(of: find.byType(overlay), matching: find.byType(CustomPaint)).last)
      .painter!;

  /// 两个缩放下量到的同一个量：屏幕上相同，而且是 [expected] 上下
  void expectSame(String what, double at1, double at8, double expected, {double tol = 0.3}) {
    expect(at1, closeTo(expected, tol), reason: '$what：缩放 1 倍时');
    expect(at8, closeTo(at1, tol), reason: '$what：缩放 8 倍时在屏幕上应当与 1 倍相同（1 倍 $at1，8 倍 $at8）');
  }

  testWidgets('① 修饰工具：取样十字、取样处的圈、光标圈在屏幕上的大小不随缩放变', (tester) async {
    await open(tester, const EditDocument(source: _grid));
    c.read(retouchToolProvider.notifier)
      ..setBrush(RetouchToolKind.clone, const RetouchBrush(radius: _brushRadius))
      // 取样点在 C (500, 380) = 显示 (250, 190)
      ..setSource(const Vec2(500, 380));
    await tester.pumpWidget(host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(100, 90), source = Offset(250, 190);

    final shots = <double, ({_Shot cursor, _Shot source})>{};
    for (final zoom in [1.0, 8.0]) {
      c.read(zoomScaleProvider.notifier).set(zoom);
      await mouse.moveTo(cursor);
      await tester.pump();
      final painter = painterOf(tester, RetouchOverlay);
      shots[zoom] = (
        cursor: await _shoot(tester, painter, zoom, cursor),
        source: await _shoot(tester, painter, zoom, source),
      );
    }
    final a = shots[1.0]!, b = shots[8.0]!;
    const r = _ringRadius;
    // 光标圈：白 1.2 + 上面一道半透明黑 0.6，横着穿过右边那一段
    double ring(_Shot s) => s.rowSum(_half, _half + r.toInt() - 8, _half + r.toInt() + 8);
    expectSame('光标圈的线宽', ring(a.cursor), ring(b.cursor), 1.2);
    // 取样处的圈：白 70% × 1
    expectSame('取样处的圈的线宽', ring(a.source), ring(b.source), 0.7);
    // 取样十字：臂长 8、线宽 1.5（在离中心 4 px 处竖着量）
    expectSame('取样十字的线宽', a.source.colSum(_half + 4, _half - 10, _half + 10), b.source.colSum(_half + 4, _half - 10, _half + 10), 1.5);
    expect(a.source.runRight(_half), inInclusiveRange(7, 9), reason: '取样十字的臂长：缩放 1 倍');
    expect(b.source.runRight(_half), a.source.runRight(_half), reason: '取样十字的臂长：缩放 8 倍时在屏幕上应当与 1 倍相同');
    // ③ 圈的半径（笔的大小）在屏幕上不变：两个圈都在离中心 30 px 的地方，20 px 处是空的
    for (final s in [a.cursor, b.cursor, a.source, b.source]) {
      expect(s.rowSum(_half, _half + 12, _half + 20), closeTo(0, 0.05), reason: '圈的里面是空的');
      expect(s.rowSum(_half, _half + r.toInt() - 3, _half + r.toInt() + 3), greaterThan(0.4), reason: '圈在半径 30 px 处');
    }
  });

  testWidgets('② 局部调整：光标圈、点选十字、渐变手柄在屏幕上的大小不随缩放变', (tester) async {
    const localId = NodeId('l_marks');
    // 线性渐变：C (200, 200) → (600, 200) = 显示 (100, 100) → (300, 100)；另有一个画笔组件（光标才是画笔的圈）
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [
              BrushComponent(id: NodeId('c_brush')),
              LinearGradientComponent(id: NodeId('c_lin'), start: Vec2(200, 200), end: Vec2(600, 200)),
            ],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    final brush = c.read(brushSettingsProvider.notifier)..setRadius(_brushRadius);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(200, 220), handle = Offset(100, 100), mid = Offset(200, 100);

    final shots = <double, ({_Shot ring, _Shot cross, _Shot handle, _Shot line})>{};
    for (final zoom in [1.0, 8.0]) {
      c.read(zoomScaleProvider.notifier).set(zoom);
      brush.setMode(BrushMode.paint);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      final ringPainter = painterOf(tester, LocalMaskOverlay);
      final ring = await _shoot(tester, ringPainter, zoom, cursor);
      final handleShot = await _shoot(tester, ringPainter, zoom, handle);
      final line = await _shoot(tester, ringPainter, zoom, mid);
      brush.setMode(BrushMode.wand);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      final cross = await _shoot(tester, painterOf(tester, LocalMaskOverlay), zoom, cursor);
      shots[zoom] = (ring: ring, cross: cross, handle: handleShot, line: line);
    }
    final a = shots[1.0]!, b = shots[8.0]!;
    const r = _ringRadius;
    double ring(_Shot s) => s.rowSum(_half, _half + r.toInt() - 8, _half + r.toInt() + 8);
    expectSame('光标圈的线宽', ring(a.ring), ring(b.ring), 1.2);
    expect(a.ring.rowSum(_half, _half + 12, _half + 20), closeTo(0, 0.05));
    expect(b.ring.rowSum(_half, _half + 12, _half + 20), closeTo(0, 0.05), reason: '③ 圈的半径在屏幕上不变');
    // 点选十字：臂长 kCrosshairArm、黑边 2.5（54%）上面白线 1.2 → 1.2 + 1.3 × 0.54 ≈ 1.9；在离中心 7 px 处竖着量
    double arm(_Shot s) => s.colSum(_half + 7, _half - 10, _half + 10);
    expectSame('点选十字的线宽', arm(a.cross), arm(b.cross), 1.9, tol: 0.4);
    expect(a.cross.runRight(_half), inInclusiveRange(kCrosshairArm.toInt() - 1, kCrosshairArm.toInt() + 2));
    expect(b.cross.runRight(_half), a.cross.runRight(_half), reason: '点选十字的臂长：缩放 8 倍时在屏幕上应当与 1 倍相同');
    // 渐变手柄：选中时圆点半径 7（往上量：不碰连线）、连线宽 2（在中点竖着量）
    double dot(_Shot s) => s.colSum(_half, _half - 20, _half);
    expectSame('渐变手柄圆点的半径', dot(a.handle), dot(b.handle), 7, tol: 0.6);
    double line(_Shot s) => s.colSum(_half, _half - 10, _half + 10);
    expectSame('渐变连线的线宽', line(a.line), line(b.line), 2);
  });

  // 画笔最小可以到显示宽度的 0.1%（屏幕上一两个像素）：圈被笔尖 / 手指挡住。圈照实际大小画，外面加四条短线标出位置；
  // 短线不碰圈、在屏幕上的大小不随缩放变；圈不小于 kBrushRingTickBelow 时没有短线
  testWidgets('平滑时光标和笔尖之间的线、笔尖处的圆点在屏幕上的大小不随缩放变', (tester) async {
    const localId = NodeId('l_leash');
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    // 硬度 1：没有内圈
    c.read(brushSettingsProvider.notifier)
      ..setRadius(_brushRadius)
      ..setHardness(1);
    c.read(retouchToolProvider.notifier)
      ..setSource(const Vec2(100, 100))
      ..setBrush(RetouchToolKind.clone, const RetouchBrush(radius: _brushRadius, hardness: 1));
    await c.read(strokeSmoothingProvider.notifier).loaded;
    await c.read(strokeSmoothingProvider.notifier).set(1);
    const cursor = Offset(200, 220);
    // 屏幕上笔尖落后 20 px（时间戳都相同，笔尖不动）
    Future<_Shot> shot(Widget overlay, double zoom) async {
      c.read(zoomScaleProvider.notifier).set(zoom);
      await tester.pumpWidget(host(overlay));
      final g = await tester.startGesture(cursor - Offset(20 / zoom, 0), kind: PointerDeviceKind.stylus);
      await g.moveTo(cursor);
      await tester.pump();
      final s = await _shoot(tester, painterOf(tester, overlay.runtimeType), zoom, cursor);
      await g.up();
      await tester.pump();
      return s;
    }

    for (final overlay in const [
      LocalMaskOverlay(imageDisplaySize: _size),
      RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone),
    ]) {
      final a = await shot(overlay, 1), b = await shot(overlay, 8);
      // 白线 1.2、两边露出黑边共 1.3（54%）；圆点直径 4，外面一圈黑到 5.4
      expectSame('线宽', a.colSum(_half - 10, _half - 8, _half + 8), b.colSum(_half - 10, _half - 8, _half + 8), 1.9);
      expectSame('圆点', a.colSum(_half - 20, _half - 8, _half + 8), b.colSum(_half - 20, _half - 8, _half + 8), 4.75, tol: 0.4);
    }
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('④ 局部画笔：很小的光标圈外面有四条短线，圈本身还是笔的实际大小', (tester) async {
    const localId = NodeId('l_small');
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    final brush = c.read(brushSettingsProvider.notifier)..setMode(BrushMode.paint);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(200, 220);

    Future<_Shot> shot(double radius, double zoom) async {
      c.read(zoomScaleProvider.notifier).set(zoom);
      brush.setRadius(radius);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      return _shoot(tester, painterOf(tester, LocalMaskOverlay), zoom, cursor);
    }

    // 屏幕上圈的半径 = 设置 × 显示宽度 400：0.005 → 2 px。短线从 2 + 3 = 5 px 到 10 px
    const gap = kBrushRingTickGap, len = kBrushRingTickLength;
    for (final (radius, r) in [(0.005, 2.0), (0.0025, 1.0)]) {
      final a = await shot(radius, 1), b = await shot(radius, 8);
      final from = (r + gap).round(), to = (r + gap + len).round();
      for (final (name, s) in [('1 倍', a), ('8 倍', b)]) {
        final why = '半径 $r px，缩放 $name';
        // 四条短线都在：往右、往左、往下、往上各量一段（黑边 54% 上面白线：线上的不透明度 0.8 上下）
        expect(s.rowSum(_half, _half + from, _half + to), closeTo(len * 0.82, 0.8), reason: '$why：右边的短线');
        expect(s.rowSum(_half, _half - to, _half - from), closeTo(len * 0.82, 0.8), reason: '$why：左边的短线');
        expect(s.colSum(_half, _half + from, _half + to), closeTo(len * 0.82, 0.8), reason: '$why：下边的短线');
        expect(s.colSum(_half, _half - to, _half - from), closeTo(len * 0.82, 0.8), reason: '$why：上边的短线');
        // 短线之外是空的；短线和圈之间留着空（看得出短线不是笔的大小）
        expect(s.rowSum(_half, _half + to + 1, _half + to + 12), closeTo(0, 0.05), reason: '$why：短线外面');
        expect(s.rowSum(_half, _half + from - 2, _half + from - 1), closeTo(0, 0.05), reason: '$why：短线和圈之间');
        // 圈还在，照实际大小：线宽 1.2 的圈横着穿过去，只在半径 r 附近有东西
        expect(s.rowSum(_half, _half, _half + from - 2), greaterThan(0.5), reason: '$why：圈');
      }
      // 短线的线宽（离中心 r + gap + 2 px 处竖着量：白 1.2 + 黑边 1.3 × 0.54 ≈ 1.9），两个缩放下相同
      double width(_Shot s) => s.colSum(_half + from + 2, _half - 10, _half + 10);
      expectSame('短线的线宽（半径 $r px）', width(a), width(b), 1.9, tol: 0.4);
    }

    // 圈在屏幕上 5 px（≥ kBrushRingTickBelow）：没有短线
    expect(kBrushRingTickBelow, 4);
    for (final zoom in [1.0, 8.0]) {
      final s = await shot(0.0125, zoom);
      expect(s.rowSum(_half, _half + 3, _half + 7), greaterThan(0.5), reason: '缩放 $zoom：圈在 5 px 处');
      expect(s.rowSum(_half, _half + 7, _half + 20), closeTo(0, 0.05), reason: '缩放 $zoom：圈外面没有短线');
      expect(s.colSum(_half, _half + 7, _half + 20), closeTo(0, 0.05), reason: '缩放 $zoom：圈外面没有短线');
    }
    // 画笔工具还指着这一项：缩放变了之后预览区隔 100 ms 重新备实时会话（没有图，什么都不做）。让那个定时器走完
    await tester.pump(const Duration(milliseconds: 150));
  });

  testWidgets('⑤ 局部画笔选着擦除：圈的正中有减号，圈放不下时在圈外右下；屏幕上的大小不随缩放变', (tester) async {
    const localId = NodeId('l_minus');
    await open(
      tester,
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(localId);
    c.read(maskOverlayVisibleProvider.notifier).set(false);
    final brush = c.read(brushSettingsProvider.notifier)..setHardness(1);
    await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    addTearDown(mouse.removePointer);
    const cursor = Offset(200, 220);

    Future<_Shot> shot(double radius, double zoom, {required bool erase}) async {
      c.read(zoomScaleProvider.notifier).set(zoom);
      brush
        ..setRadius(radius)
        ..setErase(erase);
      await mouse.moveTo(cursor + const Offset(1, 0));
      await mouse.moveTo(cursor);
      await tester.pump();
      return _shoot(tester, painterOf(tester, LocalMaskOverlay), zoom, cursor);
    }

    // 半长 4、黑边 2.5（54%）上面白线 1.2 → 竖着量 1.2 + 1.3 × 0.54 ≈ 1.9；横着量线上的不透明度 0.8 上下
    const arm = kBrushMinusArm;
    final shots = [for (final zoom in [1.0, 8.0]) await shot(_brushRadius, zoom, erase: true)];
    double long(_Shot s, int dx, int dy) => s.rowSum(_half + dy, _half + dx - 10, _half + dx + 10);
    double thick(_Shot s, int dx, int dy) => s.colSum(_half + dx + 2, _half + dy - 8, _half + dy + 8);
    expectSame('减号的长', long(shots[0], 0, 0), long(shots[1], 0, 0), 2 * arm * 0.82, tol: 0.9);
    expectSame('减号的粗', thick(shots[0], 0, 0), thick(shots[1], 0, 0), 1.9, tol: 0.4);
    expect(shots[0].colSum(_half + arm.toInt() + 2, _half - 10, _half + 10), closeTo(0, 0.05), reason: '只有这么长');
    for (final zoom in [1.0, 8.0]) {
      final s = await shot(_brushRadius, zoom, erase: false);
      expect(long(s, 0, 0), closeTo(0, 0.05), reason: '不是擦除：没有减号');
    }

    // 圈的半径 2、5 px：正中没有，右下有；不碰圈，也不碰四条短线
    for (final r in [2.0, 5.0]) {
      final at = (r * 0.7071 + arm + 3).round();
      final small = [for (final zoom in [1.0, 8.0]) await shot(r / 400, zoom, erase: true)];
      final plain = await shot(r / 400, 1, erase: false);
      for (final s in small) {
        expect(thick(s, at, at), closeTo(1.9, 0.5), reason: '半径 $r px：右下');
        expect(s.colSum(_half, _half - 1, _half + 1), closeTo(plain.colSum(_half, _half - 1, _half + 1), 0.1));
        expect(s.rowSum(_half, _half, _half + 12), closeTo(plain.rowSum(_half, _half, _half + 12), 0.4), reason: '右边没有变');
      }
      expect(thick(plain, at, at), closeTo(0, 0.05));
    }
    await tester.pump(const Duration(milliseconds: 150));
  });
}
