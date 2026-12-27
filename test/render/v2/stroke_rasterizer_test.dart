// Stroke rasterizer and accumulation within a stroke:
// - flow = 1: the cross section of a straight stroke is the falloff of the tip, whatever the point
//   density and the LOD.
// - flow < 1: painting over the same place within a stroke gets darker, independent of the point
//   density and never beyond the result of flow = 1.
// - Matches a numerical integral in Dart (several blocks, end caps, taps); compositing of paint /
//   erase / opacity.
// - No advanced blend modes or saveLayer. Up to 8 blocks are one draw. Longer strokes are split
//   into regions with one draw each, and small regions that cannot be split relay through an 8-bit
//   intermediate. The number of blocks per draw and rasterizing the canvas midway do not change a
//   byte.
// - A stroke being painted continues on the folded image (`StrokeFold`): same bytes as drawing from
//   the first block, and the number of intermediate passes does not grow with the stroke.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/raster/live_stroke_tracker.dart';
import 'package:lightkiln/render/raster/stroke_fold.dart';
import 'package:lightkiln/render/raster/stroke_gate.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';

import '../../helpers/render_helpers.dart';

Stroke stroke(
  List<Vec2> pts, {
  double radius = 20,
  double hardness = 0.5,
  double flow = 1,
  double opacity = 1,
  StrokeMode mode = StrokeMode.paint,
  String id = 's_test',
}) => Stroke(
  id: NodeId(id),
  mode: mode,
  radius: radius,
  hardness: hardness,
  flow: flow,
  opacity: opacity,
  points: StrokePoints.fromVecs(pts),
);

/// [n] evenly spaced points from [a] to [b], both included.
List<Vec2> line(Vec2 a, Vec2 b, int n) => [
  for (var i = 0; i < n; i++) a + (b - a) * (i / (n - 1)),
];

/// Coverage (alpha) in 0..1.
Future<Float64List> coverage(StrokeRasterizer r, RasterFrame f, List<Stroke> s) async {
  final img = await r.rasterize(f, s);
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  img.dispose();
  final px = bd!.buffer.asUint8List();
  return Float64List.fromList([for (var i = 3; i < px.length; i += 4) px[i] / 255]);
}

/// Tip profile, the same as tipEdges / tipF in dab_coverage.frag, with [aa] in C pixels. For r·(1 +
/// h) ≥ aa it is the value of the tip; for thinner ones see [reference].
double tip(double d, double r, double h, double aa) {
  final w = (1 - h) * r;
  final e = math.max(0.0, aa - w) / 2;
  final inner = math.max(r - w - e, 0.0), outer = r + e;
  if (d <= inner) return 1;
  if (d >= outer) return 0;
  final t = (d - inner) / (outer - inner);
  return 1 - t * t * (3 - 2 * t);
}

double distToSeg(Vec2 p, Vec2 a, Vec2 b) {
  final ab = b - a;
  final l2 = ab.dot(ab);
  final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
  return (p - (a + ab * t)).length;
}

/// Dart reference: c = min(fMax, 1 − (1 − flow)^F), with F as a finely divided sum that
/// approximates the arc length integral.
///
/// Thin lines (r·(1 + h) < aa) are computed at r* = aa / (1 + h) and multiplied by k = r·(1 + h) /
/// aa. For a constant radius this also holds for fMax and for the interpolation between blocks.
double reference(Stroke s, Vec2 p, double aa) {
  final h = s.hardness, area = s.radius * (1 + h);
  if (area < aa) return area / aa * _referenceAt(s, aa / (1 + h), p, aa);
  return _referenceAt(s, s.radius, p, aa);
}

double _referenceAt(Stroke s, double r, Vec2 p, double aa) {
  final pts = s.points.points.toList();
  final h = s.hardness;
  double fMax = 0, f = 0;
  if (pts.length == 1) {
    fMax = tip((p - pts[0]).length, r, h, aa);
    f = fMax;
  } else {
    for (var i = 0; i + 1 < pts.length; i++) {
      fMax = math.max(fMax, tip(distToSeg(p, pts[i], pts[i + 1]), r, h, aa));
      final len = (pts[i + 1] - pts[i]).length;
      const n = 400;
      for (var k = 0; k < n; k++) {
        final q = pts[i] + (pts[i + 1] - pts[i]) * ((k + 0.5) / n);
        f += tip((p - q).length, r, h, aa) * len / n;
      }
    }
    f /= 0.5 * r;
    f += 0.5 * tip((p - pts.first).length, r, h, aa) + 0.5 * tip((p - pts.last).length, r, h, aa);
  }
  if (s.flow >= 1) return fMax;
  return math.min(fMax, 1 - math.pow(1 - s.flow, f).toDouble());
}

