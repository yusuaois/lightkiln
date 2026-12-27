// While painting, each frame redraws only the bounds of the blocks that are not final yet (the
// dirty rectangle) and keeps the rest of the canvas. The canvas at release matches drawing the
// whole stroke from the start bit for bit, and every frame on the way matches drawing up to that
// point.
//
// Why it works: `dab_coverage.frag` folds the coverage of a stroke block by block (32 points) and
// quantizes to 8 bits after each. A block whose bounds do not contain a pixel is the identity
// there. All points of the polyline except the last two stay when more points arrive (merging in
// `StrokePolyline.of` changes only the last kept point and the end point), so a block with enough
// points is final ([finalChunks]) and only the last one or two are not. The dirty rectangle of a
// frame is the union of the bounds of the points that were not final in the last frame, as they are
// in the last and in this frame.
//
// Inside it, a frame draws the whole stroke so far starting from the **committed** coverage (`base`
// + `region` of `StrokeRasterizer.rasterize`, the entry also used to continue cached coverage). It
// does not draw on the last frame, because srcOver twice is not once.
//
// The dirty rectangle comes from the product's `LiveStrokeTracker`. Also runs on devices:
//   fvm flutter run test/render/v2/live_accum_capability_test.dart -d <device>
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/raster/live_stroke_tracker.dart';
import 'package:lightkiln/render/raster/stroke_fold.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';

import '../../helpers/render_helpers.dart';

const _w = 400, _h = 300;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

Future<ui.Image> _draw(int w, int h, void Function(ui.Canvas c) paint) async {
  final rec = ui.PictureRecorder();
  paint(ui.Canvas(rec));
  final pic = rec.endRecording();
  try {
    return await rasterizePass(pic, w, h);
  } finally {
    pic.dispose();
  }
}

int finalChunks(int keptPoints) => LiveStrokeTracker.finalChunks(keptPoints);

/// Coverage canvas while painting: [base] is the coverage of the committed strokes, [live] includes
/// the current stroke. Each frame redraws only the region given by [LiveStrokeTracker].
class LiveCoverage {
  LiveCoverage(this.raster, this.frame, this.base) : live = base.clone();

  final StrokeRasterizer raster;
  final RasterFrame frame;
  final ui.Image base;
  ui.Image live;

  late final LiveStrokeTracker _tracker = LiveStrokeTracker(frame);
  late final StrokeFold fold = StrokeFold(frame, _canvas, tracker: _tracker);

  /// Statistics: number of frames, and per frame the area of the dirty rectangle, the draws and the
  /// intermediate passes.
  int frames = 0;
  final areas = <double>[];
  final draws = <int>[];
  final midPasses = <int>[];

  ui.Rect get _canvas => ui.Rect.fromLTWH(0, 0, frame.width.toDouble(), frame.height.toDouble());

  /// Updates [live] for the stroke so far, [partial].
  ///
  /// Returns the dirty rectangle of this frame, or null when there is nothing to draw.
  Future<ui.Rect?> update(Stroke partial) async {
    if (partial.points.isEmpty) return null;
    final all = _tracker.advance(partial);
    if (all == null) return null;
    final d = all.intersect(_canvas);
    if (d.width <= 0 || d.height <= 0) return null;
    final w = d.width.toInt(), h = d.height.toInt();
    final copy = ui.Paint()..blendMode = ui.BlendMode.src;
    final baseCrop = await _draw(w, h, (c) => c.drawImage(base, -d.topLeft, copy));
    final ui.Image patch;
    try {
      patch = await raster.rasterize(frame, [partial], base: baseCrop, region: d, fold: fold);
    } finally {
      baseCrop.dispose();
    }
    frames++;
    areas.add(d.width * d.height);
    draws.add(raster.debugLastDraws);
    midPasses.add(raster.debugLastIntermediatePasses);
    var next = await _draw(frame.width, frame.height, (c) {
      c.drawImage(live, ui.Offset.zero, copy);
      c.drawImage(patch, d.topLeft, copy);
    });
    // Each frame draws on the last one. Detach the image from time to time so that thousands of
    // frames do not form one chain; detaching while folding cells resets the byte count of
    // `rasterizePass`.
    if (frames % 64 == 0) next = await detachImage(next);
    patch.dispose();
    live.dispose();
    live = next;
    return d;
  }

