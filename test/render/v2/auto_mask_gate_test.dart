// Rasterization of strokes with a color gate (`dab_coverage_gated.frag`). Also in the raster group
// of the device suite.
// - Values written to the coverage canvas and the relay's intermediates, against the Dart reference
//   (test/helpers/auto_mask_reference.dart).
// - With a gate of constant 1 the result is bit-identical to the shader without a gate.
// - Tiles match the whole region, and any number of chunks per draw and the relay match the whole
//   stroke.
// - Between LODs, pixels differ by ≥ 0.1 only in the column that straddles a color edge on the
//   coarser level.
// - Erase strokes pass the gate too. Strokes at the edge of the canonical layer and beyond it.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/raster/stroke_gate.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';

import '../../helpers/auto_mask_reference.dart';
import '../../helpers/render_helpers.dart';

const _w = 1536, _h = 1080, _rowH = 360;

void _say(Map<String, Object?> m) {
  // ignore: avoid_print
  print('AUTOMASK|${jsonEncode(m)}');
}

/// Three rows of synthetic edges: a step (dark 60 / bright 190), a gradient 60 px wide, and one
/// with texture on the left. The edge is at [edgeX].
Uint8List _rows(int edgeX) {
  final rnd = math.Random(11);
  final src = Uint8List(_w * _h * 4);
  for (var y = 0; y < _h; y++) {
    final row = y ~/ _rowH;
    for (var x = 0; x < _w; x++) {
      double v;
      if (row == 0) {
        v = x < edgeX ? 60 : 190;
      } else if (row == 1) {
        v = 60 + 130 * ((x - (edgeX - 30)) / 60).clamp(0.0, 1.0);
      } else {
        v = x < edgeX ? 70 + 35 * math.sin(x / 3.1) * math.cos(y / 4.3) + rnd.nextInt(31) - 15 : 185;
      }
      final i = (y * _w + x) * 4;
      src[i] = src[i + 1] = src[i + 2] = (v + rnd.nextInt(5) - 2).round().clamp(0, 255);
      src[i + 3] = 255;
    }
  }
  return src;
}

/// 2×2 average of an image with even sides.
Uint8List _halve(Uint8List a, int w, int h) {
  final ow = w ~/ 2, oh = h ~/ 2;
  final out = Uint8List(ow * oh * 4);
  for (var y = 0; y < oh; y++) {
    for (var x = 0; x < ow; x++) {
      for (var c = 0; c < 4; c++) {
        final s = a[(2 * y * w + 2 * x) * 4 + c] + a[(2 * y * w + 2 * x + 1) * 4 + c] + a[((2 * y + 1) * w + 2 * x) * 4 + c] + a[((2 * y + 1) * w + 2 * x + 1) * 4 + c];
        out[(y * ow + x) * 4 + c] = (s + 2) ~/ 4;
      }
    }
  }
  return out;
}

Future<ui.Image> _image(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  img.dispose();
  return bd!.buffer.asUint8List();
}

Uint8List _channel(Uint8List rgba, int c) => Uint8List.fromList([for (var i = c; i < rgba.length; i += 4) rgba[i]]);

/// Synthetic canonical layer: the pixels of levels 0, 1 and 2.
class _Scene {
  final List<Uint8List> levels;
  _Scene._(this.levels);
  factory _Scene.rows(int edgeX) {
    final l0 = _rows(edgeX), l1 = _halve(l0, _w, _h);
    return _Scene._([l0, l1, _halve(l1, _w ~/ 2, _h ~/ 2)]);
  }

  /// A layer of one solid color.
  factory _Scene.solid(int v) {
    Uint8List of(int w, int h) => Uint8List(w * h * 4)..fillRange(0, w * h * 4, v);
    return _Scene._([of(_w, _h), of(_w ~/ 2, _h ~/ 2), of(_w ~/ 4, _h ~/ 4)]);
  }

  int width(int m) => _w >> m;
  int height(int m) => _h >> m;
  RasterFrame frame(int m) => RasterFrame(const ui.Rect.fromLTWH(0, 0, 1536, 1080), width(m), height(m));

  /// Reference colors, taken from the finest level whose long edge is at most 1024 (level 1 for
  /// this image).
  Uint8List refsOf(Stroke s) {
    final k = autoMaskRefLevel(_w, _h);
    return strokeRefColors(s.points, frame(k), levels[k]);
  }

