// 对齐矩阵（§3.2.9 ①）阶段 3 子集：现有的三个数据空间
//
// 源图 240×160，R、G 编码像素自身坐标，从任意输出像素都能反查它显示的是哪个源像素。
// 物体 A 是偏心的 L 形；诱饵 B 放在 A 关于中心的对称位置，形状不同。
// 几何配置：镜头 4 种 × 透视 2 种 × 方向 4 种 × 每组 3 种（翻转 / 拉直 / 裁剪框）= 96 种。
//
// 对每种配置 G1，经用户路径（显示坐标 → ViewTransform / ChainView → GeometryChain）在 A 上
// 创建标注，用真实管线（FullPipelineRenderer.render，中性 develop 逐位不变）渲染后核对：
// 1. 像素画笔 mark（镜头校正后、透视之前）：mark 下面的内容是 A；按 mark 画的 dab 经管线后
//    落回点击处；不碰 mark、换一套方向 / 翻转 / 拉直 / 裁剪 / 透视（G2，镜头不变）后 dab 仍落在
//    A 上同一点；
// 2. SAM / 智能选区（源图 guide 和镜头校正后的 compose guide 两种）：确定性的假分割器
//    =「guide 上属于 A 的像素」；选区经链采样后，离边界 ≥ 2 px 的样本里与「该像素显示的源
//    像素是否属于 A」一致率 ≥ 99%，覆盖率质心误差 ≤ 0.5 px，诱饵 B 上覆盖为 0；不碰选区、
//    换到 G2 后再验一次（源图 guide 的 G2 可以换镜头）；
// 3. 局部调整画笔（输出空间）：笔画落在点击处。输出空间的标注不跟内容走（阶段 5b 改为 C），
//    所以不做 G2 复测。
// 渐变（同在输出空间）的「直线 / 正椭圆」检查属于 5b。

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/brush/brush_rasterizer.dart';
import 'package:e4pix/render/full_pipeline_renderer.dart';

const int kW = 240, kH = 160;

/// A：偏心的 L 形。边界都取偶数坐标，半分辨率的源图 guide 能精确表示
bool inA(Vec2 p) =>
    (p.x >= 40 && p.x < 80 && p.y >= 30 && p.y < 46) ||
    (p.x >= 40 && p.x < 56 && p.y >= 30 && p.y < 80);

/// B：A 关于中心的对称位置附近的方块（形状与 A 不同）
bool inB(Vec2 p) => p.x >= 178 && p.x < 198 && p.y >= 100 && p.y < 120;

/// 用户点击的内容：A 竖条里的源像素
const kTarget = (47, 55);

const lenses = <String, LensCorrectionParams>{
  '无镜头': LensCorrectionParams(),
  '桶形': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08),
  '枕形': LensCorrectionParams(distortionEnabled: true, distortionK1: 0.05),
  '胡子形': LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.10,
    distortionK2: 0.12,
  ),
};

const perspectives = <String, PerspectiveParams>{
  '无透视': PerspectiveParams(),
  '梯形': PerspectiveParams(topLeftX: 0.08, topRightX: -0.08),
};

/// 每个（镜头, 透视, 方向）组合配 3 种翻转 / 拉直 / 裁剪框
///
/// 裁剪框选整数像素友好的值（oriented 240×160 或 160×240 下都落在整像素）：非整数平移时
/// Canvas 插值，8-bit 坐标编码四舍五入会让「真值」整体偏几分之一像素，质心判据就不准了
List<CropParams> cropsFor(int q) => [
  CropParams(orientation: q),
  CropParams(orientation: q, flipH: true, straighten: 7.5),
  CropParams(
    orientation: q,
    flipV: q.isEven,
    flipH: q.isOdd,
    x: 0.1,
    y: 0.05,
    width: 0.8,
    height: 0.85,
  ),
];