  void dispose() {
    live.dispose();
    fold.dispose();
  }
}

/// First [n] points of a stroke.
Stroke _prefix(Stroke s, int n) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.sublistView(s.points.xy, 0, 2 * n),
    pressure: Uint8List.sublistView(s.points.pressure, 0, n),
    dt: Uint16List.sublistView(s.points.dt, 0, n),
  ),
);

/// Random walk stroke.
///
/// [step] is the distance between points in C pixels and may be small enough to merge them. [box]
/// keeps the walk inside a rectangle, scribbling back and forth.
Stroke _walk(
  math.Random r,
  String id,
  int points, {
  required double radius,
  double hardness = 0.7,
  double flow = 1,
  double opacity = 1,
  StrokeMode mode = StrokeMode.paint,
  PressureMapping pressure = PressureMapping.none,
  double step = 5,
  ui.Rect? box,
  double scale = 1,
}) {
  final b = box ?? ui.Rect.fromLTWH(20, 20, _w * scale - 40, _h * scale - 40);
  var x = b.left + r.nextDouble() * b.width, y = b.top + r.nextDouble() * b.height;
  var th = r.nextDouble() * 2 * math.pi;
  final pts = <Vec2>[], pr = <double>[];
  var p = 0.2 + 0.6 * r.nextDouble();
  for (var i = 0; i < points; i++) {
    pts.add(Vec2(x, y));
    pr.add(p);
    th += (r.nextDouble() - 0.5) * 0.9;
    final s = step * (0.2 + 1.6 * r.nextDouble());
    x += math.cos(th) * s;
    y += math.sin(th) * s;
    if (x < b.left || x > b.right) {
      th = math.pi - th;
      x = x.clamp(b.left, b.right);
    }
    if (y < b.top || y > b.bottom) {
      th = -th;
      y = y.clamp(b.top, b.bottom);
    }
    p = (p + (r.nextDouble() - 0.5) * 0.25).clamp(0.02, 1.0);
  }
  return Stroke(
    id: NodeId(id),
    mode: mode,
    radius: radius,
    hardness: hardness,
    flow: flow,
    opacity: opacity,
    pressure: pressure,
    points: StrokePoints.fromVecs(pts, pressure01: pr),
  );
}

List<Stroke> _committed(double scale) {
  final r = math.Random(5);
  return [
    for (var i = 0; i < 12; i++)
      _walk(
        r,
        's_b$i',
        20 + r.nextInt(60),
        radius: (6 + r.nextDouble() * 30) * scale,
        hardness: r.nextDouble(),
        flow: i.isEven ? 1 : 0.2 + 0.6 * r.nextDouble(),
        opacity: 0.4 + 0.6 * r.nextDouble(),
        mode: i % 4 == 3 ? StrokeMode.erase : StrokeMode.paint,
        step: 6 * scale,
        scale: scale,
      ),
  ];
}

/// [s] with pressure 0.2 → 0.8 → 0.2, and the mapping written for a pen stroke with both options on
/// (gamma curve, minimum for size and flow).
Stroke _pressed(Stroke s, {double minSize = 0.2}) {
  final n = s.points.length;
  return s.copyWith(
    pressure: PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: minSize, minFlow: 0.1),
    points: StrokePoints.fromVecs(
      [...s.points.points],
      pressure01: [for (var i = 0; i < n; i++) 0.2 + 0.6 * (1 - (2 * i / (n - 1) - 1).abs())],
    ),
  );
}

