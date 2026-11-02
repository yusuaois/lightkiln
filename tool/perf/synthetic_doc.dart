// §3.2.10 的合成文档（固定随机种子），v1 形式（AdjustmentParams）。
//
// N 条画笔笔画：每条是 50–400 个点的随机游走，半径 10–150 源图像素，20% 是擦除，
// 轮流分到 3 个局部调整的画笔蒙版里；另有一个「修饰层」：100 笔仿制（spot_removal marks，
// 与 app 一样沿路径按 0.15 × 半径的间距取 mark，同一笔共用 createdAt）。
// 只用整数 / double 运算和自带的随机数，任何平台生成的文档都相同；阶段 6 把它迁移成 v2 后复测。
import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/local_adjustment.dart';
import 'package:e4pix/core/models/local_params.dart';
import 'package:e4pix/core/models/mask_shape.dart';

/// xorshift32，不依赖 dart:math 的 Random（实现可能随 SDK 变化）
class SyntheticRng {
  int _s;
  SyntheticRng(int seed) : _s = seed == 0 ? 0x9e3779b9 : seed & 0xffffffff;
  int nextU32() {
    var x = _s;
    x ^= (x << 13) & 0xffffffff;
    x ^= x >> 17;
    x ^= (x << 5) & 0xffffffff;
    return _s = x & 0xffffffff;
  }

  double next() => nextU32() / 4294967296.0;
  double range(double a, double b) => a + (b - a) * next();
  int intRange(int a, int b) => a + (nextU32() % (b - a + 1));

  /// 近似正态（12 个均匀数之和）
  double gauss() {
    var s = 0.0;
    for (var i = 0; i < 12; i++) {
      s += next();
    }
    return s - 6;
  }
}

/// 随机游走：[n] 个点，步长与半径成正比，碰到边界反弹；返回源图像素坐标
List<Offset> _walk(SyntheticRng r, int n, double radius, int w, int h) {
  var x = r.range(0.05, 0.95) * w, y = r.range(0.05, 0.95) * h;
  var theta = r.range(0, 2 * math.pi);
  final pts = <Offset>[Offset(x, y)];
  for (var i = 1; i < n; i++) {
    theta += r.gauss() * 0.35;
    final step = r.range(0.15, 0.5) * radius;
    x += math.cos(theta) * step;
    y += math.sin(theta) * step;
    if (x < 0 || x > w) {
      theta = math.pi - theta;
      x = x.clamp(0, w.toDouble());
    }
    if (y < 0 || y > h) {
      theta = -theta;
      y = y.clamp(0, h.toDouble());
    }
    pts.add(Offset(x, y));
  }
  return pts;
}

/// 合成文档。[strokes] = N；源图 [srcW]×[srcH]（几何为恒等，所以输出归一化 = 源图归一化）
AdjustmentParams syntheticDocument({
  required int strokes,
  required int srcW,
  required int srcH,
  int cloneStrokes = 100,
  int seed = 20261101,
}) {
  final r = SyntheticRng(seed);
  final perLocal = List.generate(3, (_) => <BrushStroke>[]);
  for (var i = 0; i < strokes; i++) {
    final radius = r.range(10, 150);
    final pts = _walk(r, r.intRange(50, 400), radius, srcW, srcH);
    perLocal[i % 3].add(
      BrushStroke(
        points: [for (final p in pts) Offset(p.dx / srcW, p.dy / srcH)],
        radius: radius / srcW,
        hardness: r.range(0.3, 1.0),
        flow: r.range(0.5, 1.0),
        erase: r.next() < 0.2,
      ),
    );
  }
  const localParams = [
    LocalParams(exposure: 0.5),
    LocalParams(exposure: -0.5),
    LocalParams(saturation: 30),
  ];
  final locals = [
    for (var i = 0; i < 3; i++)
      LocalAdjustment(
        id: 'l_perf_$i',
        name: 'perf $i',
        mask: BrushMask(strokes: perLocal[i]),
        params: localParams[i],
      ),
  ];

  final marks = <SpotMark>[];
  final t0 = DateTime.utc(2026, 11, 1, 12);
  for (var i = 0; i < cloneStrokes; i++) {
    final radius = r.range(10, 60);
    final path = _walk(r, r.intRange(20, 80), radius, srcW, srcH);
    final off = Offset(r.range(-800, 800), r.range(-800, 800));
    final createdAt = t0.add(Duration(seconds: i));
    // 沿路径按 0.15 × 半径取 mark（与 StampGestureHandler 的 PathBrushTracker 相同）
    final spacing = radius * 0.15;
    var carry = 0.0;
    void add(Offset t) {
      final s = Offset(
        (t.dx + off.dx).clamp(0, srcW.toDouble()),
        (t.dy + off.dy).clamp(0, srcH.toDouble()),
      );
      marks.add(
        SpotMark(
          source: Offset(s.dx / srcW, s.dy / srcH),
          target: Offset(t.dx / srcW, t.dy / srcH),
          radius: radius / srcW,
          hardness: 0.8,
          createdAt: createdAt,
        ),
      );
    }

    add(path.first);
    for (var k = 1; k < path.length; k++) {
      final a = path[k - 1], b = path[k];
      final seg = (b - a).distance;
      var t = spacing - carry;
      while (t <= seg) {
        add(Offset.lerp(a, b, t / seg)!);
        t += spacing;
      }
      carry = seg - (t - spacing);
    }
  }

  return AdjustmentParams(
    locals: locals,
    brushMarks: cloneStrokes == 0 ? const {} : {'spot_removal': marks},
  );
}

/// 场景 3 / 6 里新增的一笔（在给定的源图像素路径上）
BrushStroke syntheticStroke(List<Offset> srcPx, int srcW, int srcH, {double radiusPx = 60}) =>
    BrushStroke(
      points: [for (final p in srcPx) Offset(p.dx / srcW, p.dy / srcH)],
      radius: radiusPx / srcW,
    );
