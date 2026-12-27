// Strokes with a very small radius (a fraction of a **layer pixel** up to a few) in the rasterizer.
// The local brush can be as small as 0.1% of the output width divided by the zoom: about 0.75 C
// pixels in a 6000 px wide photo at the largest zoom, a fraction of a layer pixel on coarser
// levels, and five times less with pressure on size.
//
// Measured on lines with slope 0.03 / 0.37 / 1 as the area perpendicular to the line per unit
// length, which is the coverage sum of each column × cos θ. r* = width of antialiasing ÷ (1 +
// hardness), or 0.5 / 0.59 / 1.0 layer pixels for hardness 1 / 0.7 / 0:
// - Radius ≥ r*: the area is that of the tip profile, r·(1 + hardness). The line is continuous and
//   even (each column within ±20% of the mean), without empty columns.
// - Smaller radii (0.05–0.55) fade by area: r·(1 + hardness) (±5%, plus one level of quantization
//   of the sum), even, without empty columns.
// - Coarse levels: the area drawn at L2 is 0.9–1.1 of the one drawn at L0 and averaged 4 × 4.
// - Flow 0.3 and r < r*: coverage = k × the coverage of the same stroke at r*, with k = r / r* (±1
//   level per pixel).
// - A radius that grows from 0.1 to 2 layer pixels: the coverage does not decrease and does not
//   jump at r*.
//
// Also for strokes of 0.1 layer pixels on a tile edge: tiles match the whole image and cached
// matches cold.
//
// `LIGHTKILN_SMALL_RADIUS_FIGURE=<directory>` also writes enlarged figures there
// (small_radius_h1.0.png, …_h0.7.png, …_lod.png).
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const _w = 240, _h = 120;
const _frame = RasterFrame(ui.Rect.fromLTWH(0, 0, 240, 120), _w, _h);

Stroke _line(Vec2 a, Vec2 b, double radius, double hardness) => Stroke(
  id: const NodeId('s_thin'),
  mode: StrokeMode.paint,
  radius: radius,
  hardness: hardness,
  flow: 1,
  opacity: 1,
  points: StrokePoints.fromVecs([a, b]),
);

/// Ends of the line with slope [slope], in C pixels = L0 layer pixels. The start is not on a pixel
/// center, so the line passes all subpixel positions.
(Vec2, Vec2) _ends(double slope) {
  const x0 = 20.0, y0 = 15.3;
  final x1 = slope >= 1 ? 110.0 : 220.0;
  return (const Vec2(x0, y0), Vec2(x1, y0 + (x1 - x0) * slope));
}

/// A stroke with optional flow and pressure per point (pressure controls size, minimum [minSize]).
Stroke _stroke(
  List<Vec2> pts,
  double radius,
  double hardness, {
  double flow = 1,
  List<double>? pressure,
  double minSize = 0.2,
  String id = 's_thin',
}) => Stroke(
  id: NodeId(id),
  mode: StrokeMode.paint,
  radius: radius,
  hardness: hardness,
  flow: flow,
  opacity: 1,
  pressure: pressure == null ? PressureMapping.none : PressureMapping(size: true, minSize: minSize),
  points: StrokePoints.fromVecs(pts, pressure01: pressure),
);

/// r*: with a radius of at least this the tip keeps its profile and the area is r·(1 + hardness).
/// Smaller ones use its shape × r / r*.
double _trueFrom(double hardness) => kStrokeAaPx / (1 + hardness);

typedef _Stats = ({double area, double minOverMean, double maxOverMean, int empty, double peakMin, double peakMax});

