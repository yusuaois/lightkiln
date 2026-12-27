// Probe for spot heal scoring (profile build): scores the same pixels and stroke in place on the UI
// isolate, and in an isolate with 1–4 workers. Measures each part (preparation = luminance /
// integral image / detail, coarse search, refinement) and the total. Prints a line `SPOTPROBE
// {json}` per result and `SPOTPROBE DONE` at the end.
//
//   fvm flutter run --profile -d <device> tool/perf/spot_score_probe_main.dart
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:lightkiln/core/document/node_id.dart';
import 'package:lightkiln/core/document/stroke.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/spot_heal_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

void _log(Map<String, Object?> m) => debugPrint('SPOTPROBE ${jsonEncode(m)}');

/// Synthetic texture like a photo: gradient + three octaves of value noise + noise per pixel.
Uint8List _texture(int w, int h, int seed) {
  final rnd = math.Random(seed);
  final px = Uint8List(w * h * 4);
  final cells = [24, 12, 6];
  final lats = [
    for (final c in cells) Float64List.fromList([for (var i = 0; i < (w ~/ c + 2) * (h ~/ c + 2); i++) rnd.nextDouble() - 0.5]),
  ];
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var v = 60 + 120.0 * x / w;
      for (var o = 0; o < cells.length; o++) {
        final c = cells[o], gw = w ~/ c + 2;
        final fx = x / c, fy = y / c;
        final ix = fx.floor(), iy = fy.floor();
        final tx = fx - ix, ty = fy - iy;
        final l = lats[o];
        final a = l[iy * gw + ix], b = l[iy * gw + ix + 1], cc = l[(iy + 1) * gw + ix], d = l[(iy + 1) * gw + ix + 1];
        v += (60.0 / (o + 1)) * ((a * (1 - tx) + b * tx) * (1 - ty) + (cc * (1 - tx) + d * tx) * ty);
      }
      v += rnd.nextDouble() * 6 - 3;
      final o = (y * w + x) * 4;
      px[o] = v.clamp(0, 255).toInt();
      px[o + 1] = (v * 0.92).clamp(0, 255).toInt();
      px[o + 2] = (v * 0.75).clamp(0, 255).toInt();
      px[o + 3] = 255;
    }
  }
  return px;
}

Future<void> _spawnCost() async {
  for (var rep = 0; rep < 5; rep++) {
    final sw = Stopwatch()..start();
    await Isolate.run(() => 0);
    final one = sw.elapsedMicroseconds;
    final sw4 = Stopwatch()..start();
    await Future.wait([for (var i = 0; i < 4; i++) Isolate.run(() => i)]);
    _log({'spawn': rep, 'oneUs': one, 'fourParallelUs': sw4.elapsedMicroseconds});
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
}

Future<void> _run() async {
  await Future<void>.delayed(const Duration(seconds: 2));
  await _spawnCost();
  // Typical for a phone at 1:1: frame 4873×3249, radius 8 frame pixels (9.9 C pixels), 5 radii long
  // with 20 points, search area about 1200×1220.
  const fw = 4873, fh = 3249;
  final frame = RasterFrame.covering(6024, 4016, fw, fh);
  final scale = fw / 6024;
  Stroke strokeAt(double cx, double cy, double rC, double lenR) => Stroke(
    id: const NodeId('p'),
    mode: StrokeMode.paint,
    radius: rC,
    hardness: 0.7,
    flow: 1,
    opacity: 1,
    points: StrokePoints.fromVecs([
      for (var i = 0; i < 20; i++) Vec2(cx - lenR * rC / 2 + lenR * rC * i / 19, cy + 2 * math.sin(i / 3)),
    ]),
  );
  final cases = <(String, Stroke)>[
    ('1:1 short stroke', strokeAt(3000, 2000, 9.9, 5)),
    ('1:1 longer stroke', strokeAt(2600, 1900, 9.9, 12)),
  ];
  for (final (name, stroke) in cases) {
    final win = spotHealSearchWindow(frame, stroke)!;
    final rgba = _texture(win.width, win.height, 7);
    _log({'case': name, 'window': '${win.width}x${win.height}', 'scale': scale});
    for (var rep = 0; rep < 3; rep++) {
      final sw = Stopwatch()..start();
      final s = spotHealScore(rgba: rgba, frame: frame, stroke: stroke, window: win);
      _log({'case': name, 'mode': 'ui', 'rep': rep, 'totalMs': sw.elapsedMilliseconds, ...s.stats, 'offset': '${s.offset}'});
      await Future<void>.delayed(const Duration(milliseconds: 500));
      for (final k in [1, 2, 3, 4]) {
        final sw2 = Stopwatch()..start();
        final s2 = await spotHealScoreInIsolates(rgba: rgba, frame: frame, stroke: stroke, window: win, workers: k);
        _log({'case': name, 'mode': 'iso', 'workers': k, 'rep': rep, 'totalMs': sw2.elapsedMilliseconds, ...s2.stats, 'offset': '${s2.offset}'});
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
  }
  debugPrint('SPOTPROBE DONE');
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('spot score probe')))));
  SchedulerBinding.instance.addPostFrameCallback((_) => _run());
}