String desc(AdjustmentParams p) {
  final c = p.crop;
  return '${lenses.entries.firstWhere((e) => e.value == p.lensCorrection).key} '
      '${perspectives.entries.firstWhere((e) => e.value == p.perspective).key} '
      'o=${c.orientation}${c.flipH ? ' flipH' : ''}${c.flipV ? ' flipV' : ''}'
      '${c.straighten != 0 ? ' st=${c.straighten}' : ''}${c.width != 1 ? ' box' : ''}';
}

// ── 渲染 ──

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _rgba(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer
        .asUint8List();

class Img {
  final int w, h;
  final Uint8List px;
  Img(this.w, this.h, this.px);

  RasterFrame get frame => RasterFrame.covering(w * 1.0, h * 1.0, w, h);

  /// 该像素显示的源像素中心；透明返回 null
  Vec2? shows(int i, int j) {
    final o = (j * w + i) * 4;
    if (px[o + 3] != 255) return null;
    return Vec2(pixelCenter(px[o]), pixelCenter(px[o + 1]));
  }

  int r(int i, int j) => px[(j * w + i) * 4];
}

late ui.FragmentProgram _develop, _mask, _lens, _persp;
late ui.Image _coord;

/// 完整管线：final（输出空间）和 developOutput（镜头校正后、透视之前）
Future<(Img, Img)> renderFull(ui.Image src, AdjustmentParams p) async {
  final res = await FullPipelineRenderer.render(
    developProgram: _develop,
    maskProgram: _mask,
    lensCorrectProgram: _lens,
    perspectiveProgram: _persp,
    sourceImage: src,
    params: p,
    targetWidth: kW,
    targetHeight: kH,
    strict: true,
  );
  final out = Img(res.finalImage.width, res.finalImage.height, await _rgba(res.finalImage));
  final dev = res.developOutput!;
  final lensed = Img(dev.width, dev.height, await _rgba(dev));
  res.finalImage.dispose();
  dev.dispose();
  return (out, lensed);
}

/// 黑底白色圆点，圆心 [c]（像素坐标）
Future<ui.Image> dotImage(Vec2 c, double r) {
  final px = Uint8List(kW * kH * 4);
  final f = RasterFrame.covering(kW * 1.0, kH * 1.0, kW, kH);
  for (var y = 0; y < kH; y++) {
    for (var x = 0; x < kW; x++) {
      final o = (y * kW + x) * 4;
      final v = f.centerOf(x, y).distanceTo(c) <= r ? 255 : 0;
      px[o] = px[o + 1] = px[o + 2] = v;
      px[o + 3] = 255;
    }
  }
  return _imageFromRgba(px, kW, kH);
}

Vec2? whiteCentroid(Img img) {
  var s = Vec2.zero;
  var n = 0;
  for (var j = 0; j < img.h; j++) {
    for (var i = 0; i < img.w; i++) {
      if (img.r(i, j) > 127) {
        s = s + img.frame.centerOf(i, j);
        n++;
      }
    }
  }
  return n == 0 ? null : s * (1 / n);
}

/// 输出里显示源像素 [t] 的像素中心（显示坐标 = 输出像素，1:1）；找不到时取最近的
Vec2 whereShown(Img out, (int, int) t) {
  final want = Vec2(pixelCenter(t.$1), pixelCenter(t.$2));
  Vec2? best;
  var bestD = double.infinity;
  for (var j = 0; j < out.h; j++) {
    for (var i = 0; i < out.w; i++) {
      final s = out.shows(i, j);
      if (s == null) continue;
      final d = s.distanceTo(want);
      if (d < bestD) {
        bestD = d;
        best = out.frame.centerOf(i, j);
      }
    }
  }
  return best!;
}

/// 旧管线里镜头、透视各是一个最近邻 pass：后面还有一次重采样（透视，或拉直时 Canvas
/// 插值）时，中间结果先被量化到像素中心，管线画出的内容本身就偏了最多半个像素。
/// 这是旧管线多次重采样的局限（阶段 5b 改为一次 warp），不是换算错误；质心判据为此放宽
double quantizationSlack(AdjustmentParams g, {required bool composeGuide}) {
  final lens = g.lensCorrection.distortionEnabled;
  final persp = !g.perspective.isIdentity;
  final straighten = g.crop.straighten != 0;
  var k = 0;
  // compose guide 取自镜头输出，镜头那一次量化已经在 guide 里
  if (lens && !composeGuide && (persp || straighten)) k++;
  if (persp && straighten) k++;
  return 0.5 * k;
}

/// 选区蒙版与「该像素显示 A」的核对
///
/// 质心按蒙版的 0.5 等值线（m > 0.5）算：低分辨率选区经双线性放大后边缘是一段斜坡，
/// 软蒙版的总量随输出像素落在斜坡上的相位变化，会让质心沿整条边偏移，但边界位置不变
({double agree, double centroidErr, int onB, int n}) checkMask(
  Img out,
  Uint8List mask,
) {
  const d = [Vec2(-2, -2), Vec2(2, 2), Vec2(-2, 2), Vec2(2, -2)];
  var agree = 0, n = 0, onB = 0;
  var cm = Vec2.zero, ca = Vec2.zero;
  var wm = 0, wa = 0;
  for (var j = 0; j < out.h; j++) {
    for (var i = 0; i < out.w; i++) {
      final s = out.shows(i, j);
      if (s == null) continue;
      final m = mask[(j * out.w + i) * 4] / 255;
      final p = out.frame.centerOf(i, j);
      if (inA(s)) {
        ca = ca + p;
        wa++;
      }
      if (m > 0.5) {
        cm = cm + p;
        wm++;
      }
      if (d.every((e) => inB(s + e)) && m > 0) onB++;
      final inner = d.every((e) => inA(s + e));
      final outer = d.every((e) => !inA(s + e));
      if (!inner && !outer) continue;
      n++;
      if ((m > 0.5) == inner) agree++;
    }
  }
  final err = (wm == 0 || wa == 0)
      ? double.infinity
      : (cm * (1 / wm)).distanceTo(ca * (1 / wa));
  return (agree: n == 0 ? 0 : agree / n, centroidErr: err, onB: onB, n: n);
}

void main() {
  setUpAll(() async {
    _develop = await ui.FragmentProgram.fromAsset('assets/shaders/develop.frag');
    _mask = await ui.FragmentProgram.fromAsset('assets/shaders/develop_mask.frag');
    _lens = await ui.FragmentProgram.fromAsset('assets/shaders/lens_correct.frag');
    _persp = await ui.FragmentProgram.fromAsset('assets/shaders/perspective.frag');
    final px = Uint8List(kW * kH * 4);
    for (var y = 0; y < kH; y++) {
      for (var x = 0; x < kW; x++) {
        final o = (y * kW + x) * 4;
        px[o] = x;
        px[o + 1] = y;
        px[o + 3] = 255;
      }
    }
    _coord = await _imageFromRgba(px, kW, kH);
  });

  tearDownAll(() => _coord.dispose());

  // 96 种配置，按（镜头, 透视）分组成 8 个用例
  final all = <AdjustmentParams>[
    for (final l in lenses.values)
      for (final p in perspectives.values)
        for (var q = 0; q < 4; q++)
          for (final c in cropsFor(q))
            AdjustmentParams(lensCorrection: l, perspective: p, crop: c),
  ];

  /// G2：同一镜头下的另一套方向 / 翻转 / 拉直 / 裁剪 / 透视
  AdjustmentParams g2For(int k) {
    final g1 = all[k];
    final same = all.where((p) => p.lensCorrection == g1.lensCorrection).toList();
    return same[(same.indexOf(g1) + 7) % same.length];
  }

  /// SAM 源图 guide 的 G2 可以换镜头
  AdjustmentParams g2AnyFor(int k) => all[(k + 29) % all.length];

  for (final l in lenses.entries) {
    for (final p in perspectives.entries) {
      test('${l.key} × ${p.key} × 12 种方向 / 翻转 / 拉直 / 裁剪', () async {
        final bad = <String>[];
        final ks = [
          for (var k = 0; k < all.length; k++)
            if (all[k].lensCorrection == l.value && all[k].perspective == p.value) k,
        ];
        for (final k in ks) {
          final g1 = all[k];
          final tag = desc(g1);
          final (out, lensed) = await renderFull(_coord, g1);
          final chain = g1.geometryChain(kW, kH);
          expect((out.w, out.h), (chain.outputSize.width, chain.outputSize.height));
          final display = chain.sizeOf(GeoSpace.output);
          // 用户在显示上点 A 里的目标内容
          final click = whereShown(out, kTarget).toOffset();

          // ── 1. 像素画笔 mark（镜头校正后、透视之前）──
          final markView = ChainView(chain, display, GeoSpace.lensCorrected);
          final m = markView.displayToSpaceNorm(click)!;
          final mPx = chain.normToPx(GeoSpace.lensCorrected, Vec2.fromOffset(m));
          // mark 下面的内容（管线的 developOutput 就是这个空间）
          final under = lensed.shows(mPx.x.floor(), mPx.y.floor());
          final want = Vec2(pixelCenter(kTarget.$1), pixelCenter(kTarget.$2));
          if (under == null || under.distanceTo(want) > 1.5) {
            bad.add('$tag 画笔：mark 下面是 $under，应是 $want');
          }
          // 按 mark 画 dab：管线在这个空间合成，之后只剩透视和裁剪
          Future<Vec2?> landed(AdjustmentParams g) async {
            final dot = await dotImage(mPx, 3);
            final (o, _) = await renderFull(
              dot,
              g.copyWith(lensCorrection: const LensCorrectionParams()),
            );
            dot.dispose();
            return whiteCentroid(o);
          }

          final at1 = await landed(g1);
          if (at1 == null || at1.distanceTo(Vec2.fromOffset(click)) > 1.0) {
            bad.add('$tag 画笔：点击 $click，dab 落在 $at1');
          }
          // 不碰 mark，换几何：dab 应落在 G2 下显示同一内容的位置
          final g2 = g2For(k);
          final (out2, _) = await renderFull(_coord, g2);
          final at2 = await landed(g2);
          final shown2 = whereShown(out2, kTarget);
          if (at2 == null || at2.distanceTo(shown2) > 1.5) {
            bad.add('${desc(g2)}（由 $tag 换来）画笔：内容在 $shown2，dab 在 $at2');
          }

          // ── 2. SAM / 智能选区 ──
          for (final compose in [false, true]) {
            final space = compose ? GeoSpace.lensCorrected : GeoSpace.canonical;
            final seed = ChainView(chain, display, space).displayToSpaceNorm(click)!;
            // 假分割器：guide 上属于 A 的像素。源图 guide 是 C 的半分辨率；
            // compose guide 是管线的 developOutput（镜头校正后）
            final Uint8List base;
            final int bw, bh;
            if (compose) {
              bw = lensed.w;
              bh = lensed.h;
              base = Uint8List(bw * bh);
              final s0 = chain.normToPx(space, Vec2.fromOffset(seed));
              if (!inA(lensed.shows(s0.x.floor(), s0.y.floor()) ?? Vec2.zero)) {
                bad.add('$tag compose guide：种子没有落在 A 上');
              }
              for (var y = 0; y < bh; y++) {
                for (var x = 0; x < bw; x++) {
                  final s = lensed.shows(x, y);
                  if (s != null && inA(s)) base[y * bw + x] = 255;
                }
              }
            } else {
              bw = kW ~/ 2;
              bh = kH ~/ 2;
              base = Uint8List(bw * bh);
              if (!inA(chain.normToPx(space, Vec2.fromOffset(seed)))) {
                bad.add('$tag 源图 guide：种子没有落在 A 上');
              }
              final f = chain.frameOf(GeoSpace.canonical, bw, bh);
              for (var y = 0; y < bh; y++) {
                for (var x = 0; x < bw; x++) {
                  if (inA(f.centerOf(x, y))) base[y * bw + x] = 255;
                }
              }
            }
            final mask = BrushMask(
              baseRaster: base,
              baseW: bw,
              baseH: bh,
              baseGuideSpace: compose
                  ? RasterGuideSpace.lensCorrected
                  : RasterGuideSpace.source,
            );
            Future<void> verify(AdjustmentParams g, Img o, String what) async {
              final tex = await rasterizeBrushMask(
                mask,
                o.w,
                o.h,
                geometry: g.geometryChain(kW, kH),
              );
              final r = checkMask(o, await _rgba(tex));
              tex.dispose();
              final tol = 0.5 + quantizationSlack(g, composeGuide: compose);
              if (r.n < 200 || r.agree < 0.99 || r.centroidErr > tol || r.onB > 0) {
                bad.add(
                  '$what ${compose ? 'compose' : '源图'} guide：样本 ${r.n}，'
                  '一致率 ${(r.agree * 100).toStringAsFixed(1)}%，'
                  '质心误差 ${r.centroidErr.toStringAsFixed(2)} px（容差 $tol），B 上 ${r.onB}',
                );
              }
            }

            await verify(g1, out, tag);
            final g2s = compose ? g2 : g2AnyFor(k);
            final out2s = compose ? out2 : (await renderFull(_coord, g2s)).$1;
            await verify(g2s, out2s, '${desc(g2s)}（由 $tag 换来）');
          }

          // ── 3. 局部调整画笔（输出空间）──
          final n = ViewTransform.normalized(displaySize: display).displayToOutput(click);
          final stroke = BrushStroke(points: [n.toOffset()], radius: 0.02);
          final tex = await rasterizeBrushMask(
            BrushMask(strokes: [stroke]),
            out.w,
            out.h,
          );
          final c = whiteCentroid(Img(out.w, out.h, await _rgba(tex)));
          tex.dispose();
          if (c == null || c.distanceTo(Vec2.fromOffset(click)) > 0.5) {
            bad.add('$tag 局部画笔：点击 $click，笔画在 $c');
          }
        }
        expect(bad, isEmpty, reason: '${bad.length} 处不对齐\n${bad.take(12).join('\n')}');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }

  test('核对本身能抓住「对称位置」类错误（反例）', () async {
    // 用错误的链（少了方向 180°）采样选区：蒙版出现在对称位置，必须被判为不一致
    const g = AdjustmentParams(crop: CropParams(orientation: 2));
    final (out, _) = await renderFull(_coord, g);
    const bw = kW, bh = kH;
    final base = Uint8List(bw * bh);
    final f = RasterFrame.covering(kW * 1.0, kH * 1.0, bw, bh);
    for (var y = 0; y < bh; y++) {
      for (var x = 0; x < bw; x++) {
        if (inA(f.centerOf(x, y))) base[y * bw + x] = 255;
      }
    }
    final tex = await rasterizeBrushMask(
      BrushMask(baseRaster: base, baseW: bw, baseH: bh),
      out.w,
      out.h,
      geometry: const AdjustmentParams().geometryChain(kW, kH),
    );
    final r = checkMask(out, await _rgba(tex));
    tex.dispose();
    // 按正式判据必须判为不对齐：一致率低于 99%、质心偏很远、诱饵 B 上有覆盖
    expect(r.agree, lessThan(0.99));
    expect(r.centroidErr, greaterThan(10));
    expect(r.onB, greaterThan(0));
  });
}
