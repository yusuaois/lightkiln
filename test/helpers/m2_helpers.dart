// M2（迁移视觉对比，test/render/v2/migration_visual_test.dart）与它的 v1 参考数据记录器共用的
// 图像工具：源图、差值、掩码、IoU、质心、ΔE、修饰窗口、G1 / G2 的量法
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

import 'package:e4pix/core/document/document.dart';

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/brushes/dodge_burn/dodge_burn_model.dart';
import 'package:e4pix/brushes/shared/stamp/stamp_mark.dart';
import 'package:e4pix/brushes/sponge/sponge_model.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart' show CropBox;
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/local_adjustment.dart' as v1m;
import 'package:e4pix/core/models/local_params.dart';

import '../fixtures/sidecar_v1/golden_source.dart';
import 'image_metrics.dart';
import 'm2_reference.dart';
import 'sidecar_v2_helpers.dart';

const m2RetouchIds = {'spot_removal', 'healing', 'spot_heal'};
const m2EffectIds = {'dodge_burn', 'sponge'};

Future<Rgba8> readback(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return Rgba8(bd!.buffer.asUint8List(), image.width, image.height);
}

Rgba8 loadGolden(String name) => _loadPng('$kV1FixtureDir/golden/$name.png');

/// m2_reference 里的 v1 整图变体渲染（不存图片的例外，只有 global_grain 的 uncropped / no_grain，§3.5.18）
Rgba8 loadM2ReferenceImage(String name, String variant) =>
    _loadPng('$kM2ReferenceDir/${name}_${variant}_v1.png');

Rgba8 _loadPng(String path) {
  final g = img.decodePng(File(path).readAsBytesSync())!;
  return Rgba8(g.convert(numChannels: 4).getBytes(order: img.ChannelOrder.rgba), g.width, g.height);
}

