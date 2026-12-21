// §3.2.10 的合成文档（固定随机种子），v1 形式（AdjustmentParams）。
//
// N 条画笔笔画：每条是 50–400 个点的随机游走，半径 10–150 源图像素，20% 是擦除，
// 轮流分到 3 个局部调整的画笔蒙版里；另有一个「修饰层」：100 笔仿制（spot_removal marks，
// 与 app 一样沿路径按 0.15 × 半径的间距取 mark，同一笔共用 createdAt）。
// 只用整数 / double 运算和自带的随机数，任何平台生成的文档都相同；阶段 6 把它迁移成 v2 后复测。
import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/core/document/document.dart' as v2;
import 'package:e4pix/core/geometry/vec.dart' show Vec2;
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

/// 更像真实使用的文档（label `r<N>`，例如 `r150`）：3 个画笔局部调整，每个 [perLocalMin]–[perLocalMax] 笔
/// （N 是总数，只用来定种子之外的笔数上限：每个局部调整取 min(N / 3, 区间里的随机数)），每笔是一段长度为图宽
/// 5–15% 的平滑曲线（点距 0.25 × 半径），半径 15–100 源图像素，10% 是擦除；另有 [cloneStrokes] 笔仿制。
/// 合成的 N = 500 是一个组件约 167 笔、每笔是 50–400 个点的随机游走（横跨大半张图），这一份是它的对照
AdjustmentParams realisticDocument({
  required int strokes,
  required int srcW,
  required int srcH,
  int perLocalMin = 30,
  int perLocalMax = 60,
  int cloneStrokes = 20,
  int seed = 20261130,
}) {
  final r = SyntheticRng(seed);
  final perLocal = List.generate(3, (_) => <BrushStroke>[]);
  for (var l = 0; l < 3; l++) {
    final count = math.min((strokes / 3).ceil(), r.intRange(perLocalMin, perLocalMax));
    // 每个局部调整的笔画集中在图上的一片区域里（真实的修图：天空、人脸、前景）
    final cx = r.range(0.2, 0.8) * srcW, cy = r.range(0.2, 0.8) * srcH;
    for (var i = 0; i < count; i++) {
      final radius = r.range(15, 100);
      final length = r.range(0.05, 0.15) * srcW;
      final spacing = radius * 0.25;
      final pts = math.max(3, (length / spacing).round());
      var x = (cx + r.gauss() * 0.08 * srcW).clamp(0, srcW.toDouble());
      var y = (cy + r.gauss() * 0.08 * srcH).clamp(0, srcH.toDouble());
      var theta = r.range(0, 2 * math.pi);
      final path = <Offset>[Offset(x.toDouble(), y.toDouble())];
      for (var k = 1; k < pts; k++) {
        theta += r.gauss() * 0.08;
        x = (x + math.cos(theta) * spacing).clamp(0, srcW.toDouble());
        y = (y + math.sin(theta) * spacing).clamp(0, srcH.toDouble());
        path.add(Offset(x.toDouble(), y.toDouble()));
      }
      perLocal[l].add(
        BrushStroke(
          points: [for (final p in path) Offset(p.dx / srcW, p.dy / srcH)],
          radius: radius / srcW,
          hardness: r.range(0.3, 1.0),
          flow: r.range(0.5, 1.0),
          erase: r.next() < 0.1,
        ),
      );
    }
  }
  final base = syntheticDocument(strokes: 0, cloneStrokes: cloneStrokes, srcW: srcW, srcH: srcH, seed: seed);
  return AdjustmentParams(
    locals: [
      for (var i = 0; i < 3; i++)
        LocalAdjustment(
          id: base.locals[i].id,
          name: base.locals[i].name,
          mask: BrushMask(strokes: perLocal[i]),
          params: base.locals[i].params,
        ),
    ],
    brushMarks: base.brushMarks,
  );
}

/// 场景 3 / 6 里新增的一笔（在给定的源图像素路径上）
BrushStroke syntheticStroke(List<Offset> srcPx, int srcW, int srcH, {double radiusPx = 60}) =>
    BrushStroke(
      points: [for (final p in srcPx) Offset(p.dx / srcW, p.dy / srcH)],
      radius: radiusPx / srcW,
    );

// ── 快照（迁移之后的 v2 文档上）──

/// 合成文档的三种历史快照，都不带锐化差别：
/// - a：只差调色（曝光 −0.5；修饰、降噪、局部调整与当前相同）；
/// - b：调色和降噪都不同（a 再加降噪 30 / 20）；
/// - c：只差笔画（去掉每个画笔组件最后 10 % 的笔画和最后 10 笔修饰；调色相同）。
enum SyntheticSnapshotKind { a, b, c }

