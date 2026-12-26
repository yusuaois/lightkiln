// 能力回归（阶段 7 的准备，spike S11）：涂抹中每一帧只重画「这一笔还没定下来的那几块」的外包（脏矩形），
// 画布上其余的地方沿用上一帧——松手时的画布与「从头把这一笔画完」逐位相同；途中任何一帧也与「从头画到这里」相同。
//
// 依据：`dab_coverage.frag` 一笔的覆盖率是按块（32 个点）依次折叠出来的，每块之后量化到 8 位；外包不含某个像素的块
// 对它是恒等的。折线的点里，除最后两个之外都不会因为后面又来了点而改变（`StrokePolyline.of` 合并相邻点的规则只动
// 最后保留的那个点和终点），所以点数够了的块就定下来了（[finalChunks]），之后再画多少都不变；没定下来的只有最后
// 一两块。每帧的脏矩形 = 「上一帧还没定下来的那些点」在上一帧和这一帧里的外包之并。这一帧在脏矩形里从**已提交的
// 覆盖率**出发把到目前为止的整笔画一遍（`StrokeRasterizer.rasterize` 的 `base` + `region`，与覆盖率缓存「接着画」
// 是同一个入口），不在上一帧的结果上叠加（srcOver 叠两次不等于一次）。
//
// 每帧的脏矩形由产品里的 `LiveStrokeTracker` 给（阶段 7b：实时会话用的就是它；这份测试原来自带一个原型，7b 换成了
// 产品的那一个）。也在真机上跑：
//   fvm flutter run test/render/v2/live_accum_capability_test.dart -d <设备>
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/raster/live_stroke_tracker.dart';
import 'package:e4pix/render/raster/stroke_fold.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';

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

/// 涂抹中的覆盖率画布：[base] 是已提交的笔画的覆盖率，[live] 是加上正在画的这一笔之后的。每帧只重画
/// [LiveStrokeTracker] 给的那一块
class LiveCoverage {
  LiveCoverage(this.raster, this.frame, this.base) : live = base.clone();

  final StrokeRasterizer raster;
  final RasterFrame frame;
  final ui.Image base;
  ui.Image live;

  late final LiveStrokeTracker _tracker = LiveStrokeTracker(frame);
  late final StrokeFold fold = StrokeFold(frame, _canvas, tracker: _tracker);

  /// 统计：帧数、每帧脏矩形的面积、每帧的 draw 数和中间 pass 数
  int frames = 0;
  final areas = <double>[];
  final draws = <int>[];
  final midPasses = <int>[];

  ui.Rect get _canvas => ui.Rect.fromLTWH(0, 0, frame.width.toDouble(), frame.height.toDouble());

  /// 这一笔到目前为止是 [partial]：更新 [live]。返回这一帧的脏矩形（没有可画的时为 null）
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
    // 一帧接一帧画下去的图：隔一阵另存一份，不让几千帧连成一条链（折格子的另存会把 `rasterizePass` 自己攒的字节数清零）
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

/// 一笔的前 [n] 个点
Stroke _prefix(Stroke s, int n) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.sublistView(s.points.xy, 0, 2 * n),
    pressure: Uint8List.sublistView(s.points.pressure, 0, n),
    dt: Uint16List.sublistView(s.points.dt, 0, n),
  ),
);

/// 随机游走的一笔。[step]：相邻点的距离（C 像素，可以小到触发相邻点合并）；[box]：限制在这个范围里来回涂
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

/// [s] 的点换上 0.2 → 0.8 → 0.2 的压力，映射是笔的一笔开着两个选项时写的那种（gamma 曲线、大小和流量各有下限）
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
  (name: '普通的一笔', scale: 1.0, make: (r, s) => _walk(r, 's_live', 180, radius: 12)),
  (
    name: '压力控制大小',
    scale: 1.0,
    make: (r, s) => _walk(r, 's_live', 200, radius: 16, pressure: const PressureMapping(size: true, minSize: 0.2)),
  ),
  (
    name: '流量 < 1，压力控制大小和流量',
    scale: 1.0,
    make: (r, s) => _walk(
      r, 's_live', 220, //
      radius: 18, hardness: 0.4, flow: 0.35, pressure: const PressureMapping(size: true, flow: true, minSize: 0.3),
    ),
  ),
  (
    name: '擦除、不透明度 0.6、软边',
    scale: 1.0,
    make: (r, s) => _walk(r, 's_live', 160, radius: 22, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
  ),
  (
    name: '在一小块地方来回涂 600 个点（很多块叠在一起）',
    scale: 1.0,
    make: (r, s) => _walk(
      r, 's_live', 600, //
      radius: 20, flow: 0.5, step: 4, box: const ui.Rect.fromLTWH(150, 100, 90, 70),
      pressure: const PressureMapping(flow: true),
    ),
  ),
  (
    name: '点很密（相邻点被合并），画布是一半的分辨率',
    scale: 2.0,
    make: (r, s) => _walk(r, 's_live', 900, radius: 14, step: 0.35, scale: s, pressure: const PressureMapping(size: true)),
  ),
  (
    name: '笔尖比画布上的区域还大',
    scale: 1.0,
    make: (r, s) => _walk(r, 's_live', 150, radius: 90, hardness: 0.3, flow: 0.6, step: 8),
  ),
  (
    name: '画布是两倍的分辨率（点稀）',
    scale: 0.5,
    make: (r, s) => _walk(r, 's_live', 120, radius: 9, step: 4, scale: s, pressure: const PressureMapping(size: true, flow: true)),
  ),
  (
    name: '笔的一笔：gamma 曲线、流量的下限，压力 0.2 → 0.8 → 0.2',
    scale: 1.0,
    make: (r, s) => _pressed(_walk(r, 's_live', 240, radius: 14, hardness: 0.6)),
  ),
  (
    name: '笔的一笔，小画笔：最轻的两头是细线、中间不是',
    scale: 1.0,
    make: (r, s) => _pressed(_walk(r, 's_live', 240, radius: 1.5, hardness: 0.2, step: 2), minSize: 0.05),
  ),
];