  Uint8List crop(int m, ui.Rect r) {
    final w = width(m), rw = r.width.toInt(), rh = r.height.toInt();
    final out = Uint8List(rw * rh * 4);
    for (var y = 0; y < rh; y++) {
      final src = ((r.top.toInt() + y) * w + r.left.toInt()) * 4;
      out.setRange(y * rw * 4, (y + 1) * rw * 4, levels[m], src);
    }
    return out;
  }

  ui.Rect layer(int m) => ui.Rect.fromLTWH(0, 0, width(m).toDouble(), height(m).toDouble());

  AutoMaskReference reference(Stroke s, int m, {double tolerance = 0.15, bool gated = true}) => AutoMaskReference(
    s,
    frame(m),
    tolerance: tolerance,
    refs: refsOf(s),
    guide: levels[m],
    guideLeft: 0,
    guideTop: 0,
    guideWidth: width(m),
    layer: (0, 0, width(m), height(m)),
    gated: gated,
  );
}

Stroke _stroke(
  List<Vec2> pts, {
  double radius = 48,
  double hardness = 0.6,
  double flow = 1,
  double opacity = 1,
  StrokeMode mode = StrokeMode.paint,
  List<double>? pressure,
  String id = 's_gate',
}) => Stroke(
  id: NodeId(id),
  mode: mode,
  radius: radius,
  hardness: hardness,
  flow: flow,
  opacity: opacity,
  pressure: pressure == null ? PressureMapping.none : const PressureMapping(size: true),
  points: StrokePoints.fromVecs(pts, pressure01: pressure),
);

/// A stroke along the edge in row [row], with its center 15 px into the bright side.
Stroke _edgeStroke(int row, {double flow = 1}) =>
    _stroke([Vec2(783, row * _rowH + 70.0), Vec2(783, row * _rowH + 290.0)], flow: flow);

/// Wavy line of [n] points that crosses x = 768 back and forth.
List<Vec2> _wave(int n, {double amp = 60, double top = 30, double bottom = 330}) => [
  for (var i = 0; i < n; i++) Vec2(768 + amp * math.sin(i * 0.21), top + (bottom - top) * i / (n - 1)),
];