/// 确定性的随机噪声纹理（仿制 / 修复的足迹在任何位置都会改变像素）
Future<ui.Image> noiseSource() {
  final px = Uint8List(kGoldenSrcW * kGoldenSrcH * 4);
  var s = 12345;
  for (var i = 0; i < kGoldenSrcW * kGoldenSrcH; i++) {
    for (var c = 0; c < 3; c++) {
      s = (s * 1103515245 + 12345) & 0x7fffffff;
      px[i * 4 + c] = 40 + (s >> 16) % 176;
    }
    px[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kGoldenSrcW, kGoldenSrcH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// 平坦源图，HSL 亮度 0.5、饱和度 0.5（191, 115, 64）：量减淡 / 加深 / 海绵的笔刷足迹用。亮度在
/// 中间调范围的峰值上；减淡 / 加深（exposure 1）、海绵（flow 0.5）在全覆盖时都不会钳位，效果对蒙版线性
Future<ui.Image> flatSource() {
  final px = Uint8List(kGoldenSrcW * kGoldenSrcH * 4);
  for (var i = 0; i < kGoldenSrcW * kGoldenSrcH; i++) {
    px[i * 4] = 191;
    px[i * 4 + 1] = 115;
    px[i * 4 + 2] = 64;
    px[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kGoldenSrcW, kGoldenSrcH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// sRGB 0.5 的中灰平坦源图：减淡 / 加深强度换算的标定点（§3.5.11 决定 2）
Future<ui.Image> graySource() {
  final px = Uint8List(kGoldenSrcW * kGoldenSrcH * 4)..fillRange(0, kGoldenSrcW * kGoldenSrcH * 4, 128);
  for (var i = 0; i < kGoldenSrcW * kGoldenSrcH; i++) {
    px[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kGoldenSrcW, kGoldenSrcH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// [region] 里 [a] 相对 [b] 的感知变化：明度 |ΔL*|，或 [chroma] 时彩度 |ΔC*|；返回平均值和 99% 分位。
/// 「强度」按感知量比：v1 海绵在 HSL 里改饱和度、v2 在线性光里按亮度混合，两边都完全去饱和时
/// RGB 通道差也不同（灰的明度不同），RGB 差不是公平的强度
(double, double) perceptualStats(Rgba8 a, Rgba8 b, List<bool> region, {bool chroma = false}) {
  final v = <double>[];
  for (var i = 0; i < region.length; i++) {
    if (!region[i]) continue;
    final (l1, a1, b1) = srgbToLab(a.px[i * 4], a.px[i * 4 + 1], a.px[i * 4 + 2]);
    final (l0, a0, b0) = srgbToLab(b.px[i * 4], b.px[i * 4 + 1], b.px[i * 4 + 2]);
    v.add(chroma ? (math.sqrt(a1 * a1 + b1 * b1) - math.sqrt(a0 * a0 + b0 * b0)).abs() : (l1 - l0).abs());
  }
  if (v.isEmpty) return (0, 0);
  v.sort();
  return (v.reduce((x, y) => x + y) / v.length, v[((v.length - 1) * 0.99).round()]);
}

/// 两份差值图 [a]、[b] 的作用区域（任一 > 2）里，[of] 的平均值和 99% 分位
(double, int) deltaStats(Uint8List a, Uint8List b, Uint8List of) {
  final v = [
    for (var i = 0; i < of.length; i++)
      if (a[i] > 2 || b[i] > 2) of[i],
  ]..sort();
  if (v.isEmpty) return (0, 0);
  return (v.fold(0, (s, x) => s + x) / v.length, v[((v.length - 1) * 0.99).round()]);
}

/// 逐像素 RGB 最大差
Uint8List maxDelta(Rgba8 a, Rgba8 b) {
  final out = Uint8List(a.w * a.h);
  for (var i = 0; i < out.length; i++) {
    var d = 0;
    for (var c = 0; c < 3; c++) {
      d = math.max(d, (a.px[i * 4 + c] - b.px[i * 4 + c]).abs());
    }
    out[i] = d;
  }
  return out;
}

List<bool> threshold(Uint8List d, int t) => [for (final v in d) v > t];
List<bool> union(List<bool> a, List<bool> b) => [for (var i = 0; i < a.length; i++) a[i] || b[i]];

/// IoU（[valid] 为 false 的像素不参与；去掉 2 px 边框）
double iou(List<bool> a, List<bool> b, int w, int h, {List<bool>? valid}) {
  var inter = 0, uni = 0;
  for (var y = 2; y < h - 2; y++) {
    for (var x = 2; x < w - 2; x++) {
      final i = y * w + x;
      if (valid != null && !valid[i]) continue;
      if (a[i] && b[i]) inter++;
      if (a[i] || b[i]) uni++;
    }
  }
  return uni == 0 ? 1 : inter / uni;
}

/// |a ∩ b| / |a|
double recall(List<bool> a, List<bool> b, {List<bool>? valid}) {
  var inter = 0, n = 0;
  for (var i = 0; i < a.length; i++) {
    if (valid != null && !valid[i]) continue;
    if (!a[i]) continue;
    n++;
    if (b[i]) inter++;
  }
  return n == 0 ? 1 : inter / n;
}

List<bool> dilate(List<bool> m, int w, int h, int r) {
  final out = List<bool>.filled(m.length, false);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (!m[y * w + x]) continue;
      for (var dy = -r; dy <= r; dy++) {
        for (var dx = -r; dx <= r; dx++) {
          final xx = x + dx, yy = y + dy;
          if (xx >= 0 && yy >= 0 && xx < w && yy < h) out[yy * w + xx] = true;
        }
      }
    }
  }
  return out;
}

/// 掩掉 [mask] 之后的 ΔE00 均值（掩掉的像素两边设成相同的颜色）：(全分辨率, 2× 盒式降采样后)。
///
/// 判据用 2× 降采样后的值：旧管线的镜头、透视各一次最近邻、裁剪用 FilterQuality.high（三次卷积），
/// 新管线只做一次双线性（§3.5.10 只允许 none / low），1 px 的网格线和纹理逐像素必然不同；
/// 降采样 2× 去掉亚像素的插值差异，几何错位（≥ 1 px）和颜色错误仍然会被发现
(double, double) deltaEOutside(Rgba8 a, Rgba8 b, List<bool>? mask) {
  var bb = b;
  if (mask != null) {
    final pb = Uint8List.fromList(b.px);
    for (var i = 0; i < mask.length; i++) {
      if (!mask[i]) continue;
      for (var c = 0; c < 4; c++) {
        pb[i * 4 + c] = a.px[i * 4 + c];
      }
    }
    bb = Rgba8(pb, b.w, b.h);
  }
  return (deltaE00Stats(a, bb).mean, deltaE00Stats(boxDownsample(a, 2), boxDownsample(bb, 2), border: 1).mean);
}

/// G2：改动过的像素上「斜向」的亮度梯度能量 4·gx²·gy² / |g|²（= |g|²·sin²2θ）的均值。
/// 背景只有水平 / 竖直的网格线（能量为 0），v1 污点修复的放射状条纹每 22.5° 一条
double diagonalEnergy(Rgba8 im, List<bool> changed, ui.Rect rect) {
  var sum = 0.0, n = 0;
  for (var y = math.max(1, rect.top.ceil()); y < math.min(im.h - 1, rect.bottom.floor()); y++) {
    for (var x = math.max(1, rect.left.ceil()); x < math.min(im.w - 1, rect.right.floor()); x++) {
      if (!changed[y * im.w + x]) continue;
      final gx = luma(im, x + 1.5, y + 0.5) - luma(im, x - 0.5, y + 0.5);
      final gy = luma(im, x + 0.5, y + 1.5) - luma(im, x + 0.5, y - 0.5);
      final g2 = gx * gx + gy * gy;
      if (g2 > 0) sum += 4 * gx * gx * gy * gy / g2;
      n++;
    }
  }
  return n == 0 ? 0 : sum / n;
}

double luma(Rgba8 im, double x, double y) {
  // 双线性
  final x0 = (x - 0.5).floor().clamp(0, im.w - 2), y0 = (y - 0.5).floor().clamp(0, im.h - 2);
  final fx = (x - 0.5 - x0).clamp(0.0, 1.0), fy = (y - 0.5 - y0).clamp(0.0, 1.0);
  double l(int xx, int yy) {
    final o = (yy * im.w + xx) * 4;
    return 0.2126 * im.px[o] + 0.7152 * im.px[o + 1] + 0.0722 * im.px[o + 2];
  }

  final top = l(x0, y0) * (1 - fx) + l(x0 + 1, y0) * fx;
  final bot = l(x0, y0 + 1) * (1 - fx) + l(x0 + 1, y0 + 1) * fx;
  return top * (1 - fy) + bot * fy;
}

/// 每一笔修饰在输出里的窗口（C 外包 → 输出外包，外扩 [pad] px）和工具
List<(ui.Rect, RetouchStroke)> retouchWindows(EditDocument doc, {double pad = 3}) {
  final chain = doc.chain;
  final out = chain.outputSize;
  final outRect = ui.Rect.fromLTWH(0, 0, out.width.toDouble(), out.height.toDouble());
  return [
    for (final l in doc.retouch.layers)
      for (final s in l.strokes)
        if (s is RetouchStroke && s.stroke.bounds != null)
          if (chain.outputBoundsOf(s.stroke.bounds!, pad: pad) case final r?)
            if (r.overlaps(outRect)) (r.intersect(outRect), s),
  ];
}

({double x, double y, int n}) centroid(List<bool> m, int w, ui.Rect r) {
  var sx = 0.0, sy = 0.0, n = 0;
  for (var y = r.top.floor(); y < r.bottom.ceil(); y++) {
    for (var x = r.left.floor(); x < r.right.ceil(); x++) {
      if (m[y * w + x]) {
        sx += x;
        sy += y;
        n++;
      }
    }
  }
  return n == 0 ? (x: 0, y: 0, n: 0) : (x: sx / n, y: sy / n, n: n);
}

/// 仿制一笔的覆盖率在 [win] 里还原：c = ⟨A − T, S − T⟩ / |S − T|²（RGB，0..255）。[a] 画了这一笔，
/// [s] 足迹里全部换成源，[t] 没有这一笔。|S − T| < 40 的像素不可靠（valid = false）；窗口外都是 false
({List<bool> inside, List<bool> valid}) stampCoverage(Rgba8 a, Rgba8 s, Rgba8 t, ui.Rect win) {
  final n = a.w * a.h;
  final inside = List<bool>.filled(n, false), valid = List<bool>.filled(n, false);
  for (var y = math.max(0, win.top.floor()); y < math.min(a.h, win.bottom.ceil()); y++) {
    for (var x = math.max(0, win.left.floor()); x < math.min(a.w, win.right.ceil()); x++) {
      final i = y * a.w + x;
      var dot = 0.0, n2 = 0.0;
      for (var c = 0; c < 3; c++) {
        final d = (s.px[i * 4 + c] - t.px[i * 4 + c]).toDouble();
        dot += (a.px[i * 4 + c] - t.px[i * 4 + c]) * d;
        n2 += d * d;
      }
      if (n2 < 40 * 40) continue;
      valid[i] = true;
      inside[i] = dot / n2 > 0.5;
    }
  }
  return (inside: inside, valid: valid);
}

/// 笔画在输出里的外包：每个点前向映射，半径按该点的局部缩放；有点没有像时为 null
ui.Rect? outputFootprint(EditDocument doc, Stroke s) {
  final chain = doc.chain;
  ui.Rect? r;
  for (final c in s.points.points) {
    final o = chain.toOutput(c);
    final sim = chain.similarityAt(c);
    if (o == null || sim == null) return null;
    final b = ui.Rect.fromCircle(center: ui.Offset(o.x, o.y), radius: s.radius * sim.scale);
    r = r == null ? b : r.expandToInclude(b);
  }
  return r;
}

/// G1：修复区域里改动过的像素，在 (a*, b*) 平面上离周围一圈出现过的颜色的距离，95% 分位
double falseColor(Rgba8 im, List<bool> changed, ui.Rect rect) {
  final ring = <(double, double)>{};
  final big = rect.inflate(6);
  final inside = <(double, double)>[];
  for (var y = math.max(0, big.top.ceil()); y < math.min(im.h, big.bottom.floor()); y++) {
    for (var x = math.max(0, big.left.ceil()); x < math.min(im.w, big.right.floor()); x++) {
      final o = (y * im.w + x) * 4;
      final (_, a, b) = srgbToLab(im.px[o], im.px[o + 1], im.px[o + 2]);
      final inRect = rect.contains(ui.Offset(x + 0.5, y + 0.5));
      if (!inRect) {
        ring.add((a.roundToDouble(), b.roundToDouble()));
      } else if (changed[y * im.w + x]) {
        inside.add((a, b));
      }
    }
  }
  if (inside.isEmpty || ring.isEmpty) return 0;
  final ds = [
    for (final (a, b) in inside)
      ring.fold(double.infinity, (m, r) => math.min(m, math.sqrt(math.pow(a - r.$1, 2) + math.pow(b - r.$2, 2)))),
  ]..sort();
  return ds[((ds.length - 1) * 0.95).round()];
}

// ── M2 的选取规则（M2 和参考数据记录器必须一致）──

/// v1 一笔 = 同一支画笔里 createdAt 相同的连续 marks；多支画笔按 (createdAt, 注册顺序, 位置) 排序
/// （与迁移、与 v1 PixelBrushNode 相同）。v2 修饰层里的笔画是同一个顺序
List<(String, List<StampMark>)> m2V1RetouchStrokes(AdjustmentParams v1) {
  final strokes = <(DateTime, int, int, String, List<StampMark>)>[];
  const order = ['spot_removal', 'healing', 'spot_heal', 'history_brush'];
  for (var b = 0; b < order.length; b++) {
    final marks = v1.brushMarks[order[b]] ?? const <StampMark>[];
    var start = 0;
    for (var i = 1; i <= marks.length; i++) {
      if (i == marks.length || marks[i].createdAt != marks[start].createdAt) {
        strokes.add((marks[start].createdAt, b, start, order[b], marks.sublist(start, i)));
        start = i;
      }
    }
  }
  strokes.sort((a, b) {
    final t = a.$1.compareTo(b.$1);
    if (t != 0) return t;
    return a.$2 != b.$2 ? a.$2.compareTo(b.$2) : a.$3.compareTo(b.$3);
  });
  return [for (final s in strokes) (s.$4, s.$5)];
}

List<(RetouchLayer, RetouchStroke)> m2V2RetouchStrokes(EditDocument doc) => [
  for (final l in doc.retouch.layers)
    for (final s in l.strokes)
      if (s is RetouchStroke) (l, s),
];

/// 修饰笔画量足迹的两种几何：原样；整笔被裁剪框切掉时两边都去掉裁剪框（保留方向 / 拉直 / 镜头 /
/// 透视）。像素画笔、减淡等局部调整都去掉
List<(AdjustmentParams, EditDocument)> m2RetouchViews(AdjustmentParams v1, EditDocument doc) {
  final bare1 = v1.copyWith(brushMarks: const {});
  final bare2 = doc.copyWith(
    retouch: RetouchStack.empty,
    locals: [
      for (final l in doc.locals)
        if (l.presetId == null) l,
    ],
  );
  return [
    (bare1, bare2),
    (
      bare1.copyWith(crop: bare1.crop.copyWith(x: 0, y: 0, width: 1, height: 1)),
      bare2.copyWith(geometry: bare2.geometry.copyWith(crop: CropBox.full)),
    ),
  ];
}

/// 一笔修饰在哪种几何里量：足迹完整落在输出画面里的第一种（足迹按文档数据算：笔画的点和半径前向
/// 映射到输出）。伸出画面的笔画露出的是一条细片，它的质心对边缘的亚像素位置极其敏感，所以换到去掉
/// 裁剪框的几何里量。返回 (view, 足迹)；落在输出画面外为 outside；两种都伸出（到了源图外）为 clipped
({int? view, ui.Rect? footprint, bool outside}) m2StrokeView(
  List<(AdjustmentParams, EditDocument)> views,
  Stroke stroke,
) {
  for (var v = 0; v < views.length; v++) {
    final d = views[v].$2;
    final size = d.chain.outputSize;
    final r = outputFootprint(d, stroke);
    if (r == null) continue;
    if (v == 0 && !r.overlaps(ui.Rect.fromLTWH(0, 0, size.width * 1.0, size.height * 1.0))) {
      return (view: null, footprint: null, outside: true);
    }
    if (r.left >= 0 && r.top >= 0 && r.right <= size.width && r.bottom <= size.height) {
      return (view: v, footprint: r, outside: false);
    }
  }
  return (view: null, footprint: null, outside: false);
}

/// 仿制 / 修复的足迹按仿制渲染（每个像素被改动的权重与仿制相同）
List<StampMark> m2AsClone(List<StampMark> ms, {double scale = 1, double? hardness}) => [
  for (final m in ms)
    SpotMark(
      source: m.source,
      target: m.target,
      createdAt: m.createdAt,
      radius: m.radius * scale,
      hardness: hardness ?? m.hardness,
    ),
];

/// 量减淡 / 加深 / 海绵时只留几何（显影参数中性）
AdjustmentParams m2Geom1(AdjustmentParams v1) =>
    AdjustmentParams(crop: v1.crop, lensCorrection: v1.lensCorrection, perspective: v1.perspective);

/// v1 的减淡 / 加深 / 海绵按 (模式, 范围, 强度) 分组（迁移把一组合成一个局部调整），保持出现顺序
List<(String, List<StampMark>)> m2EffectGroups(AdjustmentParams v1) {
  final groups = <String, (String, List<StampMark>)>{};
  for (final id in m2EffectIds) {
    for (final m in v1.brushMarks[id] ?? const <StampMark>[]) {
      final key = switch (m) {
        final DodgeBurnMark d => '$id|${d.mode}|${d.range}|${d.exposure}',
        final SpongeMark s => '$id|${s.mode}|${s.flow}',
        _ => '$id|?',
      };
      (groups[key] ??= (id, <StampMark>[])).$2.add(m);
    }
  }
  return groups.values.toList();
}

/// 量足迹时一组的强度换成固定值（exposure 1、中间调；flow 0.5）
StampMark m2NormalizedEffect(StampMark m) => switch (m) {
  final DodgeBurnMark d => d.copyWith(exposure: 1.0, range: DodgeBurnRange.midtones),
  final SpongeMark s => s.copyWith(flow: 0.5),
  _ => m,
};

/// 全覆盖：同参数的一个大硬笔尖（半径上限 0.5 个源图宽），取输出中心处的差值
StampMark m2FullEffectMark(StampMark first) => switch (first) {
  final DodgeBurnMark d => d.copyWith(target: const ui.Offset(0.5, 0.5), radius: 0.5, hardness: 1.0),
  final SpongeMark s => s.copyWith(target: const ui.Offset(0.5, 0.5), radius: 0.5, hardness: 1.0),
  final m => m,
};

/// 参与局部覆盖比较的 v1 局部调整：启用且参数不中性
List<v1m.LocalAdjustment> m2V1Locals(AdjustmentParams v1) =>
    v1.locals.where((l) => l.enabled && !l.params.isNeutral).toList();

/// 局部覆盖比较时 v1 的局部调整一律换成 exposure +3
const m2LocalPlus3 = LocalParams(exposure: 3);

/// 去掉 [ids] 这几支画笔的 marks
AdjustmentParams withoutMarks(AdjustmentParams v1, Set<String> ids) => v1.copyWith(
  brushMarks: {
    for (final e in v1.brushMarks.entries)
      if (!ids.contains(e.key)) e.key: e.value,
  },
);