/// [kind] 的第 [rep] 次（从 0 起），从迁移后的 v2 文档 [doc] 派生。每次曝光多差 0.01，b 的降噪每次各加 1，
/// c 每次多去掉 1 笔：各次的结果和快照自己的中间结果（降噪的区域、覆盖率、补丁）都不按内容命中别的一次
v2.HistorySnapshot syntheticSnapshot(v2.EditDocument doc, SyntheticSnapshotKind kind, int rep) {
  final d = doc.develop;
  var develop = d.copyWith(exposure: d.exposure + 0.01 * rep + (kind == SyntheticSnapshotKind.c ? 0 : -0.5));
  if (kind == SyntheticSnapshotKind.b) develop = develop.copyWith(denoiseLuma: 30.0 + rep, denoiseColor: 20.0 + rep);
  var retouch = doc.retouch;
  var locals = doc.locals;
  if (kind == SyntheticSnapshotKind.c) {
    retouch = _dropLastRetouch(doc.retouch, 10 + rep);
    locals = [
      for (final l in doc.locals)
        l.isPlaceholder
            ? l
            : l.copyWith(
                components: [
                  for (final c in l.components)
                    if (c is v2.BrushComponent && c.strokes.isNotEmpty)
                      c.copyWith(
                        strokes: c.strokes.sublist(0, math.max(0, c.strokes.length - (c.strokes.length + 9) ~/ 10 - rep)),
                      )
                    else
                      c,
                ],
              ),
    ];
  }
  return v2.HistorySnapshot(
    label: 'perf ${kind.name}$rep',
    at: DateTime.utc(2026, 12, 1).add(Duration(minutes: kind.index * 100 + rep)),
    fromRevision: doc.revision,
    develop: develop,
    retouch: retouch,
    locals: locals,
  );
}

/// 修饰层去掉按文档顺序的最后 [k] 笔
v2.RetouchStack _dropLastRetouch(v2.RetouchStack s, int k) {
  final layers = [...s.layers];
  for (var i = layers.length - 1; i >= 0 && k > 0; i--) {
    final l = layers[i];
    if (l.unparsed != null || l.strokes.isEmpty) continue;
    final drop = math.min(k, l.strokes.length);
    layers[i] = l.copyWith(strokes: l.strokes.sublist(0, l.strokes.length - drop));
    k -= drop;
  }
  return v2.RetouchStack(layers: layers, extras: s.extras);
}

/// 快照子文档的代理：快照的调色（去掉锐化）、修饰层、局部调整，套 [doc] 的源图和几何。画笔组件的 id 后面加上
/// [tag]：覆盖率按组件整理时与当前文档的分开（组件的身份不进内容键，与当前相同的笔画仍按内容共用）
v2.EditDocument snapshotSubDocument(v2.EditDocument doc, v2.HistorySnapshot snap, String tag) => v2.EditDocument(
  source: doc.source,
  develop: snap.develop.copyWith(sharpenAmount: 0),
  geometry: doc.geometry,
  retouch: snap.retouch,
  locals: [
    for (final l in snap.locals)
      l.isPlaceholder
          ? l
          : l.copyWith(
              components: [
                for (final c in l.components)
                  if (c is v2.BrushComponent)
                    v2.BrushComponent(
                      id: v2.NodeId('${c.id.value}@$tag'),
                      op: c.op,
                      enabled: c.enabled,
                      opacity: c.opacity,
                      strokes: c.strokes,
                      refine: c.refine,
                    )
                  else
                    c,
              ],
            ),
  ],
);

// ── 文档里真放一个恢复历史画面（迁移之后的 v2 文档上）──

/// 局部调整的蒙版：[cover] = 1 时盖满整幅（一条起止都在画面左边之外的线性渐变，处处为 1）；否则是画面正中一个圆，
/// 不为 0 的面积是整幅的 [cover]（羽化 0.2）
List<v2.MaskComponent> restoreMask(v2.EditDocument doc, double cover, String tag) {
  final w = doc.source.width.toDouble(), h = doc.source.height.toDouble();
  if (cover >= 1) {
    return [v2.LinearGradientComponent(id: v2.NodeId('c_full_$tag'), start: Vec2(-2 * w, 0), end: Vec2(-w, 0))];
  }
  final r = math.sqrt(cover * w * h / math.pi);
  return [
    v2.RadialGradientComponent(id: v2.NodeId('c_circle_$tag'), center: Vec2(w / 2, h / 2), rx: r, ry: r, feather: 0.2),
  ];
}

/// [doc] 的局部调整末尾加一个恢复历史画面，引用快照 [snap]（以 id [snapId] 写进文档的快照表），蒙版见 [restoreMask]
v2.EditDocument withHistoryRestore(v2.EditDocument doc, v2.HistorySnapshot snap, String snapId, {double cover = 1}) {
  final id = v2.NodeId(snapId);
  return doc.copyWith(
    locals: [
      ...doc.locals,
      v2.LocalAdjustment(
        id: v2.NodeId('l_$snapId'),
        components: restoreMask(doc, cover, snapId),
        effect: v2.HistoryRestoreEffect(id),
      ),
    ],
    snapshots: {...doc.snapshots, id: snap},
  );
}

/// 对照：[doc] 的局部调整末尾加一个同样蒙版的参数局部调整（曝光 [exposure]）
v2.EditDocument withExposureLocal(v2.EditDocument doc, double exposure, String tag, {double cover = 1}) => doc.copyWith(
  locals: [
    ...doc.locals,
    v2.LocalAdjustment(
      id: v2.NodeId('l_exp_$tag'),
      components: restoreMask(doc, cover, tag),
      effect: v2.ParamsEffect(v2.LocalParamValues({'exposure': exposure})),
    ),
  ],
);
