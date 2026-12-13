// 很小的半径（零点几到几个**层像素**）的笔画在统一光栅化器里是什么样子。
//
// 局部画笔的大小可以小到输出宽度的 0.1%（再除以缩放）：6000 px 宽的图放到最大时落进文档的半径约 0.75 个 C 像素，
// 在更粗的层上（缩小之后看、缩略图）就是零点几个层像素；以后压力控制大小（最小 0.2）时还会再小五倍。
//
// 判据（斜率 0.03 / 0.37 / 1 的直线；量的是「垂直于线的面积 ÷ 单位长度」，即沿线每一列覆盖率之和 × cos θ）。
// r* = 抗锯齿宽度 ÷ (1 + 硬度)（硬度 1 时 0.5、0.7 时 0.59、0 时 1.0 个层像素）：
//   ① 半径 ≥ r*：面积 = 笔尖曲线的面积 r·(1 + 硬度)，线是连续的、沿线均匀（每一列的和离平均值不超过 ±20%），
//      没有空的列；
//   ② 更小的半径（0.05–0.55，硬度 0 / 0.7 / 1）：按面积变淡——面积 = r·(1 + 硬度)（± 5 %，再加列和的一级量化），
//      沿线均匀，没有空的列；
//   ③ 同一笔在粗的层上：直接在 L2 上画与「L0 上画好再 4 × 4 平均缩小」的面积之比在 0.9–1.1；
//   ④ 流量 0.3、r < r*：覆盖率 = k × 同一笔在 r* 上的覆盖率（k = r / r*，逐像素 ±1 级；一块的直线、四块的折线）；
//   ⑤ 逐点半径从 0.1 线性变到 2 个层像素：覆盖率随半径不减，跨过 r* 的地方不跳。
// 另外：半径 0.1 个层像素的笔画压在 tile 的边界上，tile ≡ 整图、带缓存 ≡ 冷渲染。
//
// `E4PIX_SMALL_RADIUS_FIGURE=<目录>`：另外把放大的图写到那个目录（small_radius_h1.0.png、…_h0.7.png、…_lod.png）。
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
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

Stroke _line(Vec2 a, Vec2 b, double radius, double hardness) => Stroke(
  id: const NodeId('s_thin'),
  mode: StrokeMode.paint,
  radius: radius,
  hardness: hardness,
  flow: 1,
  opacity: 1,
  points: StrokePoints.fromVecs([a, b]),
);

/// 斜率 [slope] 的线的两端（C 像素 = L0 的层像素）；起点不在像素中心上，沿线各种亚像素位置都会经过
(Vec2, Vec2) _ends(double slope) {
  const x0 = 20.0, y0 = 15.3;
  final x1 = slope >= 1 ? 110.0 : 220.0;
  return (const Vec2(x0, y0), Vec2(x1, y0 + (x1 - x0) * slope));
}

/// 一笔：流量、逐点压力（压力控制大小，最小 [minSize]）可选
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

