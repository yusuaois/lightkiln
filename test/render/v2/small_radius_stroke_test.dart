// 很小的半径（零点几到几个**层像素**）的笔画在统一光栅化器里是什么样子。
//
// 局部画笔的大小可以小到输出宽度的 0.1%（再除以缩放）：6000 px 宽的图放到最大时落进文档的半径约 0.75 个 C 像素，
// 在更粗的层上（缩小之后看、缩略图）就是零点几个层像素；以后压力控制大小（最小 0.2）时还会再小五倍。
//
// 判据（硬度 1 / 0.7，斜率 0.03 / 0.37 / 1 的直线；量的是「垂直于线的面积 ÷ 单位长度」，即沿线每一列覆盖率之和 × cos θ）：
//   ① 半径 ≥ 抗锯齿宽度 ÷ (1 + 硬度)（硬度 1 时 0.5 个层像素）：面积 = 笔尖曲线的面积 r·(1 + 硬度)，线是连续的、
//      沿线均匀（每一列的和离平均值不超过 ±20%），没有空的列；
//   ② 更小的半径（**现状，已知的限制**）：线不会断、不会消失，也不会比半径 0.5 的线更重，但**不再按面积变淡**——
//      笔尖曲线的内边钳在 0，面积停在 抗锯齿宽度 / 2 + r·(1 + 硬度) / 2（r → 0 时相当于半个像素宽的线），而且沿线
//      不均匀（线经过像素中心的地方是 1，两个像素之间的地方淡，像一串珠子）。这一条记下的是现在的行为：改光栅化器
//      让细线按面积变淡的时候，这里的期望值要跟着改（`docs/plan/07-stage7-plan.md` 第 0 节「画笔大小」）；
//   ③ 同一笔在粗的层上：半径在 L2 上不足 0.5 个层像素时，直接在 L2 上画的比「L0 上画好再缩小」的重（②的后果），
//      在 L2 上 ≥ 0.5 时两者的面积相同。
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
import 'package:e4pix/render/raster/stroke_rasterizer.dart';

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

/// 笔尖曲线的面积（垂直于线、每单位长度）：内边没有被钳住时是 r·(1 + 硬度)；被钳在 0 时（r < aa / (1 + 硬度)）是
/// aa / 2 + r·(1 + 硬度) / 2。与 dab_coverage.frag 的 tipEdges 相同
double _profileArea(double r, double hardness) => math.max(r * (1 + hardness), kStrokeAaPx / 2 + r * (1 + hardness) / 2);

/// 半径不小于它时面积 = r·(1 + 硬度)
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

      test('② 更小的半径（现状）：不断、不消失、不比 0.5 的线重；面积停在 aa / 2 + r·(1 + 硬度) / 2，不按面积变淡', () async {
        for (final slope in slopes) {
          final (a, b) = _ends(slope);
          final at05 = stats(await coverage(_frame, [_line(a, b, 0.5, hardness)]), _w, _h, slope);
          var prev = 0.0;
          for (final r in [0.1, 0.2, 0.3, 0.4]) {
            final s = stats(await coverage(_frame, [_line(a, b, r, hardness)]), _w, _h, slope);
            final why = '半径 $r，斜率 $slope：$s';
            expect(s.empty, 0, reason: '整段消失 / 断开：$why');
            expect(s.area, lessThanOrEqualTo(at05.area + 0.01), reason: '比半径 0.5 的线重：$why');
            expect(s.area, greaterThan(prev), reason: '半径变大面积应当变大：$why');
            prev = s.area;
            // 现状：比按面积算的重（0.3 → 约 1.3–1.5 倍，0.1 → 约 3 倍）。改成按面积变淡之后这两行要换成
            // closeTo(r * (1 + hardness), …)
            // （斜率 1 的线每一列离像素中心的偏移都相同，取样只落在笔尖曲线的两处，量到的面积偏差大一些：容差 0.05）
            expect(s.area, closeTo(_profileArea(r, hardness), 0.05), reason: '现状的面积：$why');
            if (r <= 0.3) expect(s.area, greaterThan(1.25 * r * (1 + hardness)), reason: '现状比按面积算的重：$why');
            // 现状：线经过像素中心处的覆盖率是 1（斜率 1 的线每一列都偏开同样多，到不了 1）
            if (slope < 1) expect(s.peakMax, greaterThan(0.95), reason: why);
          }
        }
      });
    });
  }

  test('③ 同一笔在粗的层上：L2 上不足 0.5 个层像素时比「L0 画好再缩小」重，≥ 0.5 时面积相同', () async {
    const l2 = RasterFrame(ui.Rect.fromLTWH(0, 0, 240, 120), _w ~/ 4, _h ~/ 4);
    const slope = 0.37;
    final (a, b) = _ends(slope);
    for (final (rC, heavier) in [(0.75, true), (1.5, true), (2.0, false), (3.0, false), (6.0, false)]) {
      final stroke = _line(a, b, rC, 1.0);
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
      final why = 'C 里的半径 $rC（L2 上 ${rC / 4}）：直接画 ${direct.area.toStringAsFixed(3)}，L0 缩小 ${ref.area.toStringAsFixed(3)}';
      expect(ref.area, closeTo(2 * rC / 4, 0.02), reason: 'L0 上是按面积的：$why');
      expect(direct.empty, 0, reason: why);
      if (heavier) {
        // 现状（②的后果）：L2 上的半径 r < 0.5 时面积是 0.5 + r，不是 2r
        expect(direct.area, closeTo(0.5 + rC / 4, 0.03), reason: why);
        expect(direct.area, greaterThan(1.15 * ref.area), reason: why);
      } else {
        expect(direct.area, closeTo(ref.area, 0.03), reason: why);
      }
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
