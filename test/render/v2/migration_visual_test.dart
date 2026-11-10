// M2：迁移视觉对比（§3.2.9 ④、§3.2.6 5b 验收）
//
// 28 个 v1 fixtures（test/fixtures/sidecar_v1/）迁移成 v2 文档，用新管线（DocRenderExecutor，viewport，
// 输出 LOD 0）渲染，对比 S8 用旧渲染器生成的黄金样本。判据按内容分类：
//
// - 全局与几何：编辑区域（下面几类改动过的像素，膨胀 3 px）之外 ΔE00 均值 ≤ 0.5。
// - 局部画笔、渐变、SAM 栅格：把 v1 的局部调整换成 exposure +3，与去掉它们的结果做差得到 Δ，
//   再除以「同一个局部调整全覆盖时的 Δ」还原出覆盖率 c（Δ 太小、高光被钳住的像素不参与），
//   {c > 0.5} 的 IoU ≥ 0.98。直接对 Δ 取固定阈值是病态的：低不透明度的软笔画在亮处的 Δ 只有几十，
//   阈值落在剖面平坦的地方，±1 的差就让边界移动好几个像素。
// - 仿制、修复、污点修复：「dab 质心」按笔画的落点（足迹）比，与内容无关：源图换成随机噪声纹理，
//   每一笔单独渲染（v1 一笔 = createdAt 相同的连续 marks），比较改动过的像素的质心，误差 ≤ 1 px。
//   被裁剪框切掉的笔画在去掉裁剪框的几何里量（露出的细片的质心是病态的）。
// - 减淡 / 加深 / 海绵（迁移成局部调整，D4 封顶）：「预期变化」。作用区域 = 笔刷足迹：v1 的每一组
//   （同一种模式 / 范围 / 强度）与重叠最多的 v2 预设局部调整配对，比覆盖率 {c > 0.5} 的 IoU ≥ 0.9
//   （v1 的覆盖率在平坦源图上由线性的效果还原，v2 读只含画笔组件的 maskView，见用例里的说明）；
//   强度在迁移换算的标定点上（减淡 / 加深：sRGB 0.5 中灰；海绵：饱和度 0.5）按感知量（|ΔL*| / |ΔC*|）的
//   峰值不超过 v1。
//
// 预期不同（S8 记下的旧渲染器缺陷，新管线不复现，§3.5.10「对 5a」第 2 条）：
// - G1 修复画笔的红 / 青伪色：修复区域里每个改动过的像素，在 Lab 的 (a*, b*) 平面上离「周围一圈
//   出现过的颜色」的距离，95% 分位 ≤ 15（§3.5.16）。原判据 ≤ 12 是按 5b 的「颜色只来自目标周围」
//   定的；现在修复按 PS 式把源的纹理（含颜色）带过来，本来就会出现周围没有的颜色，只是色度偏差
//   限幅到 k = 0.03（heal.frag）。旧渲染器的整块伪色 35.2 仍然远超这个判据（见最后一个用例）；
// - G2 污点修复的放射状条纹：单击的污点，在半径 0.6r 的圆上数暗的局部极小（比中位数暗 8 以上），
//   不超过 4 个（网格交叉处最多 4 条线穿过）；
// - pixel_history_no_snapshot：v1 与 v2 都不生效（快照缺失），按全局判据比较。
// 两个判据对黄金样本本身都不成立（最后一个用例），说明它们确实能发现这两种缺陷。
//
// 另外两项行为变化也按预期不同处理：
// - autoMask：v2 的 EdgeRefine 在阶段 7，5b 渲染时不收边。v1 的收边主要是去掉覆盖（导向滤波在边缘处
//   也会外扩一点），所以要求 v1 的覆盖区域绝大部分在 v2 里（召回 ≥ 0.95），不要求 IoU；
// - 颗粒：不裁剪时两边的噪声在同一组 L0 坐标上生成，按全局判据比较（算法相同）；裁剪后噪声场挪到
//   输出 L0 全局坐标上（§3.1.6），逐像素不可比：关掉颗粒后按全局判据比较，颗粒强度（高通标准差）
//   比值在 [0.9, 1.35]（旧管线的裁剪 pass 用三次卷积，把颗粒柔化了约 20%，新管线没有这一步）。
//
// 设置环境变量 E4PIX_M2_ONLY=<名字,名字> 时只跑这几个 fixture；E4PIX_M2_OUT=<目录> 时，用调试工具（pipeline_diff.dart）把每个 fixture 的
// 「旧管线 | 新管线 | 差异 ×4」写成 PNG，供人工查看。

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:e4pix/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:e4pix/brushes/dodge_burn/dodge_burn_model.dart';
import 'package:e4pix/brushes/shared/stamp/stamp_mark.dart';
import 'package:e4pix/brushes/sponge/sponge_model.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart' show CropBox, OrientGeometry;
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/grain_params.dart';
import 'package:e4pix/core/models/local_params.dart';
import 'package:e4pix/core/registry/registry.dart' show BrushToolPreset;
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/pipeline_diff.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/state/params/history_panel_state.dart';