/// r*：半径不小于它时笔尖是原来的曲线，面积 = r·(1 + 硬度)；更小的按它的形状、乘 r / r*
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

  /// 线的中段（离两端 8 px 以上）每一列的覆盖率之和：面积（平均值 × cos θ）、最小 / 最大与平均值的比、空的列数、
  /// 每一列最大覆盖率的范围。[scale]：画布像素 ÷ C 像素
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
    group('硬度 $hardness', () {
      test('① 半径 ≥ ${_trueFrom(hardness).toStringAsFixed(2)} 个层像素：面积 = r·(1 + 硬度)，连续、沿线均匀', () async {
        for (final r in [0.5, 0.6, 0.75, 1.0, 2.0, 4.0]) {
          if (r < _trueFrom(hardness)) continue;
          for (final slope in slopes) {
            final (a, b) = _ends(slope);
            final s = stats(await coverage(_frame, [_line(a, b, r, hardness)]), _w, _h, slope);
            final why = '半径 $r，斜率 $slope：$s';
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
    test('② 硬度 $hardness、半径 < ${_trueFrom(hardness).toStringAsFixed(2)}：按面积变淡，面积 = r·(1 + 硬度)，沿线均匀、没有空列', () async {
      for (final slope in slopes) {
        final (a, b) = _ends(slope);
        for (final r in [0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.55]) {
          if (r >= _trueFrom(hardness)) continue;
          final s = stats(await coverage(_frame, [_line(a, b, r, hardness)]), _w, _h, slope);
          final why = '半径 $r，斜率 $slope：$s';
          final area = r * (1 + hardness);
          // 每一列的和是几个 8 位的值相加：± 5 % 之外再留一级的量化（k 很小时一列只有一两个很淡的像素）
          expect(s.area, closeTo(area, 0.05 * area + 1 / 255), reason: why);
          expect(s.empty, 0, reason: why);
          expect(s.minOverMean, greaterThan(0.8), reason: why);
          expect(s.maxOverMean, lessThan(1.2), reason: why);
        }
      }
    });
  }

  test('③ 同一笔在粗的层上：直接在 L2 上画与「L0 上画好再 4 × 4 平均缩小」的面积之比在 0.9–1.1', () async {
    const l2 = RasterFrame(ui.Rect.fromLTWH(0, 0, 240, 120), _w ~/ 4, _h ~/ 4);
    const slope = 0.37;
    final (a, b) = _ends(slope);
    for (final hardness in [1.0, 0.7]) {
      for (final rC in [0.4, 0.75, 1.5, 2.0, 3.0, 6.0]) {
        final stroke = _line(a, b, rC, hardness);
        final l0 = await coverage(_frame, [stroke]);
        final direct = stats(await coverage(l2, [stroke]), l2.width, l2.height, slope, scale: 0.25);
        // L0 缩小到 L2：4×4 平均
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
        final why = '硬度 $hardness，C 里的半径 $rC（L2 上 ${rC / 4}）：直接画 ${direct.area.toStringAsFixed(3)}，'
            'L0 缩小 ${ref.area.toStringAsFixed(3)}';
        expect(ref.area, closeTo((1 + hardness) * rC / 4, 0.02), reason: 'L0 上是按面积的：$why');
        expect(direct.empty, 0, reason: why);
        expect(direct.area / ref.area, inInclusiveRange(0.9, 1.1), reason: why);
      }
    }
  });

  test('④ 流量 0.3、r < r*：覆盖率 = k × 同一笔在 r* 上的（逐像素 ±1 级；一块的直线、101 个点四块的折线）', () async {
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
            final why = '硬度 $hardness，斜率 $slope，半径 $r（k = ${k.toStringAsFixed(3)}）${many ? '，四块' : ''}：'
                '最大差 ${(worst * 255).toStringAsFixed(2)} 级，在 (${at % _w}, ${at ~/ _w})';
            expect(lit, greaterThan(100), reason: '线画出来了：$why');
            // 两边每块之后各量化一次：一块时最多差一级；四块的接缝处两块都有贡献，最多 1 + k 级
            expect(worst * 255, lessThanOrEqualTo((many ? 1 + k : 1.0) + 1e-6), reason: why);
          }
        }
      }
    }
  });

  test('⑤ 逐点半径从 0.1 线性变到 2 个层像素：覆盖率随半径不减，跨过 r* 的地方不跳', () async {
    const hardness = 0.7;
    final rs = _trueFrom(hardness);
    for (final flow in [1.0, 0.3]) {
      for (final y0 in [15.3, 15.0]) {
        // 水平线，每 2 px 一个点；压力 0 → 1，半径 = 2·(0.05 + 0.95·p)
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
          final why = '流量 $flow，y $y0，第 $x 列（半径约 ${r1.toStringAsFixed(2)}）：列和差 ${d.toStringAsFixed(2)} 级';
          if (flow >= 1 || r1 < rs + 0.1) {
            expect(d, greaterThanOrEqualTo(-1.0 - 1e-9), reason: '变淡了：$why');
          } else {
            // 粗的那一段（半径 ≥ r*，没有变的代码）：累积按每一段的中点半径算，相邻两列可以差一点
            expect(d, greaterThanOrEqualTo(-2.0 - 1e-9), reason: '变淡了：$why');
          }
          if (crossing) {
            cross = math.max(cross, d.abs());
          } else {
            other = math.max(other, d.abs());
          }
        }
        expect(cross, lessThanOrEqualTo(other + 1.0), reason: '流量 $flow，y $y0：跨 r* 处 $cross 级，别处最大 $other 级');
      }
    }
  });

  group('半径 0.1 的笔画压在 tile 的边界上', () {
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

    // 半径 0.1 C 像素（L0 上 0.1 个层像素，L1 上 0.05）：竖线、横线压在 L0 的 tile 边界 160 上和 L1 的边界 320（C）上，
    // 一个点在两层共同的 tile 角上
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
      test('流量 $flow：tile ≡ 整图（L0、L1；效果和蒙版显示）', () async {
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
                      first ??= '${e.key} 层里 (${rect.left + x}, ${rect.top + y})';
                      break;
                    }
                  }
                }
              }
            }
            expect(differing, 0, reason: 'L$lod ${purpose.name}：$differing 个像素不同，第一处 $first');
          }
        }
      });

      test('流量 $flow：带缓存 ≡ 冷渲染（同一份文档再渲染一次、再加一笔细线）', () async {
        final ex = DocRenderExecutor(shaders, cache: TileCache());
        final d1 = doc(thin(flow));
        final d2 = doc([
          ...thin(flow),
          _stroke([for (var i = 0; i <= 60; i++) Vec2(100 + 10.0 * i, 420 - 5.0 * i)], 0.3, 0.7, flow: flow, id: 's_more'),
        ]);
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
      });
    }
  });

  test('放大的图（E4PIX_SMALL_RADIUS_FIGURE）', () async {
    final dir = Platform.environment['E4PIX_SMALL_RADIUS_FIGURE'];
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
          // 截线的中点周围的一块
          final cx = ((a.x + b.x) / 2).round(), cy = ((a.y + b.y) / 2).round();
          fig.blit(c, _w, _h, cx - cropW ~/ 2, cy - cropH ~/ 2, cropW, cropH, zoom, labelW + k * (cropW * zoom + pad),
              labelH + j * (cropH * zoom + pad));
        }
      }
      await fig.save('$dir/small_radius_h$hardness.png');
    }
    // 同一笔：L0（放大 3 倍）、直接在 L2 上画（放大 12 倍）、L0 缩小到 L2（放大 12 倍）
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

/// 一张灰底的图：往上贴放大的覆盖率（最近邻）和数字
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

  /// 覆盖率 [c]（[w] × [h]）里从 (sx, sy) 起 cw × ch 的一块，放大 [zoom] 倍贴到 (dx, dy)：黑底白线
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

  // 3 × 5 的数字、小数点，和列标题用的 L、>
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
