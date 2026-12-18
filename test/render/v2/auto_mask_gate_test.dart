// 带颜色门的笔画光栅化（`dab_coverage_gated.frag`）：
// ① 写进覆盖率画布的值、接力的中间图对 Dart 的参照（test/helpers/auto_mask_reference.dart）
// ② 门恒为 1 时与不带门的那份逐位相同
// ③ tile ≡ 整块；一次 draw 几块、接力 ≡ 整笔
// ④ 不同 LOD：差 ≥ 0.1 的像素只在粗的那一层上跨着颜色边的那一列
// ⑤ 擦除的笔画也过门；画到规范层的边上、边外
// 设备套件的 raster 组也跑这个文件。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/raster/stroke_gate.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';

import '../../helpers/auto_mask_reference.dart';
import '../../helpers/render_helpers.dart';

const _w = 1536, _h = 1080, _rowH = 360;

void _say(Map<String, Object?> m) {
  // ignore: avoid_print
  print('AUTOMASK|${jsonEncode(m)}');
}

/// 三行合成的边：阶跃（暗 60 / 亮 190）、60 px 宽的渐变、左边带纹理；边在 [edgeX]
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

/// 2×2 平均（尺寸是偶数）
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

/// 一张合成的规范层：第 0、1、2 层的像素
class _Scene {
  final List<Uint8List> levels;
  _Scene._(this.levels);
  factory _Scene.rows(int edgeX) {
    final l0 = _rows(edgeX), l1 = _halve(l0, _w, _h);
    return _Scene._([l0, l1, _halve(l1, _w ~/ 2, _h ~/ 2)]);
  }

  /// 整层一个颜色
  factory _Scene.solid(int v) {
    Uint8List of(int w, int h) => Uint8List(w * h * 4)..fillRange(0, w * h * 4, v);
    return _Scene._([of(_w, _h), of(_w ~/ 2, _h ~/ 2), of(_w ~/ 4, _h ~/ 4)]);
  }

  int width(int m) => _w >> m;
  int height(int m) => _h >> m;
  RasterFrame frame(int m) => RasterFrame(const ui.Rect.fromLTWH(0, 0, 1536, 1080), width(m), height(m));

  /// 参照色：规范层长边 ≤ 1024 的最细的一层（这张图是第 1 层）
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

/// 沿着边的一笔：中心在亮的一侧 15 px（第 [row] 行）
Stroke _edgeStroke(int row, {double flow = 1}) =>
    _stroke([Vec2(783, row * _rowH + 70.0), Vec2(783, row * _rowH + 290.0)], flow: flow);

/// 来回穿过 x = 768 的一条波浪线，[n] 个点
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

  /// 带门地把 [strokes] 画到第 [m] 层的 [region]；导向图只给 [guideRect]（默认 = region 落在层内的部分）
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

  /// [alpha]（[region] 上的 8 位覆盖率）对一笔的参照：最大差几级、几个像素不同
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

  // 上限：shader 按 float32 算、参照按 float64，一个值离取整的分界不到 float32 的误差时两边可以取到不同的一边，
  // 所以 flow = 1（fRun 只经过 max 和取整）至多差 1 级；flow < 1 时每块的累积再取整一次、前一块的 1 级会带进下一块，
  // 至多 2 级
  final cases = <(String, Stroke Function(), int)>[
    ('沿着阶跃边的两个点', () => _edgeStroke(0), 1),
    ('波浪线 200 个点（7 块）', () => _stroke(_wave(200)), 1),
    ('波浪线 200 个点，flow 0.3', () => _stroke(_wave(200), flow: 0.3), 2),
    ('波浪线 300 个点（10 块），硬度 0.2', () => _stroke(_wave(300), hardness: 0.2, radius: 30), 1),
    ('带大小压力的波浪线', () => _stroke(_wave(120), pressure: [for (var i = 0; i < 120; i++) 0.2 + 0.6 * (i % 40) / 40]), 1),
    ('带大小压力，flow 0.4', () => _stroke(_wave(120), flow: 0.4, pressure: [for (var i = 0; i < 120; i++) 0.2 + 0.6 * (i % 40) / 40]), 2),
    ('细线（半径 0.4）', () => _stroke(_wave(60), radius: 0.4, hardness: 0.7), 1),
    ('细线，flow 0.5', () => _stroke(_wave(60), radius: 0.4, hardness: 0.7, flow: 0.5), 2),
    ('单击', () => _stroke(const [Vec2(775, 180)]), 1),
    ('单击，flow 0.5', () => _stroke(const [Vec2(775, 180)], flow: 0.5), 2),
  ];