import '../../fixtures/sidecar_v1/golden_source.dart';
import '../../helpers/image_metrics.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/sidecar_v2_helpers.dart';

const _retouchIds = {'spot_removal', 'healing', 'spot_heal'};
const _effectIds = {'dodge_burn', 'sponge'};

Future<Rgba8> readback(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return Rgba8(bd!.buffer.asUint8List(), image.width, image.height);
}

Rgba8 loadGolden(String name) {
  final g = img.decodePng(File('$kV1FixtureDir/golden/$name.png').readAsBytesSync())!;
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


/// G1 伪色判据（95% 分位，Lab (a*, b*) 距离）。12 → 15：§3.5.16，PS 式修复本来就会带入源的颜色
const double _g1Limit = 15;

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  late ui.Image noise;
  late ui.Image flat;
  late ui.Image gray;
  final outDir = Platform.environment['E4PIX_M2_OUT'];

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    source = await goldenSourceImage();
    noise = await noiseSource();
    flat = await flatSource();
    gray = await graySource();
    // v1 不保存历史画笔的快照：重新打开后 history_brush 的 marks 不生效
    historyBrushSnapshot.value = null;
  });

  tearDownAll(() {
    source.dispose();
    noise.dispose();
    flat.dispose();
    gray.dispose();
  });

  Future<Rgba8> renderV1(AdjustmentParams params, {ui.Image? src}) async {
    final r = await renderAt(shaders, src ?? source, params, width: kGoldenSrcW, height: kGoldenSrcH);
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  Future<Rgba8> renderV2(EditDocument doc, {ui.Image? src}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(src ?? source, kFixtureSource),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  AdjustmentParams withoutMarks(AdjustmentParams v1, Set<String> ids) => v1.copyWith(
    brushMarks: {
      for (final e in v1.brushMarks.entries)
        if (!ids.contains(e.key)) e.key: e.value,
    },
  );

  // E4PIX_M2_ONLY=<名字,名字>：只跑这几个 fixture（Windows 上 flutter.bat 经 cmd 转发，--name 的正则不能用 |）
  final only = Platform.environment['E4PIX_M2_ONLY']?.split(',').toSet();
  for (final name in v1FixtureNames()) {
    if (only != null && !only.contains(name)) continue;
    test(name, () async {
      final v1 = (await SidecarService.read(p.join(kV1FixtureDir, name)))!.params;
      final doc = migrateFixtureModel(name).document;
      final golden = loadGolden(name);
      final mine = await renderV2(doc);
      expect((mine.w, mine.h), (golden.w, golden.h), reason: '输出尺寸');
      final failures = <String>[];
      void check(Object? actual, Matcher m, {required String reason}) {
        if (!m.matches(actual, {})) failures.add(reason);
      }

      final w = golden.w, h = golden.h;
      final report = <String>[];
      List<bool>? edited;
      void addEdited(List<bool> m) => edited = edited == null ? m : union(edited!, m);

      // ── 局部画笔、渐变、SAM：还原覆盖率后 {c > 0.5} 的 IoU ──
      final v1Locals = v1.locals.where((l) => l.enabled && !l.params.isNeutral).toList();
      final v2Locals = [
        for (final l in doc.locals)
          if (!l.isPlaceholder && l.presetId == null) l,
      ];
      if (v1Locals.isNotEmpty) {
        // 只看局部调整：两边都去掉像素画笔（修复、减淡等的算法本来就不同，会改变 Δ 的分母）
        const plus3 = LocalParams(exposure: 3);
        final plus3v2 = ParamsEffect(LocalParamValues(const {'exposure': 3.0}));
        final v1Bare = v1.copyWith(brushMarks: const {});
        final docBare = doc.copyWith(retouch: RetouchStack.empty, locals: v2Locals);
        final a1 = await renderV1(
          v1Bare.copyWith(locals: [for (final l in v1.locals) v1Locals.contains(l) ? l.copyWith(params: plus3) : l]),
        );
        final b1 = await renderV1(v1Bare.copyWith(locals: const []));
        final a2 = await renderV2(docBare.copyWith(locals: [for (final l in v2Locals) l.copyWith(effect: plus3v2)]));
        final b2 = await renderV2(docBare.copyWith(locals: const []));
        // 全覆盖：一个半径很大的硬笔画
        final full = await renderV2(
          docBare.copyWith(
            locals: [
              LocalAdjustment(
                id: const NodeId('l_full'),
                effect: plus3v2,
                components: [
                  BrushComponent(
                    id: const NodeId('c_full'),
                    strokes: [
                      Stroke(
                        id: const NodeId('s_full'),
                        radius: 1e5,
                        hardness: 1,
                        points: StrokePoints.fromVecs(const [Vec2(600, 400)]),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        );
        final d1 = maxDelta(a1, b1), d2 = maxDelta(a2, b2), df = maxDelta(full, b2);
        // 还原覆盖率要求两边的底图相同：重采样不同的细线、纹理（底图差 > 6）不参与
        final db = maxDelta(b1, b2);
        final valid = [for (var i = 0; i < df.length; i++) df[i] >= 24 && db[i] <= 6];
        final m1 = [for (var i = 0; i < d1.length; i++) valid[i] && d1[i] > 0.5 * df[i]];
        final m2 = [for (var i = 0; i < d2.length; i++) valid[i] && d2[i] > 0.5 * df[i]];
        if (name.contains('automask')) {
          final r = recall(m1, m2, valid: valid);
          report.add('局部覆盖（autoMask，EdgeRefine 在阶段 7：预期变化）：v1 覆盖区域在 v2 里的比例 ${r.toStringAsFixed(4)}');
          check(r, greaterThanOrEqualTo(0.95), reason: '$name：召回 $r');
        } else {
          final u = iou(m1, m2, w, h, valid: valid);
          report.add('局部覆盖图 IoU ${u.toStringAsFixed(4)}');
          check(u, greaterThanOrEqualTo(0.98), reason: '$name：局部覆盖图 IoU $u');
        }
        addEdited(dilate(union(threshold(d1, 2), threshold(d2, 2)), w, h, 3));
      }

      // ── 仿制、修复、污点修复：噪声源图上的逐笔足迹质心；G1 ──
      final hasRetouch = _retouchIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasRetouch) {
        // 逐笔：v1 一笔 = 同一支画笔里 createdAt 相同的连续 marks，多支画笔按 (createdAt, 注册顺序,
        // 位置) 排序（与迁移、与 v1 PixelBrushNode 相同）；v2 修饰层里的笔画是同一个顺序。
        // 每一笔单独渲染（其余像素画笔、减淡等局部调整都去掉），在噪声源图上取足迹
        final v1Strokes = <(DateTime, int, int, String, List<StampMark>)>[];
        const order = ['spot_removal', 'healing', 'spot_heal', 'history_brush'];
        for (var b = 0; b < order.length; b++) {
          final marks = v1.brushMarks[order[b]] ?? const <StampMark>[];
          var start = 0;
          for (var i = 1; i <= marks.length; i++) {
            if (i == marks.length || marks[i].createdAt != marks[start].createdAt) {
              v1Strokes.add((marks[start].createdAt, b, start, order[b], marks.sublist(start, i)));
              start = i;
            }
          }
        }
        v1Strokes.sort((a, b) {
          final t = a.$1.compareTo(b.$1);
          if (t != 0) return t;
          return a.$2 != b.$2 ? a.$2.compareTo(b.$2) : a.$3.compareTo(b.$3);
        });
        final v2Strokes = [
          for (final l in doc.retouch.layers)
            for (final s in l.strokes)
              if (s is RetouchStroke) (l, s),
        ];
        check(
          v2Strokes.length,
          equals(v1Strokes.length),
          reason: '$name：笔画数 v1 ${v1Strokes.length} / v2 ${v2Strokes.length}',
        );
        final bare1 = v1.copyWith(brushMarks: const {});
        final bare2 = doc.copyWith(
          retouch: RetouchStack.empty,
          locals: [
            for (final l in doc.locals)
              if (l.presetId == null) l,
          ],
        );
        // 两种几何下量：原样；整笔被裁剪框切掉时，两边都去掉裁剪框（保留方向 / 拉直 / 镜头 / 透视）再量
        final views = [
          (bare1, bare2),
          (
            bare1.copyWith(crop: bare1.crop.copyWith(x: 0, y: 0, width: 1, height: 1)),
            bare2.copyWith(geometry: bare2.geometry.copyWith(crop: CropBox.full)),
          ),
        ];
        final offs = <int, (Rgba8, Rgba8)>{};
        var worst = 0.0, checked = 0, uncropped = 0, clipped = 0;
        var worstTool = '';
        var worstIou = 1.0, minArea = double.infinity, maxArea = 0.0;
        var worstIouInfo = '';
        for (var i = 0; i < math.min(v1Strokes.length, v2Strokes.length); i++) {
          final (_, _, _, id, marks) = v1Strokes[i];
          final (layer, s) = v2Strokes[i];
          if (id == 'history_brush') continue; // 快照缺失，两边都不生效
          // 足迹按文档数据算（笔画的点和半径前向映射到输出）。伸出画面的笔画露出的是一条细片，它的
          // 质心对边缘的亚像素位置极其敏感（everything 带 7.5° 拉直，切线竖直方向差 0.3 px，细片就沿
          // 边缘移 2.3 px），所以换到去掉裁剪框的几何里量；仍然伸出（到了源图外）才不比。质心只在
          // 足迹外包附近算，v1 在画面边缘零星的差异像素不混进来
          int? view;
          ui.Rect? fp;
          var outside = false;
          for (var v = 0; v < views.length && view == null; v++) {
            final d = views[v].$2;
            final size = d.chain.outputSize;
            final r = outputFootprint(d, s.stroke);
            if (r == null) continue;
            if (v == 0 && !r.overlaps(ui.Rect.fromLTWH(0, 0, size.width * 1.0, size.height * 1.0))) {
              outside = true; // 落在输出画面外的笔画
              break;
            }
            if (r.left >= 0 && r.top >= 0 && r.right <= size.width && r.bottom <= size.height) {
              (view, fp) = (v, r);
            }
          }
          if (outside) continue;
          if (view == null) {
            clipped++;
            continue;
          }
          final (v1Doc, v2Doc) = views[view];
          final (off1, off2) = offs[view] ??= (await renderV1(v1Doc, src: noise), await renderV2(v2Doc, src: noise));
          final a1 = await renderV1(v1Doc.copyWith(brushMarks: {id: marks}), src: noise);
          final a2 = await renderV2(
            v2Doc.copyWith(
              retouch: RetouchStack(
                layers: [
                  layer.copyWith(strokes: [s]),
                ],
              ),
            ),
            src: noise,
          );
          expect((a1.w, a1.h), (a2.w, a2.h), reason: '$name：去掉裁剪框后的输出尺寸');
          final win = fp!.inflate(4).intersect(ui.Rect.fromLTWH(0, 0, a1.w * 1.0, a1.h * 1.0));
          final c1 = centroid(threshold(maxDelta(a1, off1), 8), a1.w, win);
          final c2 = centroid(threshold(maxDelta(a2, off2), 8), a1.w, win);
          checked++;
          if (view > 0) uncropped++;
          final e = math.sqrt(math.pow(c1.x - c2.x, 2) + math.pow(c1.y - c2.y, 2));
          if (e > worst) {
            worst = e;
            worstTool =
                '${s.toolId} n=${c1.n}/${c2.n}，v1 (${c1.x.toStringAsFixed(1)}, ${c1.y.toStringAsFixed(1)}) / v2 (${c2.x.toStringAsFixed(1)}, ${c2.y.toStringAsFixed(1)})';
          }

          // 宽度（§3.5.13 第 5 条）：仿制 / 修复的足迹覆盖率 {c > 0.5} 的 IoU 和面积比。两边都按仿制
          // 渲染：修复的颜色来源不同，但每个像素被改动的权重（v1 逐 mark 累积的 1 − ∏(1 − gᵢ)、v2 光栅化的
          // 覆盖率）与仿制相同。噪声源图上 c = ⟨A − T, S − T⟩ / |S − T|²：T 不画这一笔，A 按仿制画这一笔，
          // S 是同一笔半径 ×2、硬边时的结果（足迹里每个像素都换成了源）；|S − T| 太小的像素不参与
          if (id == 'spot_removal' || id == 'healing') {
            List<StampMark> asClone(List<StampMark> ms, {double scale = 1, double? hardness}) => [
              for (final m in ms)
                SpotMark(
                  source: m.source,
                  target: m.target,
                  createdAt: m.createdAt,
                  radius: m.radius * scale,
                  hardness: hardness ?? m.hardness,
                ),
            ];
            Future<Rgba8> v2Clone(Stroke st) => renderV2(
              v2Doc.copyWith(
                retouch: RetouchStack(
                  layers: [
                    layer.copyWith(
                      strokes: [RetouchStroke(stroke: st, toolId: 'clone', toolVersion: 1, data: s.data)],
                    ),
                  ],
                ),
              ),
              src: noise,
            );
            final cov1 = stampCoverage(
              await renderV1(v1Doc.copyWith(brushMarks: {'spot_removal': asClone(marks)}), src: noise),
              await renderV1(
                v1Doc.copyWith(brushMarks: {'spot_removal': asClone(marks, scale: 2, hardness: 1)}),
                src: noise,
              ),
              off1,
              win,
            );
            final cov2 = stampCoverage(
              await v2Clone(s.stroke),
              await v2Clone(s.stroke.copyWith(radius: s.stroke.radius * 2, hardness: 1)),
              off2,
              win,
            );
            final valid = [for (var k = 0; k < cov1.valid.length; k++) cov1.valid[k] && cov2.valid[k]];
            final u = iou(cov1.inside, cov2.inside, a1.w, a1.h, valid: valid);
            var n1 = 0, n2 = 0;
            for (var k = 0; k < valid.length; k++) {
              if (!valid[k]) continue;
              if (cov1.inside[k]) n1++;
              if (cov2.inside[k]) n2++;
            }
            final area = n1 == 0 ? 0.0 : n2 / n1;
            if (u < worstIou) {
              worstIou = u;
              worstIouInfo = '${s.toolId}，面积比 v2 / v1 ${area.toStringAsFixed(3)}';
            }
            minArea = math.min(minArea, area);
            maxArea = math.max(maxArea, area);
          }
        }
        report.add(
          '修饰：$checked 笔，足迹质心最大误差 ${worst.toStringAsFixed(2)} px（$worstTool）'
          '${uncropped > 0 ? '；其中 $uncropped 笔被裁剪框切掉，去掉裁剪框后量' : ''}'
          '${clipped > 0 ? '；$clipped 笔伸出源图，不比' : ''}',
        );
        check(checked, greaterThan(0), reason: '$name：没有可比较的修饰笔画');
        check(worst, lessThanOrEqualTo(1.0), reason: '$name：修饰质心误差 $worst px');
        if (maxArea > 0) {
          report.add(
            '仿制 / 修复足迹 {c > 0.5} IoU（最小）${worstIou.toStringAsFixed(3)}（$worstIouInfo），'
            '面积比 ${minArea.toStringAsFixed(3)}–${maxArea.toStringAsFixed(3)}',
          );
          check(worstIou, greaterThanOrEqualTo(0.9), reason: '$name：仿制 / 修复足迹 IoU $worstIou');
          check(minArea, greaterThanOrEqualTo(0.9), reason: '$name：仿制 / 修复足迹面积比 $minArea');
          check(maxArea, lessThanOrEqualTo(1.1), reason: '$name：仿制 / 修复足迹面积比 $maxArea');
        }

        // G1：在真实内容上看修复区域的颜色
        final r2 = await renderV2(doc.copyWith(retouch: RetouchStack.empty));
        final changed = threshold(maxDelta(mine, r2), 6);
        var worstFc = 0.0;
        for (final (rect, s) in retouchWindows(doc)) {
          if (s.toolId != 'heal') continue;
          worstFc = math.max(worstFc, falseColor(mine, changed, rect));
        }
        if (worstFc > 0) report.add('修复区域的颜色离周围最远（95% 分位）${worstFc.toStringAsFixed(1)}');
        check(worstFc, lessThanOrEqualTo(_g1Limit), reason: '$name：G1 伪色 $worstFc');
        final r1 = await renderV1(withoutMarks(v1, _retouchIds));
        addEdited(dilate(union(threshold(maxDelta(golden, r1), 2), threshold(maxDelta(mine, r2), 2)), w, h, 3));
      }

      // ── 减淡 / 加深 / 海绵：预期变化 ──
      final hasEffect = _effectIds.any((id) => (v1.brushMarks[id] ?? const []).isNotEmpty);
      if (hasEffect) {
        // 作用区域 = 笔刷足迹，只由落点、半径、硬度决定，与强度、内容无关，直接比覆盖率：
        // - v1：蒙版只用 target / radius / hardness 光栅化（dodge_burn_layer / sponge_layer），强度只进
        //   shader，且效果对蒙版线性（减淡 / 加深 s = 蒙版 × exposure × 范围 × 0.7，screen / multiply；
        //   海绵 ΔS = flow × 蒙版）。量足迹时把一组的强度换成固定值（exposure 1、中间调；flow 0.5），
        //   在不会钳位的平坦源图上渲染，覆盖率 = 差值 ÷ 同参数全覆盖时的差值；
        // - v2：预设局部调整只留画笔组件，读 maskView 的覆盖率。
        // 显影参数一律中性（只留几何），免得色调曲线把线性关系弄弯。v1 的一组 = 同一种 (模式, 范围,
        // 强度) 的 marks（迁移把它们合成一个局部调整），与重叠最多的 v2 预设局部调整配对，比
        // {c > 0.5} 的 IoU。以前按效果差值的相对阈值比，量到的是两边强度传递函数的差别（v1 对蒙版
        // 线性，v2 是按 D4 封顶的曝光 EV），不是位置
        final geom1 = AdjustmentParams(crop: v1.crop, lensCorrection: v1.lensCorrection, perspective: v1.perspective);
        final geom2 = EditDocument(source: doc.source, geometry: doc.geometry);
        final off1 = await renderV1(geom1, src: flat);
        final groups = <String, (String, List<StampMark>)>{};
        for (final id in _effectIds) {
          for (final m in v1.brushMarks[id] ?? const <StampMark>[]) {
            final key = switch (m) {
              final DodgeBurnMark d => '$id|${d.mode}|${d.range}|${d.exposure}',
              final SpongeMark s => '$id|${s.mode}|${s.flow}',
              _ => '$id|?',
            };
            (groups[key] ??= (id, <StampMark>[])).$2.add(m);
          }
        }
        StampMark normalized(StampMark m) => switch (m) {
          final DodgeBurnMark d => d.copyWith(exposure: 1.0, range: DodgeBurnRange.midtones),
          final SpongeMark s => s.copyWith(flow: 0.5),
          _ => m,
        };
        final v2Masks = <List<bool>>[];
        for (final l in doc.locals.where((l) => l.presetId != null)) {
          final brushOnly = l.copyWith(
            components: [
              for (final c in l.components)
                if (c is BrushComponent) c,
            ],
          );
          final r = await DocRenderExecutor(shaders).render(
            DocRenderRequest(
              document: geom2.copyWith(locals: [brushOnly]),
              purpose: DocPurpose.maskView,
              source: CanonicalSource(flat, kFixtureSource),
              outputLod: 0,
              maskLocal: l.id,
            ),
          );
          final cov = await readback(r.image);
          r.dispose();
          v2Masks.add([for (var i = 0; i < w * h; i++) cov.px[i * 4 + 3] > 127]);
        }
        var u = 1.0;
        final perGroup = <String>[];
        for (final (id, marks) in groups.values) {
          final strokes = [for (final m in marks) normalized(m)];
          final r = await renderV1(geom1.copyWith(brushMarks: {id: strokes}), src: flat);
          // 全覆盖：同参数的一个大硬笔尖（半径上限 0.5 个源图宽），取输出中心处的差值
          final fullMark = switch (strokes.first) {
            final DodgeBurnMark d => d.copyWith(target: const ui.Offset(0.5, 0.5), radius: 0.5, hardness: 1.0),
            final SpongeMark s => s.copyWith(target: const ui.Offset(0.5, 0.5), radius: 0.5, hardness: 1.0),
            final m => m,
          };
          final full = await renderV1(
            geom1.copyWith(
              brushMarks: {
                id: [fullMark],
              },
            ),
            src: flat,
          );
          final d = maxDelta(r, off1);
          final df = maxDelta(full, off1)[(h ~/ 2) * w + w ~/ 2];
          final m1 = [for (final v in d) df > 0 && v > 0.5 * df];
          var best = 0.0, bestK = -1;
          for (var k = 0; k < v2Masks.length; k++) {
            final v = iou(m1, v2Masks[k], w, h);
            if (v > best) (best, bestK) = (v, k);
          }
          u = math.min(u, best);
          perGroup.add('${best.toStringAsFixed(3)}（${marks.length} 个 mark，全覆盖差值 $df）');
          final dbg = Platform.environment['E4PIX_M2_FOOTPRINT'];
          if (dbg != null) {
            final o = img.Image(width: w, height: h);
            for (var i = 0; i < w * h; i++) {
              final b = bestK >= 0 && v2Masks[bestK][i];
              o.setPixelRgba(i % w, i ~/ w, m1[i] ? 255 : 0, b ? 255 : 0, 0, 255);
            }
            Directory(dbg).createSync(recursive: true);
            File('$dbg/${name}_g${perGroup.length}.png').writeAsBytesSync(img.encodePng(o));
          }
        }
        // 强度（D4 封顶后不超过 v1）：在迁移换算的标定点上比（§3.5.11 决定 2）——减淡 / 加深在 sRGB 0.5
        // 的中灰上、海绵在 HSL 饱和度 0.5 的平坦图上，按文档原来的参数渲染（多笔重叠处 v1 逐笔累积、
        // v2 封顶），比作用区域里的平均差值和峰值（99% 分位）。真实内容上只记录不判：中灰等效的 EV 在
        // 亮部比 v1 的 screen / multiply 强、在暗部弱，平均值随内容变
        final strength = <String>[];
        for (final id in _effectIds) {
          final marks = v1.brushMarks[id] ?? const <StampMark>[];
          if (marks.isEmpty) continue;
          final src = id == 'dodge_burn' ? gray : flat;
          final presets = id == 'dodge_burn'
              ? {BrushToolPreset.dodgeId, BrushToolPreset.burnId}
              : {BrushToolPreset.spongeId};
          final o1 = await renderV1(geom1, src: src), o2 = await renderV2(geom2, src: src);
          final r1 = await renderV1(geom1.copyWith(brushMarks: {id: marks}), src: src);
          final r2 = await renderV2(
            geom2.copyWith(
              locals: [
                for (final l in doc.locals)
                  if (presets.contains(l.presetId)) l,
              ],
            ),
            src: src,
          );
          final e1 = maxDelta(r1, o1), e2 = maxDelta(r2, o2);
          final region = [for (var k = 0; k < e1.length; k++) e1[k] > 2 || e2[k] > 2];
          final chroma = id == 'sponge';
          final (mean1, peak1) = perceptualStats(r1, o1, region, chroma: chroma);
          final (mean2, peak2) = perceptualStats(r2, o2, region, chroma: chroma);
          final unit = chroma ? '|ΔC*|' : '|ΔL*|';
          strength.add(
            '$id $unit 峰值 v1 ${peak1.toStringAsFixed(1)} / v2 ${peak2.toStringAsFixed(1)}，'
            '平均 ${mean1.toStringAsFixed(1)} / ${mean2.toStringAsFixed(1)}',
          );
          check(peak2, lessThanOrEqualTo(peak1 + 1), reason: '$name：$id 峰值强度 $peak2 超过 v1 的 $peak1');
        }
        // 真实内容（只记录）
        final noPreset = doc.copyWith(
          locals: [
            for (final l in doc.locals)
              if (l.presetId == null) l,
          ],
        );
        final dd1 = maxDelta(golden, await renderV1(withoutMarks(v1, _effectIds)));
        final dd2 = maxDelta(mine, await renderV2(noPreset));
        final (real1, _) = deltaStats(dd1, dd2, dd1);
        final (real2, _) = deltaStats(dd1, dd2, dd2);
        report.add(
          '减淡 / 加深 / 海绵（预期变化）：${groups.length} 组，作用区域 IoU（最小）${u.toStringAsFixed(3)}'
          '（${perGroup.join('、')}）；标定点上的强度：${strength.join('；')}；真实内容上的平均差值 '
          'v1 ${real1.toStringAsFixed(1)} / v2 ${real2.toStringAsFixed(1)}（只记录）',
        );
        check(u, greaterThanOrEqualTo(0.9), reason: '$name：作用区域 IoU $u');
        addEdited(dilate(union(threshold(dd1, 2), threshold(dd2, 2)), w, h, 3));
      }

      // ── 全局与几何 ──
      if (v1.grain.amount > 0) {
        // 不裁剪时两边在同一组 L0 坐标上生成噪声，算法相同，逐像素可比
        final uncropped1 = await renderV1(v1.copyWith(crop: const CropParams()));
        final uncropped2 = await renderV2(
          doc.copyWith(
            geometry: doc.geometry.copyWith(orient: OrientGeometry.none, crop: CropBox.full),
          ),
        );
        final (_, deUncropped) = deltaEOutside(uncropped1, uncropped2, null);
        // 裁剪后：噪声场挪到输出坐标上（图样不同）；旧管线的裁剪 pass 用 FilterQuality.high（三次卷积）
        // 又把颗粒柔化了一次，新管线没有这一步，所以颗粒更清楚，只比统计量
        final ratio = highPassStd(mine) / highPassStd(golden);
        final off1 = await renderV1(v1.copyWith(grain: GrainParams.neutral));
        final off2 = await renderV2(
          doc.copyWith(
            develop: DevelopParams(
              exposure: doc.develop.exposure,
              temperature: doc.develop.temperature,
              tint: doc.develop.tint,
              contrast: doc.develop.contrast,
              highlights: doc.develop.highlights,
              shadows: doc.develop.shadows,
              whites: doc.develop.whites,
              blacks: doc.develop.blacks,
              saturation: doc.develop.saturation,
              vibrance: doc.develop.vibrance,
              sharpenAmount: doc.develop.sharpenAmount,
              sharpenRadius: doc.develop.sharpenRadius,
              sharpenMasking: doc.develop.sharpenMasking,
              denoiseLuma: doc.develop.denoiseLuma,
              denoiseColor: doc.develop.denoiseColor,
              lutNameA: doc.develop.lutNameA,
              lutIntensityA: doc.develop.lutIntensityA,
              lutNameB: doc.develop.lutNameB,
              lutIntensityB: doc.develop.lutIntensityB,
              curves: doc.develop.curves,
              hsl: doc.develop.hsl,
            ),
          ),
        );
        final (deOffFull, deOff) = deltaEOutside(off1, off2, edited);
        report.add(
          '颗粒：不裁剪时 ΔE00 ${deUncropped.toStringAsFixed(3)}；裁剪后（预期变化）关掉颗粒 ΔE00 '
          '${deOff.toStringAsFixed(3)}（全分辨率 ${deOffFull.toStringAsFixed(3)}），'
          '高通标准差比 ${ratio.toStringAsFixed(3)}（旧管线的三次卷积裁剪柔化了颗粒）',
        );
        check(deUncropped, lessThanOrEqualTo(0.5), reason: '$name：不裁剪时 ΔE00 $deUncropped');
        check(deOff, lessThanOrEqualTo(0.5), reason: '$name：关掉颗粒后 ΔE00 $deOff');
        check(ratio, inInclusiveRange(0.9, 1.35), reason: '$name：颗粒强度比 $ratio');
      } else {
        final (deFull, de) = deltaEOutside(golden, mine, edited);
        report.add('全局 / 几何：编辑区域外 ΔE00 均值 ${de.toStringAsFixed(3)}（全分辨率 ${deFull.toStringAsFixed(3)}）');
        check(de, lessThanOrEqualTo(0.5), reason: '$name：ΔE00 均值 $de');
      }

      // ignore: avoid_print
      print('M2 $name：${report.join('；')}');

      expect(failures, isEmpty, reason: failures.join('\n'));

      if (outDir != null) {
        final d = await renderPipelineDiff(
          shaders: shaders,
          oldParams: v1,
          document: doc,
          source: CanonicalSource(source, kFixtureSource),
        );
        final o = img.Image(width: w * 3, height: h);
        for (final (k, im) in [(0, d.oldImage), (1, d.newImage), (2, d.diff)]) {
          final px = await readback(im);
          for (var y = 0; y < math.min(h, px.h); y++) {
            for (var x = 0; x < math.min(w, px.w); x++) {
              final i = (y * px.w + x) * 4;
              o.setPixelRgba(x + k * w, y, px.px[i], px.px[i + 1], px.px[i + 2], 255);
            }
          }
        }
        d.dispose();
        Directory(outDir).createSync(recursive: true);
        File('$outDir/$name.png').writeAsBytesSync(img.encodePng(o));
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  test('G1 / G2 的判据能发现旧渲染器的缺陷（黄金样本本身不满足）；新管线满足 G2', () async {
    // G1：pixel_healing 的黄金样本
    final doc = migrateFixtureModel('pixel_healing').document;
    final golden = loadGolden('pixel_healing');
    final v1 = (await SidecarService.read(p.join(kV1FixtureDir, 'pixel_healing')))!.params;
    final r1 = await renderV1(v1.copyWith(brushMarks: const {}));
    final changed = threshold(maxDelta(golden, r1), 6);
    var g1 = 0.0;
    for (final (rect, _) in retouchWindows(doc)) {
      g1 = math.max(g1, falseColor(golden, changed, rect));
    }
    // ignore: avoid_print
    print('G1 黄金样本：$g1');
    expect(g1, greaterThan(_g1Limit), reason: '黄金样本应当有 G1 伪色');

    // G2：pixel_spot_heal（条纹出现在 V 形笔画穿过网格线的地方）
    final sdoc = migrateFixtureModel('pixel_spot_heal').document;
    final sGolden = loadGolden('pixel_spot_heal');
    final sMine = await renderV2(sdoc);
    final sv1 = (await SidecarService.read(p.join(kV1FixtureDir, 'pixel_spot_heal')))!.params;
    final sChanged1 = threshold(maxDelta(sGolden, await renderV1(sv1.copyWith(brushMarks: const {}))), 6);
    final sChanged2 = threshold(maxDelta(sMine, await renderV2(sdoc.copyWith(retouch: RetouchStack.empty))), 6);
    var goldenMax = 0.0, mineMax = 0.0;
    for (final (rect, s) in retouchWindows(sdoc)) {
      if (s.toolId != 'spotHeal') continue;
      goldenMax = math.max(goldenMax, diagonalEnergy(sGolden, sChanged1, rect));
      mineMax = math.max(mineMax, diagonalEnergy(sMine, sChanged2, rect));
    }
    // ignore: avoid_print
    print('G2 斜向梯度能量：黄金样本 ${goldenMax.toStringAsFixed(1)}，新管线 ${mineMax.toStringAsFixed(1)}');
    expect(goldenMax, greaterThan(2 * mineMax), reason: '黄金样本应当有 G2 放射状条纹');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