typedef _Case = ({String name, Stroke Function(math.Random r, double scale) make, double scale});

final _cases = <_Case>[
  (name: 'ordinary stroke', scale: 1.0, make: (r, s) => _walk(r, 's_live', 180, radius: 12)),
  (
    name: 'pressure controls the size',
    scale: 1.0,
    make: (r, s) => _walk(r, 's_live', 200, radius: 16, pressure: const PressureMapping(size: true, minSize: 0.2)),
  ),
  (
    name: 'flow < 1, pressure controls size and flow',
    scale: 1.0,
    make: (r, s) => _walk(
      r, 's_live', 220, //
      radius: 18, hardness: 0.4, flow: 0.35, pressure: const PressureMapping(size: true, flow: true, minSize: 0.3),
    ),
  ),
  (
    name: 'erase, opacity 0.6, soft edge',
    scale: 1.0,
    make: (r, s) => _walk(r, 's_live', 160, radius: 22, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
  ),
  (
    name: '600 points scribbled in a small area (many blocks overlap)',
    scale: 1.0,
    make: (r, s) => _walk(
      r, 's_live', 600, //
      radius: 20, flow: 0.5, step: 4, box: const ui.Rect.fromLTWH(150, 100, 90, 70),
      pressure: const PressureMapping(flow: true),
    ),
  ),
  (
    name: 'dense points (neighbors merged), canvas at half the resolution',
    scale: 2.0,
    make: (r, s) => _walk(r, 's_live', 900, radius: 14, step: 0.35, scale: s, pressure: const PressureMapping(size: true)),
  ),
  (
    name: 'brush tip larger than the region on the canvas',
    scale: 1.0,
    make: (r, s) => _walk(r, 's_live', 150, radius: 90, hardness: 0.3, flow: 0.6, step: 8),
  ),
  (
    name: 'canvas at twice the resolution (sparse points)',
    scale: 0.5,
    make: (r, s) => _walk(r, 's_live', 120, radius: 9, step: 4, scale: s, pressure: const PressureMapping(size: true, flow: true)),
  ),
  (
    name: 'pen stroke: gamma curve, minimum flow, pressure 0.2 → 0.8 → 0.2',
    scale: 1.0,
    make: (r, s) => _pressed(_walk(r, 's_live', 240, radius: 14, hardness: 0.6)),
  ),
  (
    name: 'pen stroke with a small brush: thin lines at the light ends, not in the middle',
    scale: 1.0,
    make: (r, s) => _pressed(_walk(r, 's_live', 240, radius: 1.5, hardness: 0.2, step: 2), minSize: 0.05),
  ),
];

void main() {
  late ShaderRegistry shaders;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });

  test('finalChunks: number of points and number of final blocks', () {
    expect(finalChunks(1), 0);
    expect(finalChunks(33), 0);
    expect(finalChunks(34), 1); // Block 0 [0, 32): 32 ≤ 34 − 2.
    expect(finalChunks(64), 1);
    expect(finalChunks(65), 2); // Block 1 [31, 63): 63 ≤ 65 − 2.
    // The points of final blocks stay the same in longer polylines: check every prefix of a random
    // stroke.
    final r = math.Random(3);
    final s = _walk(r, 's', 400, radius: 5, step: 0.3);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final full = StrokePolyline.of(s, frame);
    for (var n = 1; n <= 400; n += 3) {
      final line = StrokePolyline.of(_prefix(s, n), frame);
      final stable = 31 * finalChunks(line.length) + (finalChunks(line.length) > 0 ? 1 : 0);
      for (var i = 0; i < stable; i++) {
        expect(line.x[i], full.x[i], reason: 'first $n points, point $i of the polyline');
        expect(line.y[i], full.y[i]);
        expect(line.r[i], full.r[i]);
        expect(line.logFlow[i], full.logFlow[i]);
      }
    }
  });

  test('peek changes nothing: the rectangle it returns and the state afterwards match calling advance directly', () {
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    for (var seed = 0; seed < 12; seed++) {
      final r = math.Random(seed);
      final s = _walk(r, 's', 160, radius: 2 + 10 * r.nextDouble(), step: 0.2 + 4 * r.nextDouble());
      final asked = LiveStrokeTracker(frame), plain = LiveStrokeTracker(frame);
      var n = 0;
      while (n < 160) {
        n = math.min(160, n + 1 + r.nextInt(5));
        final p = _prefix(s, n);
        // The stroke asked about need not be the one drawn next, as new points may arrive. The same
        // stroke may also be asked about several times.
        if (r.nextBool()) asked.peek(_prefix(s, math.max(1, n - 1)));
        final got = asked.peek(p);
        if (r.nextBool()) expect(asked.peek(p), got);
        final all = r.nextInt(12) == 0;
        final want = plain.advance(p, all: all);
        if (!all) expect(got, want, reason: 'stroke $seed, first $n points');
        expect(asked.advance(p, all: all), want, reason: 'stroke $seed, first $n points, advance after peek');
        expect(asked.bounds, plain.bounds);
        // No new points: neither call has anything to redraw and the state stays.
        expect(asked.peek(p), isNull);
        expect(asked.advance(p), isNull);
        expect(plain.advance(p), isNull);
      }
    }
  });

  test('pressure controls flow, full at the start and lighter later: areas already drawn also switch to the formula with accumulation', () async {
    // With a flow of 1 everywhere the coverage of a stroke is fMax; with a flow below 1 anywhere it
    // is min(fMax, accumulated). In the faintest levels at the edge of a very large hard brush the
    // two differ.
    const radius = 1200.0;
    final raster = StrokeRasterizer(shaders);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    // The lower edge of the stroke crosses the canvas diagonally, to cover all phases of the edge,
    // and the tip moves far to the right.
    final stroke = Stroke(
      id: const NodeId('s_live'),
      mode: StrokeMode.paint,
      radius: radius,
      hardness: 1,
      pressure: const PressureMapping(flow: true),
      points: StrokePoints.fromVecs(
        [for (var i = 0; i < 160; i++) Vec2(200 + 40.0 * i, 148 - radius + 0.4 * i)],
        pressure01: [for (var i = 0; i < 160; i++) i < 100 ? 1.0 : 0.5],
      ),
    );
    final base = await raster.rasterize(frame, const []);
    final live = LiveCoverage(raster, frame, base);
    try {
      for (var have = 2; have <= 160; have += 2) {
        await live.update(_prefix(stroke, have));
        if (have % 20 != 0) continue;
        final scratch = await raster.rasterize(frame, [_prefix(stroke, have)]);
        final a = await _pixels(live.live), b = await _pixels(scratch);
        scratch.dispose();
        var diff = 0, most = 0;
        for (var i = 3; i < a.length; i += 4) {
          final d = (a[i] - b[i]).abs();
          if (d > 0) diff++;
          most = math.max(most, d);
        }
        expect(diff, 0, reason: 'first $have points: $diff pixels differ, by at most $most levels');
      }
    } finally {
      live.dispose();
      base.dispose();
    }
  });

  for (final cs in _cases) {
    test('redrawing only the dirty rectangle per frame matches drawing from the start: ${cs.name}', () async {
      final raster = StrokeRasterizer(shaders);
      final frame = RasterFrame.covering(_w * cs.scale, _h * cs.scale, _w, _h);
      final committed = _committed(cs.scale);
      final base = await raster.rasterize(frame, committed);
      final stats = <String, Object?>{'case': cs.name};
      try {
        for (final seed in [1, 2, 3]) {
          final r = math.Random(100 + seed);
          final stroke = cs.make(r, cs.scale);
          final n = stroke.points.length;
          final live = LiveCoverage(raster, frame, base);
          try {
            var have = 0, frameNo = 0;
            while (have < n) {
              // Each frame brings 1–7 points. Input at 120 Hz with frames at 60 Hz gives 2, a
              // stutter gives several.
              have = math.min(n, have + 1 + r.nextInt(7));
              await live.update(_prefix(stroke, have));
              frameNo++;
              if (frameNo % 9 == 0 || have == n) {
                // The canvas of this frame matches drawing from the start: the committed strokes
                // and the first [have] points of this one.
                final scratch = await raster.rasterize(frame, [...committed, _prefix(stroke, have)]);
                final a = await _pixels(live.live), b = await _pixels(scratch);
                scratch.dispose();
                expect(listEquals(a, b), isTrue, reason: '${cs.name}, seed $seed, frame $frameNo ($have / $n points)');
              }
            }
            // No more points: another update does not change the canvas.
            final before = await _pixels(live.live);
            await live.update(stroke);
            expect(listEquals(before, await _pixels(live.live)), isTrue, reason: '${cs.name}: repeated update');
            // It also matches continuing on the committed coverage with the whole stroke, as the
            // coverage cache does.
            final cont = await raster.rasterize(frame, [stroke], base: base);
            expect(listEquals(before, await _pixels(cont)), isTrue, reason: '${cs.name}: continued on base');
            cont.dispose();
            if (seed == 1) {
              final sorted = [...live.areas]..sort();
              stats.addAll({
                'points': n,
                'frames': live.frames,
                'dirtyPx_p50': sorted[sorted.length ~/ 2].round(),
                'dirtyPx_max': sorted.last.round(),
                'draws_max': live.draws.reduce(math.max),
                'draws_mean': double.parse((live.draws.reduce((a, b) => a + b) / live.draws.length).toStringAsFixed(2)),
                'midPasses_max': live.midPasses.reduce(math.max),
                'midPasses_total': live.midPasses.reduce((a, b) => a + b),
              });
            }
          } finally {
            live.dispose();
          }
        }
      } finally {
        base.dispose();
      }
      // ignore: avoid_print
      print('S11CAP|${jsonEncode(stats)}');
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  for (final (name, w, h, box, step) in [
    ('3000 points scribbled in a small area', 400, 300, const ui.Rect.fromLTWH(150, 100, 90, 70), 7.0),
    ('3000 points over a large area (across cell lines)', 1300, 700, const ui.Rect.fromLTWH(200, 50, 900, 600), 24.0),
  ]) {
    test('$name: after the first frame at most 3 intermediate passes per frame, and in total at most 5% of the number of frames', () async {
      final raster = StrokeRasterizer(shaders);
      final frame = RasterFrame.covering(w.toDouble(), h.toDouble(), w, h);
      final base = await raster.rasterize(frame, const []);
      final stroke = _walk(math.Random(7), 's_live', 3000, radius: 20, flow: 0.5, step: step, box: box);
      final live = LiveCoverage(raster, frame, base);
      try {
        for (var have = 4; have <= 3000; have += 4) {
          await live.update(_prefix(stroke, have));
          if (have % 300 != 0) continue;
          final scratch = await raster.rasterize(frame, [_prefix(stroke, have)]);
          final a = await _pixels(live.live), b = await _pixels(scratch);
          scratch.dispose();
          expect(listEquals(a, b), isTrue, reason: '$name: first $have points');
        }
        final mid = live.midPasses.skip(1).toList();
        final total = mid.reduce((a, b) => a + b);
        // ignore: avoid_print
        print('S11CAP|${jsonEncode({'case': name, 'frames': live.frames, 'mid_max': mid.reduce(math.max), 'mid_total': total, 'draws_max': live.draws.reduce(math.max)})}');
        expect(mid.reduce(math.max), lessThanOrEqualTo(3));
        expect(total, lessThanOrEqualTo(live.frames * 0.05));
        expect(live.fold.bytes, lessThanOrEqualTo(StrokeFold.kBudgetBytes));
      } finally {
        live.dispose();
        base.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  }
}