void main() {
  late ShaderRegistry shaders;
  late StrokeRasterizer raster;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    raster = StrokeRasterizer(shaders);
  });

  // A C area of 200×100 at L0.
  const f0 = RasterFrame(ui.Rect.fromLTWH(0, 0, 200, 100), 200, 100);
  // The same area at LOD 1 / LOD 2.
  const f1 = RasterFrame(ui.Rect.fromLTWH(0, 0, 200, 100), 100, 50);
  const f2 = RasterFrame(ui.Rect.fromLTWH(0, 0, 200, 100), 50, 25);

  group('flow = 1: cross section = tip profile', () {
    for (final h in [0.0, 0.5, 0.9]) {
      test('hardness $h: 2 points, 81 points and uneven points give the same result, equal to the tip profile', () async {
        const a = Vec2(20, 50), b = Vec2(180, 50);
        final rnd = math.Random(7);
        final uneven = [
          a,
          for (var i = 0; i < 30; i++) Vec2(20 + 160 * rnd.nextDouble(), 50),
          b,
        ]..sort((p, q) => p.x.compareTo(q.x));
        final variants = [line(a, b, 2), line(a, b, 81), uneven];
        final covs = [
          for (final v in variants) await coverage(raster, f0, [stroke(v, hardness: h)]),
        ];
        var maxErr = 0.0;
        for (var y = 0; y < 100; y++) {
          for (var x = 60; x < 140; x++) {
            final want = tip((y + 0.5 - 50).abs(), 20, h, 1);
            for (final c in covs) {
              maxErr = math.max(maxErr, (c[y * 200 + x] - want).abs());
            }
          }
        }
        expect(maxErr, lessThanOrEqualTo(1.5 / 255), reason: 'largest error ${maxErr * 255}/255');
      });
    }

    test('independent of the LOD: at the pixel centers of LOD 1 and LOD 2 it equals the same tip profile', () async {
      final s = stroke(line(const Vec2(20, 50), const Vec2(180, 50), 9), hardness: 0.5);
      for (final (frame, k) in [(f1, 1), (f2, 2)]) {
        final c = await coverage(raster, frame, [s]);
        var maxErr = 0.0;
        for (var j = 0; j < frame.height; j++) {
          for (var i = frame.width * 3 ~/ 10; i < frame.width * 7 ~/ 10; i++) {
            final p = frame.centerOf(i, j);
            // The soft edge of 10 C pixels is wider than the antialiasing (1 LOD pixel = 2^k C
            // pixels), so the profile stays.
            final want = tip((p.y - 50).abs(), 20, 0.5, 0);
            maxErr = math.max(maxErr, (c[j * frame.width + i] - want).abs());
          }
        }
        expect(maxErr, lessThanOrEqualTo(1.5 / 255), reason: 'LOD $k: ${maxErr * 255}/255');
      }
    });
  });

  group('flow < 1: painting over the same place gets darker, independent of the point density', () {
    test('three passes are darker than one but not beyond flow = 1; sparse and dense points give the same result', () async {
      const a = Vec2(20, 50), b = Vec2(180, 50);
      List<Vec2> passes(int n, int perPass) => [
        for (var k = 0; k < n; k++)
          ...(k.isEven ? line(a, b, perPass) : line(b, a, perPass)).skip(k == 0 ? 0 : 1),
      ];
      final one = await coverage(raster, f0, [stroke(passes(1, 5), flow: 0.2, hardness: 0.3)]);
      final threeSparse = await coverage(raster, f0, [stroke(passes(3, 5), flow: 0.2, hardness: 0.3)]);
      final threeDense = await coverage(raster, f0, [stroke(passes(3, 70), flow: 0.2, hardness: 0.3)]);
      final full = await coverage(raster, f0, [stroke(passes(1, 5), flow: 1, hardness: 0.3)]);
      var deeper = 0, maxDiff = 0.0;
      for (var y = 35; y < 65; y++) {
        for (var x = 60; x < 140; x++) {
          final i = y * 200 + x;
          if (threeSparse[i] > one[i] + 2 / 255) deeper++;
          expect(threeSparse[i], lessThanOrEqualTo(full[i] + 1.5 / 255));
          maxDiff = math.max(maxDiff, (threeSparse[i] - threeDense[i]).abs());
        }
      }
      expect(deeper, greaterThan(30 * 80 * 0.8), reason: 'three passes should be clearly darker than one');
      expect(maxDiff, lessThanOrEqualTo(2 / 255), reason: 'other point density: ${maxDiff * 255}/255');
    });

    test('matches the arc length integral in Dart (several blocks, end caps)', () async {
      // A curve with 100 points: 4 blocks.
      final pts = [
        for (var i = 0; i < 100; i++)
          Vec2(30 + i * 1.4, 50 + 22 * math.sin(i / 99 * math.pi * 2)),
      ];
      for (final s in [
        stroke(pts, flow: 0.3, hardness: 0.3, radius: 14),
        stroke(pts, flow: 0.7, hardness: 0.9, radius: 9),
      ]) {
        final c = await coverage(raster, f0, [s]);
        var maxErr = 0.0;
        for (var y = 0; y < 100; y += 2) {
          for (var x = 0; x < 200; x += 2) {
            final want = reference(s, Vec2(x + 0.5, y + 0.5), 1);
            maxErr = math.max(maxErr, (c[y * 200 + x] - want).abs());
          }
        }
        expect(maxErr, lessThanOrEqualTo(3 / 255), reason: 'flow ${s.flow}: ${maxErr * 255}/255');
      }
    });

    test('thin lines (r·(1 + h) < aa): match the Dart reference (k × the value at r*; two blocks, end caps, tap)', () async {
      final pts = [for (var i = 0; i < 40; i++) Vec2(60 + i * 2.5, 50 + 15 * math.sin(i / 39 * math.pi * 2))];
      for (final s in [
        stroke(pts, flow: 0.3, hardness: 0.3, radius: 0.4),
        stroke(pts, flow: 1, hardness: 0.9, radius: 0.2),
        stroke([const Vec2(100.3, 49.6)], flow: 0.4, hardness: 0.5, radius: 0.3),
      ]) {
        final c = await coverage(raster, f0, [s]);
        var maxErr = 0.0;
        for (var y = 25; y < 76; y += 2) {
          for (var x = 50; x < 170; x += 2) {
            final want = reference(s, Vec2(x + 0.5, y + 0.5), 1);
            maxErr = math.max(maxErr, (c[y * 200 + x] - want).abs());
          }
        }
        expect(maxErr, lessThanOrEqualTo(3 / 255), reason: 'radius ${s.radius}, flow ${s.flow}: ${maxErr * 255}/255');
      }
    });

    test('tap: center = flow, edge follows the tip profile', () async {
      final s = stroke([const Vec2(100, 50)], flow: 0.4, hardness: 0.5, radius: 20);
      final c = await coverage(raster, f0, [s]);
      expect(c[50 * 200 + 100], closeTo(0.4, 1.5 / 255));
      for (final x in [110, 114, 118]) {
        final want = reference(s, Vec2(x + 0.5, 50.5), 1);
        expect(c[50 * 200 + x], closeTo(want, 1.5 / 255), reason: 'x=$x');
      }
    });
  });

  group('between strokes', () {
    test('paint = srcOver, erase = dstOut, opacity is the maximum of a stroke', () async {
      final paint = stroke(line(const Vec2(20, 50), const Vec2(180, 50), 2), hardness: 1, radius: 30);
      final half = stroke(
        line(const Vec2(100, 10), const Vec2(100, 90), 2),
        hardness: 1,
        radius: 10,
        opacity: 0.5,
        id: 's_half',
      );
      final erase = stroke(
        line(const Vec2(150, 10), const Vec2(150, 90), 2),
        hardness: 1,
        radius: 10,
        mode: StrokeMode.erase,
        id: 's_erase',
      );
      final c = await coverage(raster, f0, [half, paint, erase]);
      expect(c[50 * 200 + 60], closeTo(1, 1 / 255), reason: 'only paint');
      expect(c[50 * 200 + 150], closeTo(0, 1 / 255), reason: 'erased');
      expect(c[90 * 200 + 60], closeTo(0, 1 / 255), reason: 'outside both strokes');
      expect(c[5 * 200 + 60], closeTo(0, 1 / 255));
      final halfOnly = await coverage(raster, f0, [half]);
      expect(halfOnly[30 * 200 + 100], closeTo(0.5, 1 / 255), reason: 'opacity 0.5 is the maximum');
      // half and then paint: srcOver gives 1.
      expect(c[50 * 200 + 100], closeTo(1, 1 / 255));
    });
  });

  group('a stroke split into several draws', () {
    tearDown(() {
      StrokeRasterizer.debugChunksPerDraw = null;
      StrokeRasterizer.debugTempBudgetBytes = null;
      debugUseSyncRaster = null;
    });

    /// Deterministic random walk: [n] points with step [step], bouncing off the edges of [w]×[h].
    List<Vec2> walk(int seed, int n, double step, double w, double h) {
      final r = math.Random(seed);
      var x = r.nextDouble() * w, y = r.nextDouble() * h, th = r.nextDouble() * 6.28;
      final out = <Vec2>[Vec2(x, y)];
      for (var i = 1; i < n; i++) {
        th += (r.nextDouble() - 0.5) * 0.9;
        x += math.cos(th) * step;
        y += math.sin(th) * step;
        if (x < 0 || x > w) th = math.pi - th;
        if (y < 0 || y > h) th = -th;
        x = x.clamp(0, w);
        y = y.clamp(0, h);
        out.add(Vec2(x, y));
      }
      return out;
    }

    Future<Uint8List> alphaBytes(RasterFrame f, List<Stroke> strokes) async {
      final img = await raster.rasterize(f, strokes);
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      img.dispose();
      final px = bd!.buffer.asUint8List();
      return Uint8List.fromList([for (var i = 3; i < px.length; i += 4) px[i]]);
    }

    // A canvas of 400×300, and one that covers only a part of canonical space with an origin other
    // than 0, like the sub-frame of a retouch stroke.
    const whole = RasterFrame(ui.Rect.fromLTWH(0, 0, 400, 300), 400, 300);
    const part = RasterFrame(ui.Rect.fromLTWH(37, 21, 240, 180), 240, 180);
    final sets = <String, List<Stroke>>{
      '14 blocks, flow < 1': [stroke(walk(4, 420, 4, 400, 300), flow: 0.15, hardness: 0.5, radius: 22)],
      '40 blocks, flow = 1': [stroke(walk(5, 1230, 2.5, 400, 300), hardness: 0.8, radius: 9)],
      '40 blocks, flow < 1': [stroke(walk(6, 1230, 2.5, 400, 300), flow: 0.1, hardness: 0.2, radius: 12)],
      'overlapping strokes (opacity, erase)': [
        stroke(walk(10, 80, 7, 400, 300), radius: 30, hardness: 0.2, id: 'a'),
        stroke(walk(11, 300, 5, 400, 300), radius: 16, opacity: 0.5, flow: 0.6, id: 'b'),
        stroke(walk(12, 90, 7, 400, 300), radius: 25, mode: StrokeMode.erase, hardness: 0.7, id: 'c'),
        stroke(walk(13, 500, 3, 400, 300), radius: 12, opacity: 0.37, flow: 0.3, mode: StrokeMode.erase, id: 'd'),
        stroke(walk(14, 60, 9, 400, 300), radius: 40, opacity: 0.8, hardness: 0, id: 'e'),
      ],
      'painted in from outside the canvas': [
        stroke(
          [for (var i = 0; i < 400; i++) Vec2(-700 + i * 3.0, 150 + 60 * math.sin(i / 17))],
          radius: 20,
          flow: 0.4,
        ),
      ],
    };

    for (final e in sets.entries) {
      test('${e.key}: neither the number of blocks per draw nor rasterizing midway changes the result', () async {
        for (final frame in [whole, part]) {
          final byApi = <Uint8List>[];
          // Compare each rasterization API separately; a real backend uses only one.
          for (final sync in [true, false]) {
            debugUseSyncRaster = sync;
            final want = await alphaBytes(frame, e.value);
            byApi.add(want);
            for (final (k, budget) in <(int, int?)>[(1, null), (3, null), (3, 1), (8, 1), (2, 1)]) {
              StrokeRasterizer.debugChunksPerDraw = k;
              StrokeRasterizer.debugTempBudgetBytes = budget;
              final got = await alphaBytes(frame, e.value);
              StrokeRasterizer.debugChunksPerDraw = null;
              StrokeRasterizer.debugTempBudgetBytes = null;
              var diff = 0;
              for (var i = 0; i < want.length; i++) {
                if (want[i] != got[i]) diff++;
              }
              expect(diff, 0, reason: '${e.key}: sync $sync, $k blocks per draw, budget $budget: $diff pixels differ');
            }
          }
          debugUseSyncRaster = null;
          // Between the APIs: in flutter_tester, toImage and toImageSync round blend results on a
          // rounding boundary in different directions (with opacity 0.5, 0.5 · k / 255 · 255 = k /
          // 2), a difference of 1 level.
          var maxDiff = 0;
          for (var i = 0; i < byApi[0].length; i++) {
            maxDiff = math.max(maxDiff, (byApi[0][i] - byApi[1][i]).abs());
          }
          expect(maxDiff, lessThanOrEqualTo(1), reason: '${e.key}: the two rasterization APIs differ by $maxDiff levels');
        }
      });
    }

    test('long strokes are split into regions with one draw each; only small regions that cannot be split use intermediate passes', () async {
      Future<(int, int)> run(List<Vec2> pts, {double radius = 8}) async {
        (await raster.rasterize(whole, [stroke(pts, radius: radius)])).dispose();
        return (raster.debugLastDraws, raster.debugLastIntermediatePasses);
      }

      // Up to 8 blocks: one draw, no split.
      expect(await run(walk(21, 8 * 31 + 1, 3, 400, 300)), (1, 0));
      // A long stroke that does not return (40 blocks along the diagonal): several regions, no
      // intermediate passes.
      final long = [for (var i = 0; i < 40 * 31 + 1; i++) Vec2(10 + i * 0.3, 10 + i * 0.22)];
      final (draws, passes) = await run(long, radius: 6);
      expect(draws, inInclusiveRange(2, 40));
      expect(passes, 0);
      // 20 blocks scribbled in a small area: cannot be split and relays in one region (20 blocks =
      // 2 intermediate passes + 1 draw).
      final blob = [
        for (var i = 0; i < 20 * 31 + 1; i++)
          Vec2(200 + 10 * math.cos(i * 0.7), 150 + 10 * math.sin(i * 1.1)),
      ];
      final (blobDraws, blobPasses) = await run(blob, radius: 20);
      expect(blobPasses, greaterThanOrEqualTo(2));
      expect(blobPasses, blobDraws * 2, reason: '20 blocks per region: 2 intermediate passes + 1 draw');
    });

    test('regions do not overlap, cover all blocks, and each has the blocks that intersect it', () {
      final rnd = math.Random(5);
      for (var round = 0; round < 40; round++) {
        final rects = [
          for (var i = 0; i < 2 + rnd.nextInt(40); i++)
            ui.Rect.fromLTWH(
              rnd.nextInt(900).toDouble(),
              rnd.nextInt(700).toDouble(),
              8.0 + rnd.nextInt(round.isEven ? 120 : 600),
              8.0 + rnd.nextInt(round.isEven ? 120 : 600),
            ),
        ];
        final bounds = rects.reduce((a, b) => a.expandToInclude(b));
        final regions = StrokeRasterizer.planRegions(bounds, rects, 8);
        for (final (i, a) in regions.indexed) {
          // Its blocks are exactly those that intersect it, in the same order.
          expect(a.chunks, [for (var k = 0; k < rects.length; k++) if (rects[k].overlaps(a.rect)) k]);
          expect(a.chunks, isNotEmpty);
          // Regions with more than 8 blocks (which relay) stay within the size limit for relays.
          if (a.chunks.length > 8) {
            expect(math.max(a.rect.width, a.rect.height), lessThanOrEqualTo(kStrokeMaxChainRegion));
          }
          for (final b in regions.skip(i + 1)) {
            expect(a.rect.overlaps(b.rect), isFalse, reason: 'round $round: ${a.rect} overlaps ${b.rect}');
          }
        }
        // No more intermediate passes than relaying over the whole bounds, when those are within
        // the limit for relays.
        if (math.max(bounds.width, bounds.height) <= kStrokeMaxChainRegion) {
          final passes = regions.fold(0, (n, a) => n + (a.chunks.length - 1) ~/ 8);
          expect(passes, lessThanOrEqualTo((rects.length - 1) ~/ 8), reason: 'round $round');
        }
        // The area of every block is covered by regions.
        for (final (k, r) in rects.indexed) {
          var covered = 0.0;
          for (final a in regions) {
            final x = a.rect.intersect(r);
            if (x.width > 0 && x.height > 0) covered += x.width * x.height;
          }
          expect(covered, r.width * r.height, reason: 'round $round: block $k is not fully covered');
        }
      }
    });

    test('a stroke with several draws matches the arc length integral in Dart', () async {
      // 14 blocks in several regions with different blocks. Each block quantizes once, so the error
      // is slightly larger than with 4 blocks.
      final s = stroke(
        [for (var i = 0; i < 420; i++) Vec2(20 + i * 0.85, 150 + 90 * math.sin(i / 419 * math.pi * 6))],
        flow: 0.3,
        hardness: 0.3,
        radius: 14,
      );
      final c = await coverage(raster, whole, [s]);
      expect(raster.debugLastDraws, greaterThan(1));
      var maxErr = 0.0;
      for (var y = 0; y < 300; y += 3) {
        for (var x = 0; x < 400; x += 3) {
          final want = reference(s, Vec2(x + 0.5, y + 0.5), 1);
          maxErr = math.max(maxErr, (c[y * 400 + x] - want).abs());
        }
      }
      // ignore: avoid_print
      print('several draws against the Dart reference: largest error ${(maxErr * 255).toStringAsFixed(2)}/255');
      expect(maxErr, lessThanOrEqualTo(4 / 255), reason: '${maxErr * 255}/255');
    });
  });

  group('a stroke being painted: continues on the folded image', () {
    tearDown(() {
      StrokeRasterizer.debugChunksPerDraw = null;
      StrokeRasterizer.debugTempBudgetBytes = null;
      StrokeFold.debugBudgetBytes = null;
      debugUseSyncRaster = null;
    });

    // The canvas crosses the cell lines (1024), and the scribbled area lies on the corner shared by
    // four cells.
    const frame = RasterFrame(ui.Rect.fromLTWH(0, 0, 1300, 1200), 1300, 1200);
    const canvas = ui.Rect.fromLTWH(0, 0, 1300, 1200);
    const box = ui.Rect.fromLTWH(930, 960, 190, 130);

    /// A stroke scribbled inside [b]; [pressure01] gives the pressure by point index.
    Stroke scrub(
      int seed,
      int n, {
      ui.Rect b = box,
      double step = 6,
      double radius = 14,
      double hardness = 0.6,
      double flow = 1,
      double opacity = 1,
      StrokeMode mode = StrokeMode.paint,
      PressureMapping pressure = PressureMapping.none,
      double Function(int i)? pressure01,
    }) {
      final r = math.Random(seed);
      var x = b.center.dx, y = b.center.dy, th = r.nextDouble() * 6.28;
      final pts = <Vec2>[];
      for (var i = 0; i < n; i++) {
        pts.add(Vec2(x, y));
        th += (r.nextDouble() - 0.5) * 0.8;
        final s = step * (0.3 + 1.4 * r.nextDouble());
        x += math.cos(th) * s;
        y += math.sin(th) * s;
        if (x < b.left || x > b.right) th = math.pi - th;
        if (y < b.top || y > b.bottom) th = -th;
        x = x.clamp(b.left, b.right);
        y = y.clamp(b.top, b.bottom);
      }
      return Stroke(
        id: const NodeId('s_live'),
        mode: mode,
        radius: radius,
        hardness: hardness,
        flow: flow,
        opacity: opacity,
        pressure: pressure,
        points: StrokePoints.fromVecs(
          pts,
          pressure01: [for (var i = 0; i < n; i++) pressure01?.call(i) ?? r.nextDouble()],
        ),
      );
    }

    Stroke prefix(Stroke s, int n) => s.copyWith(
      points: StrokePoints(
        xy: Float32List.sublistView(s.points.xy, 0, 2 * n),
        pressure: Uint8List.sublistView(s.points.pressure, 0, n),
        dt: Uint16List.sublistView(s.points.dt, 0, n),
      ),
    );

    // A committed stroke below, which makes the erase strokes visible.
    final under = stroke(
      [const Vec2(900, 940), const Vec2(1150, 1000), const Vec2(900, 1060), const Vec2(1150, 1110)],
      radius: 60,
      hardness: 0.3,
      opacity: 0.8,
      id: 's_under',
    );

    Future<Uint8List> bytes(ui.Image img) async {
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      img.dispose();
      return bd!.buffer.asUint8List();
    }

    // Color gate: patches of 24 px with similar colors; the reference color is that of the patch
    // under the point.
    int tone(int cell, int channel) => 96 + (cell * 37 + channel * 53 + (cell * cell) % 29) % 72;
    int cellOf(double x, double y) =>
        (x ~/ 24).clamp(0, 1299 ~/ 24) + 61 * (y ~/ 24).clamp(0, 1199 ~/ 24);
    late ui.Image guide;
    setUpAll(() async {
      final rgba = Uint8List(1300 * 1200 * 4);
      for (var y = 0, o = 0; y < 1200; y++) {
        for (var x = 0; x < 1300; x++, o += 4) {
          final c = cellOf(x + 0.5, y + 0.5);
          for (var k = 0; k < 3; k++) {
            rgba[o + k] = tone(c, k);
          }
          rgba[o + 3] = 255;
        }
      }
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(rgba, 1300, 1200, ui.PixelFormat.rgba8888, done.complete);
      guide = await done.future;
    });
    tearDownAll(() => guide.dispose());
    StrokeGate gate() => StrokeGate(
      guide: guide,
      guideRect: canvas,
      layerRect: canvas,
      tolerance: 0.15,
      refsOf: (s) => Uint8List.fromList([
        for (var i = 0; i < s.points.length; i++)
          for (var k = 0; k < 3; k++) tone(cellOf(s.points.x(i), s.points.y(i)), k),
      ]),
    );

    /// Draws [s] in [region] and checks that using [fold] gives the same bytes as not using it.
    /// Returns the intermediate passes and draws used with it.
    Future<({int mid, int draws})> same(
      StrokeFold fold,
      Stroke s,
      ui.Rect region,
      String reason, {
      bool gated = false,
    }) async {
      Future<ui.Image> draw(StrokeFold? fold) => gated
          ? raster.rasterizeGated(frame, [under, s], gate(), region: region, fold: fold)
          : raster.rasterize(frame, [under, s], region: region, fold: fold);
      final got = await draw(fold);
      final used = (mid: raster.debugLastIntermediatePasses, draws: raster.debugLastDraws);
      final a = await bytes(got), b = await bytes(await draw(null));
      var diff = 0;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) diff++;
      }
      expect(diff, 0, reason: '$reason, $region: $diff bytes differ');
      return used;
    }

    final kinds = <String, Stroke Function()>{
      'flow 1': () => scrub(1, 700),
      'flow 0.1, soft edge': () => scrub(2, 700, flow: 0.1, hardness: 0.2, radius: 18),
      'pressure controls size and flow, erase, opacity 0.7': () => scrub(
        3, 600, //
        radius: 20, flow: 0.6, opacity: 0.7, mode: StrokeMode.erase,
        pressure: const PressureMapping(size: true, flow: true, minSize: 0.2),
      ),
      'thin line': () => scrub(4, 600, radius: 0.4, flow: 0.5, step: 4, b: const ui.Rect.fromLTWH(1000, 1005, 50, 40)),
      'full pressure at the start, lighter later': () => scrub(
        5, 700, //
        radius: 16, pressure: const PressureMapping(flow: true), pressure01: (i) => i < 420 ? 1 : 0.3,
      ),
    };

    for (final (gated, e) in [
      for (final e in kinds.entries) (false, e),
      for (final e in kinds.entries.where((e) => e.key != 'thin line')) (true, e),
    ]) {
      test('${e.key}${gated ? ', color gate' : ''}: for random prefixes and regions, every draw matches drawing from the first block', () async {
        final full = e.value();
        final n = full.points.length;
        for (final (perDraw, sync, keep) in <(int, bool, int?)>[
          if (gated) ...[
            (7, true, null), (2, false, 300000), (7, true, 1), //
          ] else ...[
            (8, true, null), (8, false, null), (3, true, null), (3, false, 300000), (1, true, null), (8, true, 1), //
          ],
        ]) {
          StrokeRasterizer.debugChunksPerDraw = perDraw;
          debugUseSyncRaster = sync;
          StrokeFold.debugBudgetBytes = keep;
          final r = math.Random(perDraw * 10 + (sync ? 1 : 0));
          final tracker = LiveStrokeTracker(frame);
          final fold = StrokeFold(frame, canvas, tracker: tracker);
          final name = '${e.key}, $perDraw blocks per draw, sync $sync, limit $keep';
          try {
            var have = 0, passes = 0;
            while (have < n) {
              have = math.min(n, have + 1 + r.nextInt(30));
              final s = prefix(full, have);
              final d = tracker.advance(s)!.intersect(canvas);
              passes += (await same(fold, s, d, '$name, first $have points', gated: gated)).mid;
              if (r.nextInt(5) == 0) {
                // Draw the same prefix elsewhere, as for another target in the viewport; the stroke
                // may not touch it at all.
                final at = ui.Rect.fromLTWH(
                  880 + r.nextInt(150).toDouble(), 900 + r.nextInt(120).toDouble(), //
                  40 + r.nextInt(180).toDouble(), 40 + r.nextInt(140).toDouble(),
                );
                passes += (await same(fold, s, at, '$name, first $have points, elsewhere', gated: gated)).mid;
              }
            }
            expect(passes, greaterThan(0), reason: '$name: nothing was folded');
            if (keep == 1) expect(fold.bytes, 0, reason: name);
            if (keep != null) expect(fold.bytes, lessThanOrEqualTo(keep), reason: name);
          } finally {
            fold.dispose();
          }
          expect(fold.debugImages, 0);
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('other parameters, changed folded points, a shorter polyline or a dropped cell: the kept image is not used and the result is the same', () async {
      final fold = StrokeFold(frame, canvas);
      addTearDown(fold.dispose);
      final a = scrub(11, 700, flow: 0.5);
      Future<void> at(Stroke s, String reason) => same(fold, s, box.inflate(30), reason);
      await at(prefix(a, 600), '600 points');
      expect(fold.debugImages, greaterThan(0));
      await at(prefix(a, 640), 'continued');
      final others = <String, Stroke>{
        'radius': prefix(a, 660).copyWith(radius: 19),
        'hardness': prefix(a, 660).copyWith(radius: 19, hardness: 0.1),
        'flow': prefix(a, 660).copyWith(radius: 19, hardness: 0.1, flow: 0.2),
        'shorter': prefix(a, 80).copyWith(radius: 19, hardness: 0.1, flow: 0.2),
        'longer again': prefix(a, 700).copyWith(radius: 19, hardness: 0.1, flow: 0.2),
        'same number of points, other points': scrub(12, 700).copyWith(radius: 19, hardness: 0.1, flow: 0.2),
      };
      for (final e in others.entries) {
        await at(e.value, e.key);
      }
      fold.clear();
      await at(others.values.last, 'after dropping everything');
      // A region that reaches outside the kept range counts as not given.
      final small = StrokeFold(frame, box);
      addTearDown(small.dispose);
      await same(small, a, box.inflate(30), 'range too small');
      expect(small.debugImages, 0);
    });

    test('polyline gets shorter and ends exactly at the last point of the last folded block: that point is now the end, so the kept image is not used', () async {
      StrokeRasterizer.debugChunksPerDraw = 1;
      final fold = StrokeFold(frame, canvas);
      addTearDown(fold.dispose);
      // To the right all the way: only the last block touches the end point.
      final s = Stroke(
        id: const NodeId('s_live'),
        mode: StrokeMode.paint,
        radius: 14,
        hardness: 0.6,
        flow: 0.1,
        points: StrokePoints.fromVecs([for (var i = 0; i < 300; i++) Vec2(700 + 1.8 * i, 800)]),
      );
      const region = ui.Rect.fromLTWH(680, 770, 600, 60);
      final head = LiveStrokeTracker.finalChunks(300) * (kStrokeChunkPoints - 1) + 1;
      for (final n in [head, head + 1]) {
        await same(fold, s, region, '300 points');
        expect(fold.debugImages, greaterThan(0));
        await same(fold, prefix(s, n), region, 'shortened to $n points');
      }
    });

    test('up to 250 points: nothing is folded, with the same number of draws and intermediate passes as without', () async {
      final fold = StrokeFold(frame, canvas);
      addTearDown(fold.dispose);
      final s = scrub(13, 249, flow: 0.5);
      for (var n = 1; n <= 249; n += 8) {
        final p = prefix(s, n), region = box.inflate(30);
        (await raster.rasterize(frame, [under, p], region: region)).dispose();
        final want = (mid: raster.debugLastIntermediatePasses, draws: raster.debugLastDraws);
        expect(await same(fold, p, region, 'first $n points'), want, reason: 'first $n points');
        expect(want.mid, 0);
        expect(fold.debugImages, 0);
      }
    });
  });
}
