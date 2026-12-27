// Trace with a width per point: the polyline drawn for a stroke with size pressure in frames
// without a real result (`LiveTracePainter.outlineOf`).
//
// - Width anywhere = diameter × the factor of that point, with round ends.
// - Filled once: no holes on the center line, and crossings are no darker than the rest.
// - Traces of retouch tools (colored) have a more solid rim. An erasing trace is only an outline.
// - `LiveTrace.scaleOf`: only strokes with size pressure have factors, equal to the stroke's
//   mapping at the pressure of each point.
// - Without factors the trace is a polyline of constant width.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/preview/live_trace_layer.dart';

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

/// Number of colored pixels in column x, the width of the trace there.
int _height(Uint8List px, int x) => [for (var y = 0; y < _h; y++) _alpha(px, x, y)].where((a) => a > 40).length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // A line at y = 50 from x = 30 to 210 with a point every 2 px. The factor rises linearly from 0.2
  // to 1.
  final line = [for (var i = 0; i <= 90; i++) Offset(30.0 + 2 * i, 50)];
  final ramp = [for (var i = 0; i <= 90; i++) 0.2 + 0.8 * i / 90];

  test('a line from light to heavy: width = diameter × factor everywhere, with round ends', () async {
    final px = await _paint(LiveTrace(line, 40, scale: ramp));
    for (final i in [0, 15, 30, 45, 60, 75, 90]) {
      final x = 30 + 2 * i;
      expect(_height(px, x), closeTo(40 * ramp[i], 2.5), reason: 'x = $x');
    }
    // Round ends: the start extends by radius 4 to the left, the end by radius 20 to the right.
    expect(_alpha(px, 30 - 3, 50), greaterThan(40));
    expect(_alpha(px, 30 - 6, 50), 0);
    expect(_alpha(px, 210 + 18, 50), greaterThan(40));
    expect(_alpha(px, 210 + 22, 50), 0);
    // Never wider than the widest point.
    expect(_height(px, 120), lessThan(40));
  });

  test('filled once: no holes on the center line, and crossings are no darker than the rest', () async {
    final px = await _paint(LiveTrace(line, 40, scale: ramp));
    final a = kTraceColor.a * 255;
    for (var x = 30; x <= 210; x++) {
      expect(_alpha(px, x, 50), closeTo(a, 1.5), reason: 'center line x = $x');
    }
    // Back and forth, then diagonally across.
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
      expect(_alpha(crossed, p.dx.round(), p.dy.round()), closeTo(a, 1.5), reason: 'no hole at $p');
    }
  });

  test('traces of retouch tools have a more solid rim, and an erasing trace is only an outline', () async {
    const color = Color.fromARGB(64, 40, 120, 230);
    final px = await _paint(LiveTrace(line, 40, scale: ramp, color: color));
    // At the widest place (x = 200, radius 19.1) the center line has the light fill. The top row
    // lies entirely in the rim, 1.5 wide, and is more solid.
    final r = (40 * ramp[85] / 2).floor();
    expect(_alpha(px, 200, 50), closeTo(64, 2));
    expect(_alpha(px, 200, 50 - r), greaterThan(150));
    expect(_alpha(px, 200, 50 - r - 3), 0);

    final erased = await _paint(LiveTrace(line, 40, scale: ramp, erase: true));
    expect(_alpha(erased, 200, 50), 0, reason: 'erase: empty inside');
    expect(_alpha(erased, 200, 50 - r), greaterThan(150));
    expect(_alpha(erased, 60, 50 - 12), 0);
  });

  test('scaleOf: only strokes with size pressure have factors, equal to the mapping at the pressure of each point', () {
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

  test('a trace without factors is a polyline of constant width', () async {
    final px = await _paint(LiveTrace(line, 40));
    for (final x in [40, 120, 200]) {
      expect(_height(px, x), closeTo(40, 2.5));
    }
    final a = kTraceColor.a * 255;
    expect(_alpha(px, 120, 50), closeTo(a, 1.5));
  });
}
