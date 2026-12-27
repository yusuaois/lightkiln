// Pressure mapping: radius of a point = radius · mix(minSize, 1, curve(p)), flow of a point = flow
// · mix(minFlow, 1, curve(p)).
//
// - Curves: curve(0) = 0, curve(1) = 1, not decreasing (γ = 0.5 / 1 / 2). `gamma:1` and unknown
//   names are linear.
// - With pressure from 0 to 1, the radius and ln(1 − flow) of every polyline point follow the
//   formula and are monotonic. A switch that is off keeps its value constant.
// - Drawn: with size, the width along the line does not decrease and is minSize × the widest at the
//   lightest point; with flow, the coverage on the center line does not decrease.
// - A stroke with pressure 0 is visible with a minimum flow > 0 and empty with 0.
// - Strokes with the mapping none (finger, mouse) ignore the pressure of their points.
// - Strokes with pressure on size and flow (local brush, clone, heal): tiles match the whole image,
//   cached matches cold, export matches preview.
// - A stroke with radii from 0.1 to 2 to 0.1 layer pixels and flow 0.3, returning over itself or
//   not: compares drawing at L2 with drawing at L0 and downsampling (prints only, no limit).
//
// `E4PIX_PRESSURE_FIGURE=<directory>` also writes figures there: pressure_thin_over.png for the
// last item, and pressure_modes_1to1.png and pressure_modes_fit.png for the options.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img_pkg;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const _w = 240, _h = 120;
const _frame = RasterFrame(ui.Rect.fromLTWH(0, 0, 240, 120), _w, _h);

const _gammas = {'gamma:0.5': 0.5, 'linear': 1.0, 'gamma:2': 2.0};

/// Horizontal line y = 60.3 with x from 20 to 220 and [n] points; [pressure] maps the position 0..1
/// to 0..1.
Stroke _ramp(
  PressureMapping map, {
  double radius = 6,
  double hardness = 0.7,
  double flow = 1,
  int n = 201,
  double Function(double t)? pressure,
  String id = 's_p',
}) => Stroke(
  id: NodeId(id),
  radius: radius,
  hardness: hardness,
  flow: flow,
  pressure: map,
  points: StrokePoints.fromVecs(
    [for (var i = 0; i < n; i++) Vec2(20 + 200 * i / (n - 1), 60.3)],
    pressure01: [for (var i = 0; i < n; i++) (pressure ?? (t) => t)(i / (n - 1))],
  ),
);