  group('① 对参照', () {
    for (final (name, make, limit) in cases) {
      test(name, () async {
        final s = make();
        final got = await gated(rows768, 0, [s], edgeRegion);
        final r = against(got, edgeRegion, rows768.reference(s, 0));
        _say({'t': 'reference', 'case': name, 'maxLevels': r.max, 'differing': r.differing});
        expect(r.max, lessThanOrEqualTo(limit), reason: '$name：最大差 ${r.max} 级，${r.differing} 个像素不同');
        if (name.startsWith('沿着')) {
          // 笔的中心线都在亮的一侧：暗的一侧（x < 768）没有覆盖，亮的一侧有
          var dark = 0;
          for (var y = 0; y < 360; y++) {
            for (var x = 0; x < 120; x++) {
              dark = math.max(dark, got[y * 256 + x]);
            }
          }
          expect(dark, 0, reason: '暗的一侧应当被门掉');
          expect(got[180 * 256 + 143], 255);
        }
      });
    }

    test('接力的中间图（fRun、aRun）', () async {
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

    test('不带门的参照 ≡ dab_coverage.frag（参照本身的核对）', () async {
      for (final (name, make, limit) in cases) {
        final s = make();
        final r = against(await plain(rows768, 0, [s], edgeRegion), edgeRegion, rows768.reference(s, 0, gated: false));
        expect(r.max, lessThanOrEqualTo(limit), reason: '$name：最大差 ${r.max} 级');
      }
    });
  });

  group('② 门恒为 1', () {
    final solid = _Scene.solid(128);
    test('与不带门的那份逐位相同', () async {
      for (final (name, make, _) in cases) {
        final s = make();
        final d = diff(await gated(solid, 0, [s], edgeRegion), await plain(solid, 0, [s], edgeRegion));
        _say({'t': 'gateOne', 'case': name, 'maxLevels': d.max, 'differing': d.differing});
        expect(d.differing, 0, reason: '$name：${d.differing} 个像素不同，最大 ${d.max} 级');
      }
    });
  });

  group('③ 等价', () {
    test('tile ≡ 整块（导向图只给这一块）', () async {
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
          expect(bad, 0, reason: '$tile：$bad 个像素不同');
        }
      }
    });

    test('一次 draw 几块、接力 ≡ 整笔', () async {
      // 在一小块地方来回涂：分不开，按组接力
      final scribble = [for (var i = 0; i < 300; i++) Vec2(768 + 40 * math.sin(i * 0.9), 180 + 60 * math.cos(i * 0.37))];
      for (final s in [_stroke(_wave(300)), _stroke(scribble, radius: 30), _stroke(scribble, radius: 30, flow: 0.2)]) {
        final whole = await gated(rows768, 0, [s], edgeRegion);
        try {
          for (final perDraw in [1, 3]) {
            StrokeRasterizer.debugChunksPerDraw = perDraw;
            final d = diff(await gated(rows768, 0, [s], edgeRegion), whole);
            expect(d.differing, 0, reason: '每次 draw $perDraw 块：${d.differing} 个像素不同，最大 ${d.max} 级');
          }
          StrokeRasterizer.debugChunksPerDraw = 2;
          StrokeRasterizer.debugTempBudgetBytes = 1;
          final d = diff(await gated(rows768, 0, [s], edgeRegion), whole);
          expect(d.differing, 0, reason: '中途栅格化：${d.differing} 个像素不同');
        } finally {
          StrokeRasterizer.debugChunksPerDraw = null;
          StrokeRasterizer.debugTempBudgetBytes = null;
        }
        // 接力的结果也对参照
        final r = against(whole, edgeRegion, rows768.reference(s, 0));
        expect(r.max, lessThanOrEqualTo(s.flow < 1 ? 2 : 1));
      }
    });
  });

  group('④ 不同 LOD', () {
    for (final edgeX in [768, 770]) {
      test('边在 x = $edgeX：差 ≥ 0.1 的像素只在跨着颜色边的那一列', () async {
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
                // 粗的那一层上跨着颜色边的那一列：只有边不对齐到 4 时才有
                if (!(edgeX % 4 != 0 && 160 + x == edgeX ~/ 4)) elsewhere++;
              }
            }
          }
          _say({'t': 'lod', 'edgeX': edgeX, 'row': row, 'max': double.parse(maxD.toStringAsFixed(4)), 'over0.1': over, 'outsideEdgeColumn': elsewhere});
          expect(elsewhere, 0, reason: '第 $row 行：$elsewhere 个差 ≥ 0.1 的像素不在边上那一列（最大差 $maxD）');
        }
      });
    }
  });

  group('⑤ 擦除、层的边', () {
    test('擦除的笔画也过门', () async {
      // 先不带门地涂满一条，再带门地擦：亮的一侧擦掉，暗的一侧留着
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
      expect(maxD, lessThanOrEqualTo(2), reason: 'dstOut 的取整再加 1 级');
      expect(after[180 * 256 + 100], before[180 * 256 + 100], reason: '暗的一侧不擦');
      expect(after[180 * 256 + 143], lessThanOrEqualTo(2), reason: '亮的一侧擦掉');
    });

    test('靠近层的底边、右边，画到层外', () async {
      final s = _stroke([const Vec2(1490, 1050), const Vec2(1528, 1074)]);
      // 画布在层内，贴着右下角
      const inside = ui.Rect.fromLTRB(1408, 952, 1536, 1080);
      final a = against(await gated(rows768, 0, [s], inside), inside, rows768.reference(s, 0));
      expect(a.max, lessThanOrEqualTo(1));
      // 画布伸到层外：导向图只有层内的那一块，层外的像素取边上的纹素
      const beyond = ui.Rect.fromLTRB(1408, 952, 1600, 1144);
      final got = await gated(rows768, 0, [s], beyond, guideRect: inside);
      final b = against(got, beyond, rows768.reference(s, 0));
      expect(b.max, lessThanOrEqualTo(1));
      expect(got.any((v) => v > 0), isTrue);
      // 画布整个在层外（右边）：读的是层最右边那一列
      const outside = ui.Rect.fromLTRB(1536, 952, 1600, 1080);
      final d = against(
        await gated(rows768, 0, [s], outside, guideRect: const ui.Rect.fromLTRB(1535, 952, 1536, 1080)),
        outside,
        rows768.reference(s, 0),
      );
      expect(d.max, lessThanOrEqualTo(1));
      // 第 2 层同样
      const inside2 = ui.Rect.fromLTRB(352, 238, 384, 270);
      final c = against(await gated(rows768, 2, [s], inside2), inside2, rows768.reference(s, 2));
      expect(c.max, lessThanOrEqualTo(1));
    });
  });
}