void main() {
  late ShaderRegistry shaders;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });

  test('finalChunks：点数与定下来的块数', () {
    expect(finalChunks(1), 0);
    expect(finalChunks(33), 0);
    expect(finalChunks(34), 1); // 第 0 块 [0, 32)：32 ≤ 34 − 2
    expect(finalChunks(64), 1);
    expect(finalChunks(65), 2); // 第 1 块 [31, 63)：63 ≤ 65 − 2
    // 定下来的块在更长的折线里点不变：对随机的一笔逐个前缀核对
    final r = math.Random(3);
    final s = _walk(r, 's', 400, radius: 5, step: 0.3);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final full = StrokePolyline.of(s, frame);
    for (var n = 1; n <= 400; n += 3) {
      final line = StrokePolyline.of(_prefix(s, n), frame);
      final stable = 31 * finalChunks(line.length) + (finalChunks(line.length) > 0 ? 1 : 0);
      for (var i = 0; i < stable; i++) {
        expect(line.x[i], full.x[i], reason: '前 $n 个点，折线的第 $i 个点');
        expect(line.y[i], full.y[i]);
        expect(line.r[i], full.r[i]);
        expect(line.logFlow[i], full.logFlow[i]);
      }
    }
  });

  test('peek：只问不动——给出的矩形、之后的状态都和直接 advance 的一样', () {
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    for (var seed = 0; seed < 12; seed++) {
      final r = math.Random(seed);
      final s = _walk(r, 's', 160, radius: 2 + 10 * r.nextDouble(), step: 0.2 + 4 * r.nextDouble());
      final asked = LiveStrokeTracker(frame), plain = LiveStrokeTracker(frame);
      var n = 0;
      while (n < 160) {
        n = math.min(160, n + 1 + r.nextInt(5));
        final p = _prefix(s, n);
        // 问的那一笔不一定就是接着画的那一笔（来了新的点）；同一笔也可以问几次
        if (r.nextBool()) asked.peek(_prefix(s, math.max(1, n - 1)));
        final got = asked.peek(p);
        if (r.nextBool()) expect(asked.peek(p), got);
        final all = r.nextInt(12) == 0;
        final want = plain.advance(p, all: all);
        if (!all) expect(got, want, reason: '第 $seed 笔，前 $n 个点');
        expect(asked.advance(p, all: all), want, reason: '第 $seed 笔，前 $n 个点，问过之后往前走');
        expect(asked.bounds, plain.bounds);
        // 点没有变：问、走都没有可重画的，状态不动
        expect(asked.peek(p), isNull);
        expect(asked.advance(p), isNull);
        expect(plain.advance(p), isNull);
      }
    }
  });

  test('压力控制流量、开头满压力、后来变轻：已经画过的地方也换成带累积的算法', () async {
    // 流量处处是 1 时一笔的覆盖率就是 fMax，有一处小于 1 就是 min(fMax, 累积)：很大的硬边笔尖边上最淡的几级，两种不一样
    const radius = 1200.0;
    final raster = StrokeRasterizer(shaders);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    // 笔的下沿斜着穿过画布（取到边上的各种相位），笔尖一路往右走远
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
        expect(diff, 0, reason: '前 $have 个点：有 $diff 个像素不同，最多差 $most 级');
      }
    } finally {
      live.dispose();
      base.dispose();
    }
  });

  for (final cs in _cases) {
    test('每帧只重画脏矩形 ≡ 从头画：${cs.name}', () async {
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
              // 每帧来 1–7 个点（120 Hz 的输入对 60 Hz 的帧是 2 个；卡一下就是好几个）
              have = math.min(n, have + 1 + r.nextInt(7));
              await live.update(_prefix(stroke, have));
              frameNo++;
              if (frameNo % 9 == 0 || have == n) {
                // 这一帧的画布 ≡ 从头画到这里（已提交的笔画 + 这一笔的前 have 个点）
                final scratch = await raster.rasterize(frame, [...committed, _prefix(stroke, have)]);
                final a = await _pixels(live.live), b = await _pixels(scratch);
                scratch.dispose();
                expect(listEquals(a, b), isTrue, reason: '${cs.name}，种子 $seed，第 $frameNo 帧（$have / $n 个点）');
              }
            }
            // 点不再来：再更新一次不改变画布
            final before = await _pixels(live.live);
            await live.update(stroke);
            expect(listEquals(before, await _pixels(live.live)), isTrue, reason: '${cs.name}：重复更新');
            // 与「在已提交的覆盖率上接着画整笔」也相同（覆盖率缓存的做法）
            final cont = await raster.rasterize(frame, [stroke], base: base);
            expect(listEquals(before, await _pixels(cont)), isTrue, reason: '${cs.name}：base 接着画');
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
    ('3000 个点在一小块地方来回涂', 400, 300, const ui.Rect.fromLTWH(150, 100, 90, 70), 7.0),
    ('3000 个点大片扫（跨着格子线）', 1300, 700, const ui.Rect.fromLTWH(200, 50, 900, 600), 24.0),
  ]) {
    test('$name：第一帧之后每帧最多 3 个中间 pass，总数不超过帧数的 5 %', () async {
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
          expect(listEquals(a, b), isTrue, reason: '$name：前 $have 个点');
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
