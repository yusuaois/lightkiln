// 统一光栅化器（§3.1.7）与一笔之内的累积规则（§3.5.11 第 1 条）
//
// ① flow = 1：直线笔画的横截面等于笔尖衰减曲线，与点的疏密、LOD 无关；
// ② flow < 1：同一笔里重复涂抹逐渐加深，加深程度与点的疏密无关，且不超过 flow = 1 的结果；
// 另外：与 Dart 的数值积分参考一致（多块、端帽、单击）；paint / erase / opacity 的合成。
// ③ 阶段 6 子步骤 b：不用高级混合和 saveLayer。一笔一次 draw（最多 8 块），更长的笔画分成几次
//    笔画按空间分成区域、每个区域一次 draw，分不开的小区域用 8 位的中间图接力：每次 draw 几块
//    （区域怎么分）、中途要不要先把画布栅格化，结果都逐字节相同。

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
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

/// 笔尖曲线（与 dab_coverage.frag 的 tipEdges / tipF 相同；[aa] 是 C 像素）。r·(1 + h) ≥ aa 时就是笔尖的值，
/// 更细的见 [reference]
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

/// Dart 参考：c = min(fMax, 1 − (1 − flow)^F)，F 用细分求和逼近弧长积分。细线（r·(1 + h) < aa）在 r* = aa / (1 + h)
/// 上算、再乘 k = r·(1 + h) / aa（半径不变的一笔，fMax 和块之间的插值都是这样）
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

    test('细线（r·(1 + h) < aa）：与 Dart 参考一致（k × 在 r* 上的；两块、端帽、单击）', () async {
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
        expect(maxErr, lessThanOrEqualTo(3 / 255), reason: '半径 ${s.radius}，flow ${s.flow}：${maxErr * 255}/255');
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

  group('③ 一笔分成几次 draw（阶段 6 子步骤 b）', () {
    tearDown(() {
      StrokeRasterizer.debugChunksPerDraw = null;
      StrokeRasterizer.debugTempBudgetBytes = null;
      debugUseSyncRaster = null;
    });

    /// 确定的随机游走：[n] 个点，步长 [step]，碰到 [w]×[h] 的边反弹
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

    // 一幅 400×300 的画布；另一幅只盖住规范空间的一部分、原点不在 0（修饰笔画的子 frame）
    const whole = RasterFrame(ui.Rect.fromLTWH(0, 0, 400, 300), 400, 300);
    const part = RasterFrame(ui.Rect.fromLTWH(37, 21, 240, 180), 240, 180);
    final sets = <String, List<Stroke>>{
      '14 块，flow < 1': [stroke(walk(4, 420, 4, 400, 300), flow: 0.15, hardness: 0.5, radius: 22)],
      '40 块，flow = 1': [stroke(walk(5, 1230, 2.5, 400, 300), hardness: 0.8, radius: 9)],
      '40 块，flow < 1': [stroke(walk(6, 1230, 2.5, 400, 300), flow: 0.1, hardness: 0.2, radius: 12)],
      '几笔叠在一起（不透明度、擦除）': [
        stroke(walk(10, 80, 7, 400, 300), radius: 30, hardness: 0.2, id: 'a'),
        stroke(walk(11, 300, 5, 400, 300), radius: 16, opacity: 0.5, flow: 0.6, id: 'b'),
        stroke(walk(12, 90, 7, 400, 300), radius: 25, mode: StrokeMode.erase, hardness: 0.7, id: 'c'),
        stroke(walk(13, 500, 3, 400, 300), radius: 12, opacity: 0.37, flow: 0.3, mode: StrokeMode.erase, id: 'd'),
        stroke(walk(14, 60, 9, 400, 300), radius: 40, opacity: 0.8, hardness: 0, id: 'e'),
      ],
      '从画布外面画进来': [
        stroke(
          [for (var i = 0; i < 400; i++) Vec2(-700 + i * 3.0, 150 + 60 * math.sin(i / 17))],
          radius: 20,
          flow: 0.4,
        ),
      ],
    };

    for (final e in sets.entries) {
      test('${e.key}：每次 draw 几块、中途栅格化都不改变结果', () async {
        for (final frame in [whole, part]) {
          final byApi = <Uint8List>[];
          // 两种栅化 API 各自比较（真实设备上一个后端只用一种）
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
              expect(diff, 0, reason: '${e.key}：sync $sync、每次 $k 块、预算 $budget 时有 $diff 个像素不同');
            }
          }
          debugUseSyncRaster = null;
          // 两种 API 之间：flutter_tester 里 toImage 和 toImageSync 对恰好落在取整边界上的混合结果
          // （不透明度 0.5 的笔画：0.5 · k / 255 · 255 = k / 2）取整方向不同，差 1 级
          var maxDiff = 0;
          for (var i = 0; i < byApi[0].length; i++) {
            maxDiff = math.max(maxDiff, (byApi[0][i] - byApi[1][i]).abs());
          }
          expect(maxDiff, lessThanOrEqualTo(1), reason: '${e.key}：两种栅化 API 之间差 $maxDiff 级');
        }
      });
    }

    test('长笔画按空间分成区域，每个区域一次 draw；只有分不开的小区域才用中间 pass', () async {
      Future<(int, int)> run(List<Vec2> pts, {double radius = 8}) async {
        (await raster.rasterize(whole, [stroke(pts, radius: radius)])).dispose();
        return (raster.debugLastDraws, raster.debugLastIntermediatePasses);
      }

      // 8 块以内：一次 draw，不分
      expect(await run(walk(21, 8 * 31 + 1, 3, 400, 300)), (1, 0));
      // 一条不回头的长笔画（40 块，沿对角线）：分成几个区域，没有中间 pass
      final long = [for (var i = 0; i < 40 * 31 + 1; i++) Vec2(10 + i * 0.3, 10 + i * 0.22)];
      final (draws, passes) = await run(long, radius: 6);
      expect(draws, inInclusiveRange(2, 40));
      expect(passes, 0);
      // 在一小块地方来回涂 20 块：分不开，一个区域里接力（20 块 = 2 个中间 pass + 1 次 draw）
      final blob = [
        for (var i = 0; i < 20 * 31 + 1; i++)
          Vec2(200 + 10 * math.cos(i * 0.7), 150 + 10 * math.sin(i * 1.1)),
      ];
      final (blobDraws, blobPasses) = await run(blob, radius: 20);
      expect(blobPasses, greaterThanOrEqualTo(2));
      expect(blobPasses, blobDraws * 2, reason: '每个区域 20 块：2 个中间 pass + 1 次 draw');
    });

    test('区域互不重叠、盖住全部块，每个区域带着与它相交的块', () {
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
          // 带的块正好是与它相交的那些，顺序不变
          expect(a.chunks, [for (var k = 0; k < rects.length; k++) if (rects[k].overlaps(a.rect)) k]);
          expect(a.chunks, isNotEmpty);
          // 超过 8 块的区域（要接力）不大于接力的上限
          if (a.chunks.length > 8) {
            expect(math.max(a.rect.width, a.rect.height), lessThanOrEqualTo(kStrokeMaxChainRegion));
          }
          for (final b in regions.skip(i + 1)) {
            expect(a.rect.overlaps(b.rect), isFalse, reason: '第 $round 轮：${a.rect} 与 ${b.rect} 重叠');
          }
        }
        // 中间 pass 不比「整个外包接力」多（外包不超过接力的上限时）
        if (math.max(bounds.width, bounds.height) <= kStrokeMaxChainRegion) {
          final passes = regions.fold(0, (n, a) => n + (a.chunks.length - 1) ~/ 8);
          expect(passes, lessThanOrEqualTo((rects.length - 1) ~/ 8), reason: '第 $round 轮');
        }
        // 每个块的面积都被区域盖住
        for (final (k, r) in rects.indexed) {
          var covered = 0.0;
          for (final a in regions) {
            final x = a.rect.intersect(r);
            if (x.width > 0 && x.height > 0) covered += x.width * x.height;
          }
          expect(covered, r.width * r.height, reason: '第 $round 轮：第 $k 块没有被盖全');
        }
      }
    });

    test('多次 draw 的笔画与 Dart 的弧长积分参考一致', () async {
      // 14 块：分成几个区域，各带不同的块。每块量化一次，误差比 4 块的略大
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
      print('多次 draw 对 Dart 参考：最大误差 ${(maxErr * 255).toStringAsFixed(2)}/255');
      expect(maxErr, lessThanOrEqualTo(4 / 255), reason: '${maxErr * 255}/255');
    });
  });
}