void main() {
  late ShaderRegistry shaders;
  late StrokeRasterizer raster;
  late _Scene rows768, rows770;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    raster = StrokeRasterizer(shaders);
    rows768 = _Scene.rows(768);
    rows770 = _Scene.rows(770);
  });

  /// Paints [strokes] with the gate onto [region] of level [m]. The guide covers only [guideRect],
  /// by default the part of the region inside the layer.
  Future<Uint8List> gated(
    _Scene s,
    int m,
    List<Stroke> strokes,
    ui.Rect region, {
    double tolerance = 0.15,
    ui.Rect? guideRect,
    ui.Image? base,
  }) async {
    final g = guideRect ?? region.intersect(s.layer(m));
    final guide = await _image(s.crop(m, g), g.width.toInt(), g.height.toInt());
    try {
      final img = await raster.rasterizeGated(
        s.frame(m),
        strokes,
        StrokeGate(guide: guide, guideRect: g, layerRect: s.layer(m), tolerance: tolerance, refsOf: s.refsOf),
        region: region,
        base: base,
      );
      return _channel(await _bytes(img), 3);
    } finally {
      guide.dispose();
    }
  }

  Future<Uint8List> plain(_Scene s, int m, List<Stroke> strokes, ui.Rect region) async =>
      _channel(await _bytes(await raster.rasterize(s.frame(m), strokes, region: region)), 3);

  /// Compares [alpha], the 8-bit coverage on [region], with the reference of one stroke: largest
  /// difference in levels and number of differing pixels.
  ({int max, int differing}) against(Uint8List alpha, ui.Rect region, AutoMaskReference ref) {
    var maxD = 0, n = 0;
    final w = region.width.toInt(), h = region.height.toInt();
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final want = (ref.at(region.left.toInt() + x, region.top.toInt() + y).alpha * 255).round();
        final d = (alpha[y * w + x] - want).abs();
        if (d > 0) n++;
        maxD = math.max(maxD, d);
      }
    }
    return (max: maxD, differing: n);
  }

  ({int max, int differing}) diff(Uint8List a, Uint8List b) {
    expect(a.length, b.length);
    var maxD = 0, n = 0;
    for (var i = 0; i < a.length; i++) {
      final d = (a[i] - b[i]).abs();
      if (d > 0) n++;
      maxD = math.max(maxD, d);
    }
    return (max: maxD, differing: n);
  }

  const edgeRegion = ui.Rect.fromLTRB(640, 0, 896, 360);

  // Tolerance: the shader computes in float32 and the reference in float64, so a value close to a
  // rounding boundary can go either way. With flow = 1, fRun only goes through max and rounding,
  // which gives at most 1 level. With flow < 1 every chunk rounds the accumulation again and
  // carries the previous error on, which gives at most 2.
  final cases = <(String, Stroke Function(), int)>[
    ('along the step edge, two points', () => _edgeStroke(0), 1),
    ('wave of 200 points (7 chunks)', () => _stroke(_wave(200)), 1),
    ('wave of 200 points, flow 0.3', () => _stroke(_wave(200), flow: 0.3), 2),
    ('wave of 300 points (10 chunks), hardness 0.2', () => _stroke(_wave(300), hardness: 0.2, radius: 30), 1),
    ('wave with size pressure', () => _stroke(_wave(120), pressure: [for (var i = 0; i < 120; i++) 0.2 + 0.6 * (i % 40) / 40]), 1),
    ('size pressure, flow 0.4', () => _stroke(_wave(120), flow: 0.4, pressure: [for (var i = 0; i < 120; i++) 0.2 + 0.6 * (i % 40) / 40]), 2),
    ('thin line (radius 0.4)', () => _stroke(_wave(60), radius: 0.4, hardness: 0.7), 1),
    ('thin line, flow 0.5', () => _stroke(_wave(60), radius: 0.4, hardness: 0.7, flow: 0.5), 2),
    ('single tap', () => _stroke(const [Vec2(775, 180)]), 1),
    ('single tap, flow 0.5', () => _stroke(const [Vec2(775, 180)], flow: 0.5), 2),
  ];

  group('against the reference', () {
    for (final (name, make, limit) in cases) {
      test(name, () async {
        final s = make();
        final got = await gated(rows768, 0, [s], edgeRegion);
        final r = against(got, edgeRegion, rows768.reference(s, 0));
        _say({'t': 'reference', 'case': name, 'maxLevels': r.max, 'differing': r.differing});
        expect(r.max, lessThanOrEqualTo(limit), reason: '$name: largest difference ${r.max} levels, ${r.differing} pixels differ');
        if (name.startsWith('along')) {
          // The center line lies on the bright side: the dark side (x < 768) has no coverage, the
          // bright side has.
          var dark = 0;
          for (var y = 0; y < 360; y++) {
            for (var x = 0; x < 120; x++) {
              dark = math.max(dark, got[y * 256 + x]);
            }
          }
          expect(dark, 0, reason: 'the gate should exclude the dark side');
          expect(got[180 * 256 + 143], 255);
        }
      });
    }

    test('intermediates of the relay (fRun, aRun)', () async {
      for (final flow in [1.0, 0.3]) {
        final s = _stroke(_wave(200), flow: flow);
        final guide = await _image(rows768.crop(0, edgeRegion), 256, 360);
        final gate = StrokeGate(
          guide: guide,
          guideRect: edgeRegion,
          layerRect: rows768.layer(0),
          tolerance: 0.15,
          refsOf: rows768.refsOf,
        );
        final px = await _bytes(await raster.debugIntermediate(rows768.frame(0), s, edgeRegion, 4, gate: gate));
        guide.dispose();
        final ref = rows768.reference(s, 0);
        var maxF = 0, maxA = 0;
        for (var y = 0; y < 360; y++) {
          for (var x = 0; x < 256; x++) {
            final want = ref.at(640 + x, y, chunks: const [0, 1, 2, 3]);
            maxF = math.max(maxF, (px[(y * 256 + x) * 4] - (want.fRun * 255).round()).abs());
            maxA = math.max(maxA, (px[(y * 256 + x) * 4 + 1] - (want.aRun * 255).round()).abs());
          }
        }
        _say({'t': 'intermediate', 'flow': flow, 'maxFRun': maxF, 'maxARun': maxA});
        expect(maxF, lessThanOrEqualTo(1));
        expect(maxA, lessThanOrEqualTo(flow < 1 ? 2 : 0));
      }
    });

    test('the reference without a gate matches dab_coverage.frag, which checks the reference itself', () async {
      for (final (name, make, limit) in cases) {
        final s = make();
        final r = against(await plain(rows768, 0, [s], edgeRegion), edgeRegion, rows768.reference(s, 0, gated: false));
        expect(r.max, lessThanOrEqualTo(limit), reason: '$name: largest difference ${r.max} levels');
      }
    });
  });

  group('gate of constant 1', () {
    final solid = _Scene.solid(128);
    test('is bit-identical to the shader without a gate', () async {
      for (final (name, make, _) in cases) {
        final s = make();
        final d = diff(await gated(solid, 0, [s], edgeRegion), await plain(solid, 0, [s], edgeRegion));
        _say({'t': 'gateOne', 'case': name, 'maxLevels': d.max, 'differing': d.differing});
        expect(d.differing, 0, reason: '$name: ${d.differing} pixels differ, by at most ${d.max} levels');
      }
    });
  });

  group('equivalence', () {
    test('tiles match the whole region (the guide covers only the tile)', () async {
      for (final s in [_stroke(_wave(200)), _stroke(_wave(200), flow: 0.3)]) {
        final whole = await gated(rows768, 0, [s], edgeRegion);
        for (final tile in const [
          ui.Rect.fromLTRB(640, 0, 768, 180),
          ui.Rect.fromLTRB(768, 0, 896, 180),
          ui.Rect.fromLTRB(640, 180, 768, 360),
          ui.Rect.fromLTRB(768, 180, 896, 360),
        ]) {
          final part = await gated(rows768, 0, [s], tile);
          var bad = 0;
          for (var y = 0; y < 180; y++) {
            for (var x = 0; x < 128; x++) {
              if (part[y * 128 + x] != whole[(tile.top.toInt() + y) * 256 + tile.left.toInt() - 640 + x]) bad++;
            }
          }
          expect(bad, 0, reason: '$tile: $bad pixels differ');
        }
      }
    });

    test('any number of chunks per draw and the relay match the whole stroke', () async {
      // Scribble within a small area: its chunks cannot be separated, so they are relayed in
      // groups.
      final scribble = [for (var i = 0; i < 300; i++) Vec2(768 + 40 * math.sin(i * 0.9), 180 + 60 * math.cos(i * 0.37))];
      for (final s in [_stroke(_wave(300)), _stroke(scribble, radius: 30), _stroke(scribble, radius: 30, flow: 0.2)]) {
        final whole = await gated(rows768, 0, [s], edgeRegion);
        try {
          for (final perDraw in [1, 3]) {
            StrokeRasterizer.debugChunksPerDraw = perDraw;
            final d = diff(await gated(rows768, 0, [s], edgeRegion), whole);
            expect(d.differing, 0, reason: '$perDraw chunks per draw: ${d.differing} pixels differ, by at most ${d.max} levels');
          }
          StrokeRasterizer.debugChunksPerDraw = 2;
          StrokeRasterizer.debugTempBudgetBytes = 1;
          final d = diff(await gated(rows768, 0, [s], edgeRegion), whole);
          expect(d.differing, 0, reason: 'rasterized midway: ${d.differing} pixels differ');
        } finally {
          StrokeRasterizer.debugChunksPerDraw = null;
          StrokeRasterizer.debugTempBudgetBytes = null;
        }
        // Compare the relayed result with the reference too.
        final r = against(whole, edgeRegion, rows768.reference(s, 0));
        expect(r.max, lessThanOrEqualTo(s.flow < 1 ? 2 : 1));
      }
    });
  });

  group('different LODs', () {
    for (final edgeX in [768, 770]) {
      test('edge at x = $edgeX: pixels differ by ≥ 0.1 only in the column that straddles the color edge', () async {
        final scene = edgeX == 768 ? rows768 : rows770;
        for (var row = 0; row < 3; row++) {
          final s = _edgeStroke(row);
          final r0 = ui.Rect.fromLTRB(640, row * 360.0, 896, (row + 1) * 360.0);
          final r2 = ui.Rect.fromLTRB(160, row * 90.0, 224, (row + 1) * 90.0);
          final a = await gated(scene, 0, [s], r0), b = await gated(scene, 2, [s], r2);
          var maxD = 0.0, over = 0, elsewhere = 0;
          for (var y = 0; y < 90; y++) {
            for (var x = 0; x < 64; x++) {
              var sum = 0;
              for (var dy = 0; dy < 4; dy++) {
                for (var dx = 0; dx < 4; dx++) {
                  sum += a[(4 * y + dy) * 256 + 4 * x + dx];
                }
              }
              final d = (sum / 16 - b[y * 64 + x]).abs() / 255;
              maxD = math.max(maxD, d);
              if (d >= 0.1) {
                over++;
                // Such a column exists on the coarser level only when the edge is not aligned to 4.
                if (!(edgeX % 4 != 0 && 160 + x == edgeX ~/ 4)) elsewhere++;
              }
            }
          }
          _say({'t': 'lod', 'edgeX': edgeX, 'row': row, 'max': double.parse(maxD.toStringAsFixed(4)), 'over0.1': over, 'outsideEdgeColumn': elsewhere});
          expect(elsewhere, 0, reason: 'row $row: $elsewhere pixels differ by ≥ 0.1 outside the edge column (largest difference $maxD)');
        }
      });
    }
  });

  group('erase strokes and layer edges', () {
    test('erase strokes pass the gate too', () async {
      // Paint a full band without the gate, then erase with it: the bright side is erased, the dark
      // side stays.
      final paint = _stroke([const Vec2(768, 70), const Vec2(768, 290)], radius: 100, hardness: 1);
      final erase = _stroke([const Vec2(783, 70), const Vec2(783, 290)], mode: StrokeMode.erase, id: 's_erase');
      final base = await raster.rasterize(rows768.frame(0), [paint], region: edgeRegion);
      final before = _channel((await base.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List(), 3);
      final after = await gated(rows768, 0, [erase], edgeRegion, base: base);
      base.dispose();
      final ref = rows768.reference(erase, 0);
      var maxD = 0;
      for (var y = 0; y < 360; y++) {
        for (var x = 0; x < 256; x++) {
          final want = before[y * 256 + x] / 255 * (1 - ref.at(640 + x, y).alpha) * 255;
          maxD = math.max(maxD, (after[y * 256 + x] - want.round()).abs());
        }
      }
      expect(maxD, lessThanOrEqualTo(2), reason: 'rounding of dstOut adds 1 level');
      expect(after[180 * 256 + 100], before[180 * 256 + 100], reason: 'the dark side is not erased');
      expect(after[180 * 256 + 143], lessThanOrEqualTo(2), reason: 'the bright side is erased');
    });

    test('close to the bottom and right edge of the layer, painting beyond it', () async {
      final s = _stroke([const Vec2(1490, 1050), const Vec2(1528, 1074)]);
      // Canvas inside the layer, at its bottom right corner.
      const inside = ui.Rect.fromLTRB(1408, 952, 1536, 1080);
      final a = against(await gated(rows768, 0, [s], inside), inside, rows768.reference(s, 0));
      expect(a.max, lessThanOrEqualTo(1));
      // Canvas that extends beyond the layer: the guide covers only the part inside, and pixels
      // outside take the edge texel.
      const beyond = ui.Rect.fromLTRB(1408, 952, 1600, 1144);
      final got = await gated(rows768, 0, [s], beyond, guideRect: inside);
      final b = against(got, beyond, rows768.reference(s, 0));
      expect(b.max, lessThanOrEqualTo(1));
      expect(got.any((v) => v > 0), isTrue);
      // Canvas entirely outside, on the right: reads the last column of the layer.
      const outside = ui.Rect.fromLTRB(1536, 952, 1600, 1080);
      final d = against(
        await gated(rows768, 0, [s], outside, guideRect: const ui.Rect.fromLTRB(1535, 952, 1536, 1080)),
        outside,
        rows768.reference(s, 0),
      );
      expect(d.max, lessThanOrEqualTo(1));
      // Same for level 2.
      const inside2 = ui.Rect.fromLTRB(352, 238, 384, 270);
      final c = against(await gated(rows768, 2, [s], inside2), inside2, rows768.reference(s, 2));
      expect(c.max, lessThanOrEqualTo(1));
    });
  });
}