void main() {
  late ShaderRegistry shaders;
  late StrokeRasterizer raster;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    raster = StrokeRasterizer(shaders);
  });

  Future<Float64List> coverage(RasterFrame f, List<Stroke> s) async {
    final img = await raster.rasterize(f, s);
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    final px = bd!.buffer.asUint8List();
    return Float64List.fromList([for (var i = 3; i < px.length; i += 4) px[i] / 255]);
  }

  /// Statistics of the coverage sum of each column in the middle of the line, more than 8 px from
  /// both ends: area (mean × cos θ), minimum and maximum relative to the mean, empty columns, and
  /// the range of the maximum coverage per column.
  ///
  /// [scale] is canvas pixels ÷ C pixels.
  _Stats stats(Float64List c, int w, int h, double slope, {double scale = 1}) {
    final (a, b) = _ends(slope);
    final cosT = 1 / math.sqrt(1 + slope * slope);
    final sums = <double>[], peaks = <double>[];
    for (var x = (a.x * scale + 8).ceil(); x < (b.x * scale - 8).floor(); x++) {
      var s = 0.0, m = 0.0;
      for (var y = 0; y < h; y++) {
        final v = c[y * w + x];
        s += v;
        if (v > m) m = v;
      }
      sums.add(s);
      peaks.add(m);
    }
    final mean = sums.reduce((p, q) => p + q) / sums.length;
    return (
      area: mean * cosT,
      minOverMean: sums.reduce(math.min) / mean,
      maxOverMean: sums.reduce(math.max) / mean,
      empty: sums.where((s) => s == 0).length,
      peakMin: peaks.reduce(math.min),
      peakMax: peaks.reduce(math.max),
    );
  }

  const slopes = [0.03, 0.37, 1.0];

  for (final hardness in [1.0, 0.7]) {
    group('hardness $hardness', () {
      test('radius ≥ ${_trueFrom(hardness).toStringAsFixed(2)} layer pixels: area = r·(1 + hardness), continuous and even', () async {
        for (final r in [0.5, 0.6, 0.75, 1.0, 2.0, 4.0]) {
          if (r < _trueFrom(hardness)) continue;
          for (final slope in slopes) {
            final (a, b) = _ends(slope);
            final s = stats(await coverage(_frame, [_line(a, b, r, hardness)]), _w, _h, slope);
            final why = 'radius $r, slope $slope: $s';
            expect(s.area, closeTo(r * (1 + hardness), 0.02 * r * (1 + hardness) + 0.005), reason: why);
            expect(s.empty, 0, reason: why);
            expect(s.minOverMean, greaterThan(0.8), reason: why);
            expect(s.maxOverMean, lessThan(1.2), reason: why);
          }
        }
      });

    });
  }

  for (final hardness in [0.0, 0.7, 1.0]) {
    test('hardness $hardness, radius < ${_trueFrom(hardness).toStringAsFixed(2)}: fades by area, area = r·(1 + hardness), even, no empty columns', () async {
      for (final slope in slopes) {
        final (a, b) = _ends(slope);
        for (final r in [0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.55]) {
          if (r >= _trueFrom(hardness)) continue;
          final s = stats(await coverage(_frame, [_line(a, b, r, hardness)]), _w, _h, slope);
          final why = 'radius $r, slope $slope: $s';
          final area = r * (1 + hardness);
          // The sum of a column adds a few 8-bit values: allow ±5% plus one level of quantization,
          // as with a small k a column has only one or two very faint pixels.
          expect(s.area, closeTo(area, 0.05 * area + 1 / 255), reason: why);
          expect(s.empty, 0, reason: why);
          expect(s.minOverMean, greaterThan(0.8), reason: why);
          expect(s.maxOverMean, lessThan(1.2), reason: why);
        }
      }
    });
  }

  test('the same stroke on a coarse level: the area drawn at L2 is 0.9–1.1 of the one drawn at L0 and averaged 4 × 4', () async {
    const l2 = RasterFrame(ui.Rect.fromLTWH(0, 0, 240, 120), _w ~/ 4, _h ~/ 4);
    const slope = 0.37;
    final (a, b) = _ends(slope);
    for (final hardness in [1.0, 0.7]) {
      for (final rC in [0.4, 0.75, 1.5, 2.0, 3.0, 6.0]) {
        final stroke = _line(a, b, rC, hardness);
        final l0 = await coverage(_frame, [stroke]);
        final direct = stats(await coverage(l2, [stroke]), l2.width, l2.height, slope, scale: 0.25);
        // Downsample L0 to L2: 4×4 average.
        final down = Float64List(l2.width * l2.height);
        for (var y = 0; y < l2.height; y++) {
          for (var x = 0; x < l2.width; x++) {
            var s = 0.0;
            for (var j = 0; j < 4; j++) {
              for (var i = 0; i < 4; i++) {
                s += l0[(y * 4 + j) * _w + x * 4 + i];
              }
            }
            down[y * l2.width + x] = s / 16;
          }
        }
        final ref = stats(down, l2.width, l2.height, slope, scale: 0.25);
        final why = 'hardness $hardness, radius $rC in C (${rC / 4} at L2): drawn at L2 ${direct.area.toStringAsFixed(3)},'
            ' downsampled from L0 ${ref.area.toStringAsFixed(3)}';
        expect(ref.area, closeTo((1 + hardness) * rC / 4, 0.02), reason: 'at L0 it goes by area: $why');
        expect(direct.empty, 0, reason: why);
        expect(direct.area / ref.area, inInclusiveRange(0.9, 1.1), reason: why);
      }
    }
  });

  test('flow 0.3, r < r*: coverage = k × the same stroke at r* (±1 level per pixel; a line of one block, a polyline of 101 points in four blocks)', () async {
    for (final hardness in [0.0, 0.7, 1.0]) {
      final rs = _trueFrom(hardness);
      for (final slope in slopes) {
        final (a, b) = _ends(slope);
        for (final many in [false, true]) {
          final pts = many ? [for (var i = 0; i <= 100; i++) a + (b - a) * (i / 100)] : [a, b];
          final atRs = await coverage(_frame, [_stroke(pts, rs, hardness, flow: 0.3)]);
          for (final r in [0.1, 0.3, 0.45]) {
            if (r >= rs) continue;
            final k = r / rs;
            final c = await coverage(_frame, [_stroke(pts, r, hardness, flow: 0.3)]);
            var worst = 0.0, at = 0, lit = 0;
            for (var i = 0; i < c.length; i++) {
              if (c[i] > 0) lit++;
              final d = (c[i] - k * atRs[i]).abs();
              if (d > worst) {
                worst = d;
                at = i;
              }
            }
            final why = 'hardness $hardness, slope $slope, radius $r (k = ${k.toStringAsFixed(3)})${many ? ', four blocks' : ''}:'
                ' largest difference ${(worst * 255).toStringAsFixed(2)} levels at (${at % _w}, ${at ~/ _w})';
            expect(lit, greaterThan(100), reason: 'the line is drawn: $why');
            // Both sides quantize after every block. One block differs by at most one level; at the
            // seams of four blocks two of them contribute, at most 1 + k levels.
            expect(worst * 255, lessThanOrEqualTo((many ? 1 + k : 1.0) + 1e-6), reason: why);
          }
        }
      }
    }
  });

  test('radius growing from 0.1 to 2 layer pixels: the coverage does not decrease and does not jump at r*', () async {
    const hardness = 0.7;
    final rs = _trueFrom(hardness);
    for (final flow in [1.0, 0.3]) {
      for (final y0 in [15.3, 15.0]) {
        // Horizontal line with a point every 2 px; pressure 0 → 1, radius = 2·(0.05 + 0.95·p).
        final pts = [for (var i = 0; i <= 100; i++) Vec2(20 + 2.0 * i, y0)];
        final pr = [for (var i = 0; i <= 100; i++) i / 100];
        final c = await coverage(_frame, [_stroke(pts, 2, hardness, flow: flow, pressure: pr, minSize: 0.05)]);
        final sums = <double>[];
        for (var x = 28; x < 212; x++) {
          var s = 0.0;
          for (var y = 0; y < _h; y++) {
            s += c[y * _w + x];
          }
          sums.add(s);
        }
        double radiusAt(double x) => 2 * (0.05 + 0.95 * ((x - 20) / 200).clamp(0.0, 1.0));
        var cross = 0.0, other = 0.0;
        for (var i = 1; i < sums.length; i++) {
          final x = 28 + i;
          final d = (sums[i] - sums[i - 1]) * 255;
          final r0 = radiusAt(x - 0.5), r1 = radiusAt(x + 0.5);
          final crossing = r0 < rs + 0.05 && r1 > rs - 0.05;
          final why = 'flow $flow, y $y0, column $x (radius about ${r1.toStringAsFixed(2)}): column sums differ by ${d.toStringAsFixed(2)} levels';
          if (flow >= 1 || r1 < rs + 0.1) {
            expect(d, greaterThanOrEqualTo(-1.0 - 1e-9), reason: 'got fainter: $why');
          } else {
            // In the thick part (radius ≥ r*) the accumulation uses the radius at the middle of
            // each segment, so neighboring columns can differ a little.
            expect(d, greaterThanOrEqualTo(-2.0 - 1e-9), reason: 'got fainter: $why');
          }
          if (crossing) {
            cross = math.max(cross, d.abs());
          } else {
            other = math.max(other, d.abs());
          }
        }
        expect(cross, lessThanOrEqualTo(other + 1.0), reason: 'flow $flow, y $y0: $cross levels across r*, at most $other levels elsewhere');
      }
    }
  });

  group('strokes with radius 0.1 on a tile edge', () {
    const w = 768, h = 512;
    late ui.Image image;
    late CanonicalSource source;
    const local = NodeId('l_thin');

    setUpAll(() async {
      image = await photoLikeSource(w, h, sensorNoise: 4);
      source = CanonicalSource(image, sourceOf(w, h));
    });

    tearDownAll(() => image.dispose());

    setUp(() {
      TileLayer.debugTileEdge = 160;
      TileLayer.debugSingleTileMaxEdge = 256;
    });

    tearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });

    EditDocument doc(List<Stroke> strokes) => EditDocument(
      source: sourceOf(w, h),
      locals: [
        LocalAdjustment(
          id: local,
          components: [BrushComponent(id: const NodeId('c_thin'), strokes: strokes)],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
        ),
      ],
    );

    // Radius 0.1 C pixels (0.1 layer pixels at L0, 0.05 at L1): vertical and horizontal lines on
    // the tile edges 160 at L0 and 320 (in C) at L1, and a dot on a tile corner shared by both
    // levels.
    List<Stroke> thin(double flow) => [
      _stroke([for (var y = 20.0; y <= 490; y += 7) Vec2(159.95, y)], 0.1, 0.7, flow: flow, id: 's_v160'),
      _stroke([for (var y = 20.0; y <= 490; y += 7) Vec2(320.03, y)], 0.1, 0.7, flow: flow, id: 's_v320'),
      _stroke([for (var x = 20.0; x <= 740; x += 9) Vec2(x, 160.04)], 0.1, 0.0, flow: flow, id: 's_h160'),
      _stroke([for (var x = 20.0; x <= 740; x += 9) Vec2(x, 319.97)], 0.1, 1.0, flow: flow, id: 's_h320'),
      _stroke([const Vec2(320.02, 320.0)], 0.1, 0.7, flow: flow, id: 's_dot'),
    ];

    Future<Uint8List> bytes(ui.Image img) async {
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      return Uint8List.fromList(bd!.buffer.asUint8List());
    }

    DocRenderRequest req(EditDocument d, DocPurpose purpose, int lod) => DocRenderRequest(
      document: d,
      purpose: purpose,
      source: source,
      outputLod: lod,
      maskLocal: purpose == DocPurpose.maskView ? local : null,
    );

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument d, DocPurpose purpose, int lod) async {
      final layer = DocRenderExecutor.outputLayer(d, purpose, lod);
      final images = <TileId, ui.Image>{};
      try {
        await ex.renderTiles(req(d, purpose, lod), layer.tiles, (id, img) => images[id] = img);
        return {for (final e in images.entries) e.key: await bytes(e.value)};
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
    }

    for (final flow in [1.0, 0.3]) {
      test('flow $flow: tiles match the whole image (L0, L1; effect and mask view)', () async {
        final d = doc(thin(flow));
        for (final lod in [0, 1]) {
          for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
            final layer = DocRenderExecutor.outputLayer(d, purpose, lod);
            expect(layer.isSingle, isFalse);
            final r = await DocRenderExecutor(shaders).render(req(d, purpose, lod));
            final wb = await bytes(r.image);
            final ww = r.image.width;
            r.dispose();
            final t = await tiles(DocRenderExecutor(shaders), d, purpose, lod);
            expect(t.length, layer.tiles.length);
            var differing = 0;
            String? first;
            for (final e in t.entries) {
              final rect = layer.rectOf(e.key);
              for (var y = 0; y < rect.height; y++) {
                for (var x = 0; x < rect.width; x++) {
                  final a = ((rect.top + y) * ww + rect.left + x) * 4, b = (y * rect.width + x) * 4;
                  for (var ch = 0; ch < 4; ch++) {
                    if (wb[a + ch] != e.value[b + ch]) {
                      differing++;
                      first ??= '${e.key} at (${rect.left + x}, ${rect.top + y}) of the layer';
                      break;
                    }
                  }
                }
              }
            }
            expect(differing, 0, reason: 'L$lod ${purpose.name}: $differing pixels differ, first $first');
          }
        }
      });

      test('flow $flow: cached matches cold (render the same document again, add another thin line)', () async {
        final ex = DocRenderExecutor(shaders, cache: TileCache());
        final d1 = doc(thin(flow));
        final d2 = doc([
          ...thin(flow),
          _stroke([for (var i = 0; i <= 60; i++) Vec2(100 + 10.0 * i, 420 - 5.0 * i)], 0.3, 0.7, flow: flow, id: 's_more'),
        ]);
        for (final lod in [0, 1]) {
          for (final (step, d) in [('first', d1), ('again', d1), ('add a stroke', d2)]) {
            final warm = await tiles(ex, d, DocPurpose.viewport, lod);
            final cold = await tiles(DocRenderExecutor(shaders), d, DocPurpose.viewport, lod);
            expect(warm.keys.toSet(), cold.keys.toSet());
            for (final id in cold.keys) {
              expect(warm[id], cold[id], reason: 'L$lod $step: $id differs between cached and cold');
            }
          }
        }
      });
    }
  });

  test('enlarged figures (LIGHTKILN_SMALL_RADIUS_FIGURE)', () async {
    final dir = Platform.environment['LIGHTKILN_SMALL_RADIUS_FIGURE'];
    if (dir == null) return;
    const radii = [0.1, 0.2, 0.3, 0.5, 1.0, 2.0, 4.0];
    const cropW = 56, cropH = 26, zoom = 6, pad = 8, labelW = 64, labelH = 22;
    for (final hardness in [1.0, 0.7]) {
      final fig = _Figure(labelW + slopes.length * (cropW * zoom + pad), labelH + radii.length * (cropH * zoom + pad));
      for (var k = 0; k < slopes.length; k++) {
        fig.text(labelW + k * (cropW * zoom + pad) + 4, 4, '${slopes[k]}');
      }
      for (var j = 0; j < radii.length; j++) {
        fig.text(4, labelH + j * (cropH * zoom + pad) + cropH * zoom ~/ 2 - 5, '${radii[j]}');
        for (var k = 0; k < slopes.length; k++) {
          final (a, b) = _ends(slopes[k]);
          final c = await coverage(_frame, [_line(a, b, radii[j], hardness)]);
          // Area around the middle of the line.
          final cx = ((a.x + b.x) / 2).round(), cy = ((a.y + b.y) / 2).round();
          fig.blit(c, _w, _h, cx - cropW ~/ 2, cy - cropH ~/ 2, cropW, cropH, zoom, labelW + k * (cropW * zoom + pad),
              labelH + j * (cropH * zoom + pad));
        }
      }
      await fig.save('$dir/small_radius_h$hardness.png');
    }
    // The same stroke: at L0 (3×), drawn at L2 (12×), downsampled from L0 to L2 (12×).
    const l2 = RasterFrame(ui.Rect.fromLTWH(0, 0, 240, 120), _w ~/ 4, _h ~/ 4);
    const rs = [0.4, 0.75, 1.5, 3.0];
    const cw = 96, ch = 44;
    final fig = _Figure(labelW + 3 * (cw * 3 + pad), labelH + rs.length * (ch * 3 + pad));
    fig.text(labelW + 4, 4, 'L0');
    fig.text(labelW + (cw * 3 + pad) + 4, 4, 'L2');
    fig.text(labelW + 2 * (cw * 3 + pad) + 4, 4, 'L0>L2');
    for (var j = 0; j < rs.length; j++) {
      final (a, b) = _ends(0.37);
      final stroke = _line(a, b, rs[j], 1.0);
      final l0 = await coverage(_frame, [stroke]);
      final direct = await coverage(l2, [stroke]);
      final down = Float64List(l2.width * l2.height);
      for (var y = 0; y < l2.height; y++) {
        for (var x = 0; x < l2.width; x++) {
          var s = 0.0;
          for (var q = 0; q < 16; q++) {
            s += l0[(y * 4 + q ~/ 4) * _w + x * 4 + q % 4];
          }
          down[y * l2.width + x] = s / 16;
        }
      }
      final cx = ((a.x + b.x) / 2).round(), cy = ((a.y + b.y) / 2).round();
      final y0 = labelH + j * (ch * 3 + pad);
      fig.text(4, y0 + ch * 3 ~/ 2 - 5, '${rs[j]}');
      fig.blit(l0, _w, _h, cx - cw ~/ 2, cy - ch ~/ 2, cw, ch, 3, labelW, y0);
      fig.blit(direct, l2.width, l2.height, cx ~/ 4 - cw ~/ 8, cy ~/ 4 - ch ~/ 8, cw ~/ 4, ch ~/ 4, 12, labelW + cw * 3 + pad, y0);
      fig.blit(down, l2.width, l2.height, cx ~/ 4 - cw ~/ 8, cy ~/ 4 - ch ~/ 8, cw ~/ 4, ch ~/ 4, 12, labelW + 2 * (cw * 3 + pad), y0);
    }
    await fig.save('$dir/small_radius_lod.png');
  });
}