void main() {
  late ShaderRegistry shaders;
  late StrokeRasterizer raster;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    raster = StrokeRasterizer(shaders);
  });

  Future<Uint8List> alpha(RasterFrame f, List<Stroke> s) async {
    final img = await raster.rasterize(f, s);
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    final px = bd!.buffer.asUint8List();
    return Uint8List.fromList([for (var i = 3; i < px.length; i += 4) px[i]]);
  }

  /// Sum of the coverage of each column, in pixels.
  List<double> columns(Uint8List a, int w, int h) => [
    for (var x = 0; x < w; x++) [for (var y = 0; y < h; y++) a[y * w + x]].fold<int>(0, (p, q) => p + q) / 255,
  ];

  group('曲线和逐点的值', () {
    test('① curve(0) = 0、curve(1) = 1、单调不减；gamma:1、不认识的名字是 linear', () {
      for (final g in _gammas.values) {
        expect(PressureMapping.curveValue(0, g), 0);
        expect(PressureMapping.curveValue(1, g), 1);
        var prev = 0.0;
        for (var k = 0; k <= 255; k++) {
          final c = PressureMapping.curveValue(k / 255, g);
          expect(c, greaterThanOrEqualTo(prev), reason: 'γ = $g，p = $k / 255');
          expect(c, closeTo(math.pow(k / 255, g), 1e-15));
          prev = c;
        }
        // Pressure outside the range is clamped.
        expect(PressureMapping.curveValue(-0.5, g), 0);
        expect(PressureMapping.curveValue(1.5, g), 1);
      }
      for (final e in _gammas.entries) {
        expect(PressureMapping(curve: e.key).gamma, e.value);
      }
      expect(const PressureMapping(curve: 'gamma:1').gamma, 1.0);
      expect(const PressureMapping(curve: 'smooth').gamma, 1.0);
      expect(PressureMapping.gammaCurve(0.5), 'gamma:0.5');
      expect(PressureMapping.gammaCurve(1), 'linear');
      expect(PressureMapping.gammaCurve(1000), 'gamma:10.0');
      expect(PressureMapping.gammaCurve(0.42044820762), 'gamma:0.4204');
    });

    for (final e in _gammas.entries) {
      test('② ${e.key}：每个点的半径 = radius · mix(minSize, 1, c)，流量 = flow · mix(minFlow, 1, c)，单调不减', () {
        const minSize = 0.2, minFlow = 0.1, radius = 20.0, flow = 0.6;
        final map = PressureMapping(size: true, flow: true, curve: e.key, minSize: minSize, minFlow: minFlow);
        // 256 points, so that every pressure 0..255 occurs once.
        final s = _ramp(map, radius: radius, flow: flow, n: 256);
        final line = StrokePolyline.of(s, _frame);
        expect(line.length, 256);
        for (var i = 0; i < 256; i++) {
          final c = math.pow(i / 255, e.value).toDouble();
          expect(line.r[i], closeTo(radius * (minSize + (1 - minSize) * c), 1e-12), reason: '点 $i 的半径');
          expect(line.r[i], lessThanOrEqualTo(radius));
          final f = flow * (minFlow + (1 - minFlow) * c);
          expect(line.logFlow[i], closeTo(math.log(1 - f), 1e-12), reason: '点 $i 的流量');
          if (i > 0) {
            expect(line.r[i], greaterThanOrEqualTo(line.r[i - 1]));
            expect(line.logFlow[i], lessThanOrEqualTo(line.logFlow[i - 1]));
          }
        }
        expect(line.r.first, closeTo(radius * minSize, 1e-12));
        expect(line.r.last, radius);
        // A switch that is off keeps its value constant.
        final sizeOnly = StrokePolyline.of(_ramp(map.copyOf(flow: false), radius: radius, flow: flow, n: 256), _frame);
        expect(sizeOnly.logFlow.toSet(), {math.log(1 - flow)});
        expect(sizeOnly.r, line.r);
        final flowOnly = StrokePolyline.of(_ramp(map.copyOf(size: false), radius: radius, flow: flow, n: 256), _frame);
        expect(flowOnly.r.toSet(), {radius});
        expect(flowOnly.logFlow, line.logFlow);
      });
    }

    test('② 补：最小值超出 [0, 1] 的映射按钳过的算（逐点半径不超过 radius）', () {
      const wild = PressureMapping(size: true, flow: true, minSize: 1.7, minFlow: -3);
      final line = StrokePolyline.of(_ramp(wild, radius: 20, flow: 0.6, n: 256), _frame);
      expect(line.r.toSet(), {20.0});
      expect(line.logFlow.first, -0.0);
      expect(line.logFlow.last, closeTo(math.log(1 - 0.6), 1e-12));
    });
  });

  group('画出来的', () {
    test('③ 压力控制大小：沿线的宽度不减，最轻处 = 最小大小 × 最重处', () async {
      for (final curve in _gammas.keys) {
        final map = PressureMapping(size: true, curve: curve, minSize: 0.2);
        final cols = columns(await alpha(_frame, [_ramp(map)]), _w, _h);
        // In the middle part, more than a diameter from both ends, compare every 10 columns (the
        // sums have quantization noise).
        for (var x = 40; x + 10 <= 200; x += 10) {
          expect(cols[x + 10], greaterThanOrEqualTo(cols[x] - 0.05), reason: '$curve：x = $x → ${x + 10}');
        }
        expect(cols[200], greaterThan(cols[40] * 1.5), reason: '$curve：重的一端明显更宽');
      }
      // Whole strokes with pressure 0 and pressure 1: the ratio of their areas is minSize.
      const map = PressureMapping(size: true, minSize: 0.2);
      final light = columns(await alpha(_frame, [_ramp(map, pressure: (_) => 0)]), _w, _h);
      final heavy = columns(await alpha(_frame, [_ramp(map, pressure: (_) => 1)]), _w, _h);
      expect(light[120] / heavy[120], closeTo(0.2, 0.01));
    });

    test('③ 压力控制流量：中线的覆盖率不减；压力满时与不开压力的同一笔相同', () async {
      for (final curve in _gammas.keys) {
        final map = PressureMapping(flow: true, curve: curve, minFlow: 0.1);
        final a = await alpha(_frame, [_ramp(map, flow: 0.5)]);
        int at(int x) => a[60 * _w + x];
        for (var x = 40; x + 10 <= 200; x += 10) {
          expect(at(x + 10), greaterThanOrEqualTo(at(x) - 1), reason: '$curve：x = $x → ${x + 10}');
        }
        expect(at(200), greaterThan(at(40) + 20), reason: '$curve：重的一端明显更深');
      }
      const map = PressureMapping(flow: true, curve: 'gamma:0.5', minFlow: 0.1);
      final full = await alpha(_frame, [_ramp(map, flow: 0.5, pressure: (_) => 1)]);
      final plain = await alpha(_frame, [_ramp(PressureMapping.none, flow: 0.5)]);
      expect(full, plain);
    });

    test('④ 压力为 0 的整笔：最小流量 > 0 时看得见，为 0 时什么都没有', () async {
      final seen = await alpha(_frame, [_ramp(const PressureMapping(flow: true, minFlow: 0.1), pressure: (_) => 0)]);
      expect(seen.reduce(math.max), greaterThan(40));
      final none = await alpha(_frame, [_ramp(const PressureMapping(flow: true), pressure: (_) => 0)]);
      expect(none.reduce(math.max), 0);
      // Size and flow with the default minimums: visible too.
      final both = await alpha(_frame, [
        _ramp(const PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.2, minFlow: 0.1), pressure: (_) => 0),
      ]);
      expect(both.reduce(math.max), greaterThan(40));
    });

    test('⑤ 映射是 none 的笔画（手指、鼠标）：点里的压力是多少都一样', () async {
      final one = await alpha(_frame, [_ramp(PressureMapping.none, flow: 0.4, pressure: (_) => 1)]);
      final any = await alpha(_frame, [_ramp(PressureMapping.none, flow: 0.4)]);
      expect(any, one);
      // Both switches off: curve and minimum values have no effect.
      final off = await alpha(_frame, [
        _ramp(const PressureMapping(curve: 'gamma:0.5', minSize: 0.5, minFlow: 0.5), flow: 0.4),
      ]);
      expect(off, one);
    });

    test('⑥ 不认识的曲线名、gamma:1 画出来与 linear 逐位相同', () async {
      PressureMapping m(String curve) => PressureMapping(size: true, flow: true, curve: curve, minSize: 0.2, minFlow: 0.1);
      final linear = await alpha(_frame, [_ramp(m('linear'), flow: 0.5)]);
      for (final name in ['smooth', 'gamma:1', 'gamma:abc', 'gamma:-2']) {
        expect(await alpha(_frame, [_ramp(m(name), flow: 0.5)]), linear, reason: name);
      }
      expect(await alpha(_frame, [_ramp(m('gamma:0.5'), flow: 0.5)]), isNot(linear));
    });
  });

  group('⑦ 带压力的笔画：三条等价', () {
    const w = 768, h = 512;
    late ui.Image image;
    late CanonicalSource source;
    const local = NodeId('l_press');
    const both = PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.2, minFlow: 0.1);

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
      Exporter.debugBlockEdge = null;
    });

    /// A stroke with pressure 0.2 → 0.8 → 0.2 along the path [at].
    Stroke pressed(String id, Vec2 Function(double t) at, {double radius = 18, StrokeMode mode = StrokeMode.paint, int n = 90}) =>
        Stroke(
          id: NodeId(id),
          mode: mode,
          radius: radius,
          hardness: 0.6,
          pressure: both,
          points: StrokePoints.fromVecs(
            [for (var i = 0; i < n; i++) at(i / (n - 1))],
            pressure01: [for (var i = 0; i < n; i++) 0.2 + 0.6 * (1 - (2 * i / (n - 1) - 1).abs())],
          ),
        );

    // Local brush: a diagonal stroke across several tile edges, a very thin one that returns over
    // itself (its lightest part is a thin line at L1) and an erase stroke. Retouch layer: one clone
    // and one heal stroke.
    List<Stroke> brush() => [
      pressed('s_diag', (t) => Vec2(60 + 640 * t, 70 + 380 * t)),
      pressed('s_back', (t) => Vec2(120 + 500 * (1 - (2 * t - 1).abs()), 330 + 6 * t), radius: 3),
      pressed('s_erase', (t) => Vec2(680 - 600 * t, 90 + 300 * t), radius: 10, mode: StrokeMode.erase),
    ];
    EditDocument doc({bool more = false}) => EditDocument(
      source: sourceOf(w, h),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_press'),
            strokes: [
              RetouchStroke(
                stroke: pressed('s_clone', (t) => Vec2(150 + 220 * t, 200 + 40 * math.sin(6 * t)), radius: 22),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(180, -90)),
              ),
              RetouchStroke(
                stroke: pressed('s_heal', (t) => Vec2(470 + 150 * t, 300 - 60 * t), radius: 16),
                toolId: 'heal',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(-110, 80)),
              ),
            ],
          ),
        ],
      ),
      locals: [
        LocalAdjustment(
          id: local,
          components: [
            BrushComponent(
              id: const NodeId('c_press'),
              strokes: [...brush(), if (more) pressed('s_more', (t) => Vec2(700 - 500 * t, 450 - 200 * t * t), radius: 12)],
            ),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
        ),
      ],
    );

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

    test('这些笔画走的是累积和逐点半径', () {
      for (final s in brush()) {
        final line = StrokePolyline.of(s, RasterFrame(ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), w, h));
        expect(line.needsAccum, isTrue, reason: s.id.value);
        expect(line.r.toSet().length, greaterThan(10), reason: s.id.value);
      }
    });

    test('tile ≡ 整图（L0、L1；效果和蒙版显示）', () async {
      final d = doc();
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
                if (wb[a] != e.value[b] || wb[a + 1] != e.value[b + 1] || wb[a + 2] != e.value[b + 2] || wb[a + 3] != e.value[b + 3]) {
                  differing++;
                  first ??= '${e.key} 层里 (${rect.left + x}, ${rect.top + y})';
                }
              }
            }
          }
          expect(differing, 0, reason: 'L$lod ${purpose.name}：$differing 个像素不同，第一处 $first');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('带缓存 ≡ 冷渲染（同一份文档再渲染一次、再加一笔带压力的）', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final d1 = doc(), d2 = doc(more: true);
      for (final lod in [0, 1]) {
        for (final (step, d) in [('第一次', d1), ('再一次', d1), ('加一笔', d2)]) {
          final warm = await tiles(ex, d, DocPurpose.viewport, lod);
          final cold = await tiles(DocRenderExecutor(shaders), d, DocPurpose.viewport, lod);
          expect(warm.keys.toSet(), cold.keys.toSet());
          for (final id in cold.keys) {
            expect(warm[id], cold[id], reason: 'L$lod $step：$id 带缓存与冷渲染不同');
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('导出 ≡ 预览（同一 LOD，逐块导出对整图预览）', () async {
      final d = doc();
      for (final lod in [1, 2]) {
        Exporter.debugBlockEdge = 150 >> (lod - 1);
        final v = await DocRenderExecutor(shaders).render(req(d, DocPurpose.viewport, lod));
        final vb = await bytes(v.image);
        final vw = v.image.width, vh = v.image.height;
        v.dispose();
        final e = await Exporter.renderPixels(shaders: shaders, document: d, source: source, debugOutputLod: lod);
        try {
          expect((e.pixels.width, e.pixels.height), (vw, vh));
          final eb = e.pixels.bytes;
          var differing = 0;
          for (var i = 0; i < vb.length; i++) {
            if (vb[i] != eb[i]) differing++;
          }
          expect(differing, 0, reason: 'LOD $lod：导出与预览有 $differing 个字节不同');
        } finally {
          e.pixels.dispose();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  test('⑧ 逐点半径 0.1 → 2 → 0.1 个层像素、流量 0.3：回头压过自己 / 不回头，L2 直接画对 L0 缩小', () async {
    const w = 960, h = 240;
    final l0 = RasterFrame(ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), w, h);
    final l2 = RasterFrame(ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), w ~/ 4, h ~/ 4);
    // Radius 0.1 → 2 → 0.1 at L2 is 0.4 → 8 → 0.4 in C (radius 8, minSize 0.05).
    const map = PressureMapping(size: true, minSize: 0.05);
    const n = 160;
    // On the way out (first half of the points) the pressure rises from 0 to 1. On the way back it
    // drops to 0 in the first quarter and stays there, so the thin part lies on the darker part
    // drawn before.
    double pressure(int i) => i < n ~/ 2 ? i / (n ~/ 2 - 1) : math.max(0.0, 1 - (i - n ~/ 2) / (n ~/ 8));
    Stroke make(bool back) => Stroke(
      id: NodeId(back ? 's_back' : 's_fwd'),
      radius: 8,
      hardness: 0.7,
      flow: 0.3,
      pressure: map,
      points: StrokePoints.fromVecs(
        [
          for (var i = 0; i < n; i++)
            if (i < n ~/ 2)
              Vec2(80 + 400 * i / (n ~/ 2 - 1), 120.3)
            else if (back)
              Vec2(480 - 400 * (i - n ~/ 2 + 1) / (n ~/ 2), 121.1)
            else
              Vec2(480 + 400 * (i - n ~/ 2 + 1) / (n ~/ 2), 120.3),
        ],
        pressure01: [for (var i = 0; i < n; i++) pressure(i)],
      ),
    );

    final panels = <(String, Float64List, Float64List)>[];
    for (final back in [true, false]) {
      final s = make(back);
      final a0 = await alpha(l0, [s]);
      final a2 = await alpha(l2, [s]);
      final w2 = w ~/ 4, h2 = h ~/ 4;
      final down = Float64List(w2 * h2), direct = Float64List(w2 * h2);
      for (var y = 0; y < h2; y++) {
        for (var x = 0; x < w2; x++) {
          var sum = 0;
          for (var dy = 0; dy < 4; dy++) {
            for (var dx = 0; dx < 4; dx++) {
              sum += a0[(4 * y + dy) * w + 4 * x + dx];
            }
          }
          down[y * w2 + x] = sum / 16;
          direct[y * w2 + x] = a2[y * w2 + x].toDouble();
        }
      }
      var sumDown = 0.0, sumDirect = 0.0, maxDiff = 0.0, maxLighter = 0.0, maxDarker = 0.0;
      for (var i = 0; i < down.length; i++) {
        sumDown += down[i];
        sumDirect += direct[i];
        final d = direct[i] - down[i];
        if (d.abs() > maxDiff) maxDiff = d.abs();
        if (-d > maxLighter) maxLighter = -d;
        if (d > maxDarker) maxDarker = d;
      }
      // ignore: avoid_print
      print(
        '⑧ ${back ? '回头压过自己' : '不回头'}：L2 直接画 ÷ L0 缩小的面积 ${(sumDirect / sumDown).toStringAsFixed(4)}；'
        '逐像素最大差 ${maxDiff.toStringAsFixed(1)} 级（直接画偏淡最多 ${maxLighter.toStringAsFixed(1)}、偏深最多 ${maxDarker.toStringAsFixed(1)}）',
      );
      expect(sumDown, greaterThan(0));
      panels.add((back ? 'back' : 'fwd', down, direct));
    }

    final dir = Platform.environment['E4PIX_PRESSURE_FIGURE'];
    if (dir == null) return;
    // Side by side at 4× zoom, two rows per kind: downsampled from L0 above, drawn at L2 below.
    const w2 = w ~/ 4, h2 = h ~/ 4, zoom = 4, pad = 6;
    final fig = img_pkg.Image(width: w2 * zoom, height: (h2 * zoom + pad) * 4);
    img_pkg.fill(fig, color: img_pkg.ColorRgb8(255, 255, 255));
    var row = 0;
    for (final (_, down, direct) in panels) {
      for (final a in [down, direct]) {
        for (var y = 0; y < h2 * zoom; y++) {
          for (var x = 0; x < w2 * zoom; x++) {
            final v = 255 - a[(y ~/ zoom) * w2 + x ~/ zoom].round().clamp(0, 255);
            fig.setPixelRgb(x, row * (h2 * zoom + pad) + y, v, v, v);
          }
        }
        row++;
      }
    }
    Directory(dir).createSync(recursive: true);
    File('$dir/pressure_thin_over.png').writeAsBytesSync(img_pkg.encodePng(fig));
  });

  test('对比图（E4PIX_PRESSURE_FIGURE）：只开大小 / 只开流量 / 两者 × 两档最小值（行），γ = 0.5 / 1 / 2（列）', () async {
    final dir = Platform.environment['E4PIX_PRESSURE_FIGURE'];
    if (dir == null) return;
    // Cells of 300 × 110 C pixels with a straight line above and a curve below, pressure 0 → 1 from
    // left to right, and flow = 1 like the local brush.
    const cw = 300, ch = 110, pad = 8, n = 120;
    List<Stroke> cell(PressureMapping map) => [
      for (final (id, at) in <(String, Vec2 Function(double))>[
        ('s_line', (t) => Vec2(20 + 260 * t, 32)),
        ('s_curve', (t) => Vec2(20 + 260 * t, 78 + 14 * math.sin(3 * math.pi * t))),
      ])
        Stroke(
          id: NodeId(id),
          radius: 9,
          hardness: 0.7,
          pressure: map,
          points: StrokePoints.fromVecs(
            [for (var i = 0; i < n; i++) at(i / (n - 1))],
            pressure01: [for (var i = 0; i < n; i++) i / (n - 1)],
          ),
        ),
    ];
    const rows = <(bool, bool, double, double)>[
      (true, false, 0.2, 0.1),
      (true, false, 0.5, 0.4),
      (false, true, 0.2, 0.1),
      (false, true, 0.5, 0.4),
      (true, true, 0.2, 0.1),
      (true, true, 0.5, 0.4),
    ];
    const curves = ['gamma:0.5', 'linear', 'gamma:2'];
    // 1:1 is drawn at L0. Fit is drawn at L2 (a layer pixel per 4 × 4 C pixels) and pasted at 4×
    // zoom.
    for (final (name, k) in const [('pressure_modes_1to1', 1), ('pressure_modes_fit', 4)]) {
      final frame = RasterFrame(ui.Rect.fromLTWH(0, 0, cw.toDouble(), ch.toDouble()), cw ~/ k, ch ~/ k);
      final fig = img_pkg.Image(width: curves.length * (cw + pad) + pad, height: rows.length * (ch + pad) + pad);
      img_pkg.fill(fig, color: img_pkg.ColorRgb8(255, 255, 255));
      for (var r = 0; r < rows.length; r++) {
        final (size, flow, minSize, minFlow) = rows[r];
        for (var c = 0; c < curves.length; c++) {
          final map = PressureMapping(size: size, flow: flow, curve: curves[c], minSize: minSize, minFlow: minFlow);
          final a = await alpha(frame, cell(map));
          final fw = cw ~/ k;
          final x0 = pad + c * (cw + pad), y0 = pad + r * (ch + pad);
          for (var y = 0; y < (ch ~/ k) * k; y++) {
            for (var x = 0; x < fw * k; x++) {
              final v = 255 - a[(y ~/ k) * fw + x ~/ k];
              fig.setPixelRgb(x0 + x, y0 + y, v, v, v);
            }
          }
        }
      }
      Directory(dir).createSync(recursive: true);
      File('$dir/$name.png').writeAsBytesSync(img_pkg.encodePng(fig));
    }
  });
}

extension on PressureMapping {
  PressureMapping copyOf({bool? size, bool? flow}) => PressureMapping(
    size: size ?? this.size,
    flow: flow ?? this.flow,
    curve: curve,
    minSize: minSize,
    minFlow: minFlow,
  );
}
