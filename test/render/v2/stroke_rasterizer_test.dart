// 统一光栅化器（§3.1.7）与一笔之内的累积规则（§3.5.11 第 1 条）
//
// ① flow = 1：直线笔画的横截面等于笔尖衰减曲线，与点的疏密、LOD 无关；
// ② flow < 1：同一笔里重复涂抹逐渐加深，加深程度与点的疏密无关，且不超过 flow = 1 的结果；
// 另外：与 Dart 的数值积分参考一致（多块、端帽、单击）；paint / erase / opacity 的合成。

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

/// [a] → [b] 之间均匀 [n] 个点（含两端）
List<Vec2> line(Vec2 a, Vec2 b, int n) => [
  for (var i = 0; i < n; i++) a + (b - a) * (i / (n - 1)),
];

/// 覆盖率（alpha）0..1
Future<Float64List> coverage(StrokeRasterizer r, RasterFrame f, List<Stroke> s) async {
  final img = await r.rasterize(f, s);
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  img.dispose();
  final px = bd!.buffer.asUint8List();
  return Float64List.fromList([for (var i = 3; i < px.length; i += 4) px[i] / 255]);
}

/// 笔尖衰减（与 dab_coverage.frag 的 tipEdges / tipF 相同；[aa] 是 C 像素）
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

/// Dart 参考：c = min(fMax, 1 − (1 − flow)^F)，F 用细分求和逼近弧长积分
double reference(Stroke s, Vec2 p, double aa) {
  final pts = s.points.points.toList();
  final r = s.radius, h = s.hardness;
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

  // 200×100 的 C 区域，L0
  const f0 = RasterFrame(ui.Rect.fromLTWH(0, 0, 200, 100), 200, 100);
  // 同一区域，LOD 1 / LOD 2
  const f1 = RasterFrame(ui.Rect.fromLTWH(0, 0, 200, 100), 100, 50);
  const f2 = RasterFrame(ui.Rect.fromLTWH(0, 0, 200, 100), 50, 25);

  group('① flow = 1：横截面 = 笔尖曲线', () {
    for (final h in [0.0, 0.5, 0.9]) {
      test('硬度 $h：2 个点、81 个点、不均匀的点，结果相同且等于笔尖曲线', () async {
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
        expect(maxErr, lessThanOrEqualTo(1.5 / 255), reason: '最大误差 ${maxErr * 255}/255');
      });
    }

    test('与 LOD 无关：LOD 1、LOD 2 的像素中心处等于同一条笔尖曲线', () async {
      final s = stroke(line(const Vec2(20, 50), const Vec2(180, 50), 9), hardness: 0.5);
      for (final (frame, k) in [(f1, 1), (f2, 2)]) {
        final c = await coverage(raster, frame, [s]);
        var maxErr = 0.0;
        for (var j = 0; j < frame.height; j++) {
          for (var i = frame.width * 3 ~/ 10; i < frame.width * 7 ~/ 10; i++) {
            final p = frame.centerOf(i, j);
            // 软边宽 10 C 像素 ≥ 抗锯齿宽度（1 LOD 像素 = 2^k C 像素），曲线不变
            final want = tip((p.y - 50).abs(), 20, 0.5, 0);
            maxErr = math.max(maxErr, (c[j * frame.width + i] - want).abs());
          }
        }
        expect(maxErr, lessThanOrEqualTo(1.5 / 255), reason: 'LOD $k：${maxErr * 255}/255');
      }
    });
  });

  group('② flow < 1：重复涂抹逐渐加深，与点的疏密无关', () {
    test('来回三趟比一趟深，但不超过 flow = 1；点稀疏或密集结果相同', () async {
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
      expect(deeper, greaterThan(30 * 80 * 0.8), reason: '三趟应当明显比一趟深');
      expect(maxDiff, lessThanOrEqualTo(2 / 255), reason: '疏密不同：${maxDiff * 255}/255');
    });

    test('与 Dart 的弧长积分参考一致（多块、端帽）', () async {
      // 一条 100 个点的曲线：4 块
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
        expect(maxErr, lessThanOrEqualTo(3 / 255), reason: 'flow ${s.flow}：${maxErr * 255}/255');
      }
    });

    test('单击：中心 = flow，边缘按笔尖曲线', () async {
      final s = stroke([const Vec2(100, 50)], flow: 0.4, hardness: 0.5, radius: 20);
      final c = await coverage(raster, f0, [s]);
      expect(c[50 * 200 + 100], closeTo(0.4, 1.5 / 255));
      for (final x in [110, 114, 118]) {
        final want = reference(s, Vec2(x + 0.5, 50.5), 1);
        expect(c[50 * 200 + x], closeTo(want, 1.5 / 255), reason: 'x=$x');
      }
    });
  });

  group('笔画之间', () {
    test('paint = srcOver，erase = dstOut，opacity 是这一笔的上限', () async {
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
      expect(c[50 * 200 + 60], closeTo(1, 1 / 255), reason: '只有 paint');
      expect(c[50 * 200 + 150], closeTo(0, 1 / 255), reason: '被 erase 擦掉');
      expect(c[90 * 200 + 60], closeTo(0, 1 / 255), reason: '在两笔之外');
      expect(c[5 * 200 + 60], closeTo(0, 1 / 255));
      final halfOnly = await coverage(raster, f0, [half]);
      expect(halfOnly[30 * 200 + 100], closeTo(0.5, 1 / 255), reason: 'opacity 0.5 是上限');
      // 先 half 再 paint：srcOver 后 = 1
      expect(c[50 * 200 + 100], closeTo(1, 1 / 255));
    });
  });
}