/// Gray image for enlarged coverage (nearest neighbor) and numbers.
class _Figure {
  final int width, height;
  final Uint8List px;

  _Figure(this.width, this.height) : px = Uint8List(width * height * 4) {
    for (var i = 0; i < px.length; i += 4) {
      px[i] = px[i + 1] = px[i + 2] = 48;
      px[i + 3] = 255;
    }
  }

  void _set(int x, int y, int v) {
    if (x < 0 || y < 0 || x >= width || y >= height) return;
    final i = (y * width + x) * 4;
    px[i] = px[i + 1] = px[i + 2] = v;
  }

  /// Copies the cw × ch block at (sx, sy) of the coverage [c] ([w] × [h]), enlarged [zoom] times,
  /// to (dx, dy), white on black.
  void blit(Float64List c, int w, int h, int sx, int sy, int cw, int ch, int zoom, int dx, int dy) {
    for (var y = 0; y < ch; y++) {
      for (var x = 0; x < cw; x++) {
        final xx = sx + x, yy = sy + y;
        final v = xx < 0 || yy < 0 || xx >= w || yy >= h ? 0 : (c[yy * w + xx] * 255).round();
        for (var j = 0; j < zoom; j++) {
          for (var i = 0; i < zoom; i++) {
            _set(dx + x * zoom + i, dy + y * zoom + j, v);
          }
        }
      }
    }
  }

