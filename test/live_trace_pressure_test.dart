// 逐点宽度的笔迹（压力控制大小的一笔在真实结果出不来的帧里画的折线，`LiveTracePainter.outlineOf`）。
//   ① 一条从轻到重的直线：每一处的宽度 = 直径 × 那一点的倍率，两头是圆的；
//   ② 一次填充：中线上没有洞，自己和自己交叉的地方不比别处深；
//   ③ 修饰工具的笔迹（带颜色）：外缘有一圈更实的边；擦除：只有轮廓，中间是空的；
//   ④ `LiveTrace.scaleOf`：只有压力控制大小的笔画有倍率，等于这一笔的映射在各点压力处的值；
//   ⑤ 没有倍率的笔迹照旧是等宽的折线。

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/live_trace_layer.dart';

const _w = 240, _h = 100;

Future<Uint8List> _paint(LiveTrace t) async {
  final rec = ui.PictureRecorder();
  LiveTracePainter([t]).paint(Canvas(rec), Size(_w.toDouble(), _h.toDouble()));
  final pic = rec.endRecording();
  final img = await pic.toImage(_w, _h);
  pic.dispose();
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  img.dispose();
  return bd!.buffer.asUint8List();
}

int _alpha(Uint8List px, int x, int y) => px[(y * _w + x) * 4 + 3];

/// 第 x 列有颜色的像素数（笔迹在这一列的宽度）
int _height(Uint8List px, int x) => [for (var y = 0; y < _h; y++) _alpha(px, x, y)].where((a) => a > 40).length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // y = 50 的横线，x 从 30 到 210，每 2 px 一个点；倍率从 0.2 线性到 1
  final line = [for (var i = 0; i <= 90; i++) Offset(30.0 + 2 * i, 50)];
  final ramp = [for (var i = 0; i <= 90; i++) 0.2 + 0.8 * i / 90];

  test('① 从轻到重的直线：每一处的宽度 = 直径 × 倍率，两头是圆的', () async {
    final px = await _paint(LiveTrace(line, 40, scale: ramp));
    for (final i in [0, 15, 30, 45, 60, 75, 90]) {
      final x = 30 + 2 * i;
      expect(_height(px, x), closeTo(40 * ramp[i], 2.5), reason: 'x = $x');
    }
    // 两头的圆：起点左边伸出半径 4，终点右边伸出半径 20
    expect(_alpha(px, 30 - 3, 50), greaterThan(40));
    expect(_alpha(px, 30 - 6, 50), 0);
    expect(_alpha(px, 210 + 18, 50), greaterThan(40));
    expect(_alpha(px, 210 + 22, 50), 0);
    // 不超出最宽处的半径
    expect(_height(px, 120), lessThan(40));
  });

  test('② 一次填充：中线上没有洞，自己和自己交叉的地方不比别处深', () async {
    final px = await _paint(LiveTrace(line, 40, scale: ramp));
    final a = kTraceColor.a * 255;
    for (var x = 30; x <= 210; x++) {
      expect(_alpha(px, x, 50), closeTo(a, 1.5), reason: '中线 x = $x');
    }
    // 来回走、再斜着穿过去
    final pts = [
      for (var i = 0; i <= 40; i++) Offset(40.0 + 4 * i, 40),
      for (var i = 0; i <= 40; i++) Offset(200.0 - 4 * i, 60),
      for (var i = 0; i <= 20; i++) Offset(60.0 + 6 * i, 20.0 + 3 * i),
    ];
    final scale = [for (var i = 0; i < pts.length; i++) 0.3 + 0.7 * (i % 20) / 19];
    final crossed = await _paint(LiveTrace(pts, 30, scale: scale));
    var max = 0;
    for (var i = 3; i < crossed.length; i += 4) {
      if (crossed[i] > max) max = crossed[i];
    }
    expect(max, closeTo(a, 1.5));
    for (final p in pts) {
      expect(_alpha(crossed, p.dx.round(), p.dy.round()), closeTo(a, 1.5), reason: '点 $p 上没有洞');
    }
  });

  test('③ 修饰工具的笔迹外缘有一圈更实的边；擦除只有轮廓', () async {
    const color = Color.fromARGB(64, 40, 120, 230);
    final px = await _paint(LiveTrace(line, 40, scale: ramp, color: color));
    // 最宽处（x = 200，半径 19.1）：中线是淡的填充，上缘那一行整个在边里（边宽 1.5），是更实的
    final r = (40 * ramp[85] / 2).floor();
    expect(_alpha(px, 200, 50), closeTo(64, 2));
    expect(_alpha(px, 200, 50 - r), greaterThan(150));
    expect(_alpha(px, 200, 50 - r - 3), 0);

    final erased = await _paint(LiveTrace(line, 40, scale: ramp, erase: true));
    expect(_alpha(erased, 200, 50), 0, reason: '擦除：中间是空的');
    expect(_alpha(erased, 200, 50 - r), greaterThan(150));
    expect(_alpha(erased, 60, 50 - 12), 0);
  });

  test('④ scaleOf：只有压力控制大小的笔画有倍率，等于映射在各点压力处的值', () {
    final pts = [for (var i = 0; i < 12; i++) Vec2(10.0 * i, 5)];
    final pressure = [for (var i = 0; i < 12; i++) i / 11];
    Stroke s(PressureMapping m) =>
        Stroke(id: const NodeId('s_t'), radius: 10, pressure: m, points: StrokePoints.fromVecs(pts, pressure01: pressure));
    expect(LiveTrace.scaleOf(s(PressureMapping.none)), isNull);
    expect(LiveTrace.scaleOf(s(const PressureMapping(flow: true, minFlow: 0.1))), isNull);
    for (final m in const [
      PressureMapping(size: true),
      PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.3, minFlow: 0.1),
      PressureMapping(size: true, curve: 'gamma:2', minSize: 0.05),
    ]) {
      final stroke = s(m);
      final scale = LiveTrace.scaleOf(stroke)!;
      expect(scale.length, 12);
      for (var i = 0; i < 12; i++) {
        expect(scale[i], m.sizeScale(stroke.points.pressureAt(i)));
      }
      expect(scale.first, m.minSize);
      expect(scale.last, 1.0);
    }
  });

  test('⑤ 没有倍率的笔迹照旧：等宽的折线', () async {
    final px = await _paint(LiveTrace(line, 40));
    for (final x in [40, 120, 200]) {
      expect(_height(px, x), closeTo(40, 2.5));
    }
    final a = kTraceColor.a * 255;
    expect(_alpha(px, 120, 50), closeTo(a, 1.5));
  });
}