  // 3 × 5 digits, the decimal point, and L and > for column titles.
  static const _glyphs = {
    '0': '111101101101111', '1': '010110010010111', '2': '111001111100111', '3': '111001111001111',
    '4': '101101111001001', '5': '111100111001111', '6': '111100111101111', '7': '111001001001001',
    '8': '111101111101111', '9': '111101111001111', '.': '000000000000010',
    'L': '100100100100111', '>': '100010001010100',
  };

  void text(int x, int y, String s, {int scale = 2}) {
    var cx = x;
    for (final ch in s.split('')) {
      final g = _glyphs[ch];
      if (g != null) {
        for (var j = 0; j < 5; j++) {
          for (var i = 0; i < 3; i++) {
            if (g[j * 3 + i] != '1') continue;
            for (var q = 0; q < scale * scale; q++) {
              _set(cx + i * scale + q % scale, y + j * scale + q ~/ scale, 230);
            }
          }
        }
      }
      cx += 4 * scale;
    }
  }

  Future<void> save(String path) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(px);
    final desc = ui.ImageDescriptor.raw(buffer, width: width, height: height, pixelFormat: ui.PixelFormat.rgba8888);
    final codec = await desc.instantiateCodec();
    final image = (await codec.getNextFrame()).image;
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    File(path).writeAsBytesSync(png!.buffer.asUint8List());
    image.dispose();
    codec.dispose();
    desc.dispose();
    buffer.dispose();
  }
}
