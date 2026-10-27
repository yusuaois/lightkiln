// 回归测试：01-audit.md §1.4（90° 逆变换方向）
// 阶段 1 修复前，orientation 为 1/3 时三个换算函数都给出真值关于源图中心的对称点。
//
// 用 applyCropTransform（管线里唯一真正生效的裁剪正变换）渲染一张
// 「像素颜色 = 自身坐标」的小图（R = x，G = y），读回后每个输出像素都直接告诉我们
// 管线在这里采样的是哪个源像素。再拿 CropParams 的三个换算函数去对：
//   - inverseMap          （baseRaster 逐像素采样用，brush_rasterizer.dart:133）
//   - outputToSourceNorm  （SAM / 智能选区种子、像素画笔 screenToSourceNorm 用）
//   - forwardToOutputNorm （像素画笔 overlay 预览 sourceToScreenNorm 用）
//
// 断言写的是「应有的契约」：三个函数都应与 applyCropTransform 精确互逆。
// 不满足时失败信息里列出每个组合的误差。
// 另外三组端到端用例分别模拟像素画笔、SAM 种子、baseRaster 采样三条实际路径。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/render/brush/brush_rasterizer.dart';
import 'package:e4pix/render/crop_transform.dart';
import 'package:e4pix/utils/brush_coord_utils.dart';
import 'package:e4pix/utils/brush_preview_utils.dart';

// 源图尺寸：非正方形，轴交换可见；都 ≤255，坐标能无损编码进 8-bit 通道
const int kW = 120;
const int kH = 80;

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// R = x，G = y，B = 0，A = 255
Future<ui.Image> _coordImage() {
  final px = Uint8List(kW * kH * 4);
  for (int y = 0; y < kH; y++) {
    for (int x = 0; x < kW; x++) {
      final o = (y * kW + x) * 4;
      px[o] = x;
      px[o + 1] = y;
      px[o + 3] = 255;
    }
  }
  return _imageFromRgba(px, kW, kH);
}

/// 黑底上一个白色实心圆点（模拟像素画笔 shader 在 S6 上写入的一个 dab）
Future<ui.Image> _dotImage(double cx, double cy, double r) {
  final px = Uint8List(kW * kH * 4);
  for (int y = 0; y < kH; y++) {
    for (int x = 0; x < kW; x++) {
      final o = (y * kW + x) * 4;
      final d = math.sqrt(math.pow(x + 0.5 - cx, 2) + math.pow(y + 0.5 - cy, 2));
      final v = d <= r ? 255 : 0;
      px[o] = v;
      px[o + 1] = v;
      px[o + 2] = v;
      px[o + 3] = 255;
    }
  }
  return _imageFromRgba(px, kW, kH);
}

/// 一个输出像素的「真值」：管线在此处采样到的源图连续坐标（像素中心 = 索引 + 0.5）
class _Sample {
  final int ox, oy;
  final double sx, sy;
  _Sample(this.ox, this.oy, this.sx, this.sy);
}

class _Rendered {
  final int outW, outH;
  final List<_Sample> samples;
  _Rendered(this.outW, this.outH, this.samples);
}

final Map<String, _Rendered> _renderCache = {};

String _desc(CropParams c) =>
    'o=${c.orientation}'
    '${c.flipH ? ' flipH' : ''}${c.flipV ? ' flipV' : ''}'
    '${c.straighten != 0 ? ' st=${c.straighten}' : ''}'
    '${c.width != 1 ? ' box' : ''}';

/// 渲染 coordImage 并收集可用的样本：完全不透明、且对应源坐标离源图边缘 ≥3px
/// （避开 FilterQuality.high 在边缘处 clamp 导致的非线性）
Future<_Rendered> _render(CropParams crop) async {
  final key = _desc(crop);
  final hit = _renderCache[key];
  if (hit != null) return hit;
  final src = await _coordImage();
  final out = await applyCropTransform(src, crop);
  final px = await _readRgba(out);
  final samples = <_Sample>[];
  for (int oy = 0; oy < out.height; oy++) {
    for (int ox = 0; ox < out.width; ox++) {
      final o = (oy * out.width + ox) * 4;
      if (px[o + 3] != 255) continue;
      final r = px[o], g = px[o + 1];
      if (r < 3 || r > kW - 4 || g < 3 || g > kH - 4) continue;
      samples.add(_Sample(ox, oy, r + 0.5, g + 0.5));
    }
  }
  final res = _Rendered(out.width, out.height, samples);
  _renderCache[key] = res;
  src.dispose();
  out.dispose();
  return res;
}

/// 覆盖：flip 4 种 × straighten {0, 7.5°} × 裁剪框 {全幅, 偏心裁剪框}
List<CropParams> _configsFor(int orientation) {
  final list = <CropParams>[];
  for (final flipH in [false, true]) {
    for (final flipV in [false, true]) {
      for (final st in [0.0, 7.5]) {
        for (final box in [false, true]) {
          list.add(
            CropParams(
              orientation: orientation,
              flipH: flipH,
              flipV: flipV,
              straighten: st,
              // 选整数像素友好的值：oriented 120×80 或 80×120 下都落在整像素
              x: box ? 0.1 : 0.0,
              y: box ? 0.05 : 0.0,
              width: box ? 0.8 : 1.0,
              height: box ? 0.85 : 1.0,
            ),
          );
        }
      }
    }
  }
  return list;
}

/// 容差：无 straighten 时采样点都落在源像素中心，应几乎为 0；
/// straighten 时有插值，放宽到 1.5px。缺陷的量级是源图尺寸的几十分之一以上。
double _tol(CropParams c) => c.straighten == 0 ? 0.6 : 1.5;

double _dist(double ax, double ay, double bx, double by) =>
    math.sqrt((ax - bx) * (ax - bx) + (ay - by) * (ay - by));

/// 三个函数各自相对于真值的最大误差（源像素 / 输出像素）
Future<({double inv, double o2s, double fwd, double roundTrip})> _errors(
  CropParams crop,
) async {
  final r = await _render(crop);
  double inv = 0, o2s = 0, fwd = 0, rt = 0;
  for (final s in r.samples) {
    // inverseMap：输出像素索引 → 源像素连续坐标（内部 +0.5）
    final (ix, iy) = crop.inverseMap(
      s.ox.toDouble(),
      s.oy.toDouble(),
      r.outW,
      r.outH,
      kW,
      kH,
    );
    inv = math.max(inv, _dist(ix, iy, s.sx, s.sy));

    // outputToSourceNorm：输出归一化 → 源归一化（调用方自己算像素中心）
    final nx = (s.ox + 0.5) / r.outW, ny = (s.oy + 0.5) / r.outH;
    final (sx, sy) = crop.outputToSourceNorm(nx, ny, kW, kH);
    o2s = math.max(o2s, _dist(sx * kW, sy * kH, s.sx, s.sy));

    // forwardToOutputNorm：源归一化 → 输出归一化，误差按输出像素计
    final (fx, fy) = crop.forwardToOutputNorm(s.sx / kW, s.sy / kH, kW, kH);
    fwd = math.max(
      fwd,
      _dist(fx * r.outW, fy * r.outH, s.ox + 0.5, s.oy + 0.5),
    );

    // 两个 CropParams 函数彼此之间的自洽性（不涉及 Canvas）
    final (bx, by) = crop.forwardToOutputNorm(sx, sy, kW, kH);
    rt = math.max(rt, _dist(bx * r.outW, by * r.outH, nx * r.outW, ny * r.outH));
  }
  return (inv: inv, o2s: o2s, fwd: fwd, roundTrip: rt);
}

/// 运行一个函数在某 orientation 下全部组合的契约检查，返回不满足的组合描述
Future<List<String>> _violations(
  int orientation,
  double Function(({double inv, double o2s, double fwd, double roundTrip}))
  pick,
) async {
  final bad = <String>[];
  for (final c in _configsFor(orientation)) {
    final e = pick(await _errors(c));
    if (e > _tol(c)) bad.add('${_desc(c)}: 误差 ${e.toStringAsFixed(2)}px');
  }
  return bad;
}

/// 在输出图里找白点质心（像素中心坐标）
Future<Offset?> _whiteCentroid(ui.Image img) async {
  final px = await _readRgba(img);
  double sx = 0, sy = 0, n = 0;
  for (int y = 0; y < img.height; y++) {
    for (int x = 0; x < img.width; x++) {
      final v = px[(y * img.width + x) * 4];
      if (v > 127) {
        sx += x + 0.5;
        sy += y + 0.5;
        n++;
      }
    }
  }
  return n == 0 ? null : Offset(sx / n, sy / n);
}

void main() {
  group('[§1.4] 现状报告（总是通过，只打印误差矩阵）', () {
    test('打印每个组合下三个函数相对 applyCropTransform 的最大误差', () async {
      final lines = <String>[
        '配置 | 样本数 | inverseMap | outputToSourceNorm | forwardToOutputNorm | o2s∘fwd 自洽',
      ];
      for (int o = 0; o < 4; o++) {
        for (final c in _configsFor(o)) {
          final r = await _render(c);
          final e = await _errors(c);
          lines.add(
            '${_desc(c).padRight(26)} | ${r.samples.length.toString().padLeft(5)} | '
            '${e.inv.toStringAsFixed(2).padLeft(7)} | '
            '${e.o2s.toStringAsFixed(2).padLeft(7)} | '
            '${e.fwd.toStringAsFixed(2).padLeft(7)} | '
            '${e.roundTrip.toStringAsFixed(4)}',
          );
        }
      }
      // ignore: avoid_print
      print(lines.join('\n'));
    });
  });

  group('[§1.4] 契约：CropParams 换算函数必须是 applyCropTransform 的精确逆/正变换', () {
    for (int o = 0; o < 4; o++) {
      test('inverseMap 是 applyCropTransform 的逆（orientation=$o，16 种 flip/straighten/裁剪框组合）', () async {
        final bad = await _violations(o, (e) => e.inv);
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
      test('outputToSourceNorm 是 applyCropTransform 的逆（orientation=$o）', () async {
        final bad = await _violations(o, (e) => e.o2s);
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
      test('forwardToOutputNorm 与 applyCropTransform 同向（orientation=$o）', () async {
        final bad = await _violations(o, (e) => e.fwd);
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
      test('forwardToOutputNorm ∘ outputToSourceNorm = 恒等（自洽性，orientation=$o）', () async {
        final bad = <String>[];
        for (final c in _configsFor(o)) {
          final e = await _errors(c);
          if (e.roundTrip > 1e-6) bad.add('${_desc(c)}: ${e.roundTrip}');
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
    }
  });

  // ── 端到端：三条实际使用 CropParams 换算的用户路径 ──

  // 测试用的点击位置（输出归一化），故意偏离中心，对称点与原点相距足够远
  const clicks = [Offset(0.25, 0.30), Offset(0.70, 0.62)];

  group('[§1.4] 像素画笔路径：screenToSourceNorm → 管线在 S6 写 dab → applyCropTransform', () {
    for (int o = 0; o < 4; o++) {
      for (final st in [0.0, 7.5]) {
        final crop = CropParams(orientation: o, straighten: st);
        test('松手后 dab 落在点击处（${_desc(crop)}）', () async {
          final out = cropOutputSize(crop, kW, kH);
          final bad = <String>[];
          for (final click in clicks) {
            final screen = Offset(click.dx * out.width, click.dy * out.height);
            // 与 stamp_compositor.dart:52-58 / base_effect_overlay.dart:69-76 相同的调用
            final m = screenToSourceNorm(
              screen: screen,
              imageDisplaySize: out,
              crop: crop,
              sourceWidth: kW,
              sourceHeight: kH,
            );
            // 管线：mark 在 S6（无镜头 / 透视时与 S1 同几何）按 m × 源尺寸绘制
            final dot = await _dotImage(m.dx * kW, m.dy * kH, 3);
            final rendered = await applyCropTransform(dot, crop);
            final landed = await _whiteCentroid(rendered);
            dot.dispose();
            rendered.dispose();
            // overlay 预览位置：base_stamp_painter.dart:174 / base_effect_painter.dart:46
            final preview = sourceToScreenNorm(
              src: m,
              imageDisplaySize: out,
              crop: crop,
              sourceWidth: kW,
              sourceHeight: kH,
            );
            final previewErr = (preview - screen).distance;
            final landedErr = landed == null
                ? double.infinity
                : (landed - screen).distance;
            if (landedErr > 2.0) {
              bad.add(
                '点击 $screen → 预览画在 $preview（偏差 ${previewErr.toStringAsFixed(2)}px）'
                '，松手后 dab 落在 $landed（偏差 ${landedErr.toStringAsFixed(2)}px）',
              );
            }
          }
          expect(bad, isEmpty, reason: bad.join('\n'));
        });
      }
    }
  });

  group('[§1.4] SAM / 智能选区路径', () {
    for (int o = 0; o < 4; o++) {
      for (final st in [0.0, 7.5]) {
        final crop = CropParams(orientation: o, straighten: st);

        test('种子换算：屏幕上点到的内容 = 种子在源 guide 上指向的内容（${_desc(crop)}）', () async {
          final r = await _render(crop);
          final bad = <String>[];
          for (final click in clicks) {
            final ox = (click.dx * r.outW).floor();
            final oy = (click.dy * r.outH).floor();
            final s = r.samples.firstWhere(
              (s) => s.ox == ox && s.oy == oy,
              orElse: () => _Sample(-1, -1, 0, 0),
            );
            if (s.ox < 0) continue;
            // 与 segmentation_service.dart:77-81 / smart_region_service.dart:66-70 相同
            final seed = crop.outputToSourceOffset(
              Offset((ox + 0.5) / r.outW, (oy + 0.5) / r.outH),
              kW,
              kH,
            );
            final err = _dist(seed.dx * kW, seed.dy * kH, s.sx, s.sy);
            if (err > _tol(crop)) {
              bad.add(
                '点击输出像素 ($ox,$oy)，画面上是源像素 (${s.sx},${s.sy})；'
                '种子却落在源像素 (${(seed.dx * kW).toStringAsFixed(1)},'
                '${(seed.dy * kH).toStringAsFixed(1)})，偏差 ${err.toStringAsFixed(1)}px',
              );
            }
          }
          expect(bad, isEmpty, reason: bad.join('\n'));
        });

        test('baseRaster 采样：源空间里的选区经 rasterizeBrushMask 后覆盖输出中同一块内容（${_desc(crop)}）', () async {
          final r = await _render(crop);
          // 一个不对称的源空间选区：源像素 [10,40)×[8,30) 的矩形，
          // 以半分辨率 baseRaster 存储（模拟 guide ≤1024/1280 比源图小）
          const bw = kW ~/ 2, bh = kH ~/ 2;
          final base = Uint8List(bw * bh);
          bool inSel(double sx, double sy) =>
              sx >= 10 && sx < 40 && sy >= 8 && sy < 30;
          for (int y = 0; y < bh; y++) {
            for (int x = 0; x < bw; x++) {
              if (inSel((x + 0.5) * 2, (y + 0.5) * 2)) base[y * bw + x] = 255;
            }
          }
          final mask = BrushMask(baseRaster: base, baseW: bw, baseH: bh);
          final tex = await rasterizeBrushMask(
            mask,
            r.outW,
            r.outH,
            crop: crop,
            srcW: kW,
            srcH: kH,
          );
          final mpx = await _readRgba(tex);
          tex.dispose();
          // 只统计离选区边界 ≥2 源像素的样本，避开双线性过渡带
          int agree = 0, total = 0;
          for (final s in r.samples) {
            final inner = inSel(s.sx - 2, s.sy - 2) && inSel(s.sx + 2, s.sy + 2);
            final outer = !inSel(s.sx - 2, s.sy - 2) &&
                !inSel(s.sx + 2, s.sy + 2) &&
                !inSel(s.sx - 2, s.sy + 2) &&
                !inSel(s.sx + 2, s.sy - 2);
            if (!inner && !outer) continue;
            final v = mpx[(s.oy * r.outW + s.ox) * 4] > 127;
            total++;
            if (v == inner) agree++;
          }
          final ratio = agree / total;
          expect(
            ratio,
            greaterThan(0.98),
            reason:
                '输出蒙版与「画面上该像素显示的源内容是否在选区内」的一致率 '
                '${(ratio * 100).toStringAsFixed(1)}%（$agree/$total）',
          );
        });
      }
    }
  });

  group('[§1.4] 组合效应：SAM 种子 + baseRaster 采样串起来的用户可见结果', () {
    // 源图里放两个物体：A 是用户要点的横条（偏左上），B 是放在 A 关于源图中心
    // 对称位置的竖条。「SAM」= 返回种子所在的物体（背景返回空）。
    // 若种子换算与 baseRaster 采样用的是同一个错误公式，位置误差会互相抵消：
    // 蒙版仍出现在点击处，但形状是 B 旋转 180° 后的样子。
    bool inA(double sx, double sy) => sx >= 14 && sx < 34 && sy >= 12 && sy < 20;
    // B 的中心 = (kW, kH) − A 的中心 = (120−24, 80−16) = (96, 64)
    bool inB(double sx, double sy) => sx >= 93 && sx < 99 && sy >= 52 && sy < 76;
    for (final o in [0, 1, 2, 3]) {
      final crop = CropParams(orientation: o);
      test('点击物体 A 后蒙版覆盖的是 A，而不是对称位置的物体 B（${_desc(crop)}）', () async {
        final r = await _render(crop);
        // 用户在画面上点 A 的中心：找显示源像素 (24.5,16.5) 的输出像素
        final hit = r.samples.firstWhere((s) => s.sx == 24.5 && s.sy == 16.5);
        final seed = crop.outputToSourceOffset(
          Offset((hit.ox + 0.5) / r.outW, (hit.oy + 0.5) / r.outH),
          kW,
          kH,
        );
        final sx0 = seed.dx * kW, sy0 = seed.dy * kH;
        final seedOn = inA(sx0, sy0) ? 'A' : (inB(sx0, sy0) ? 'B' : '背景');
        bool inSel(double sx, double sy) => switch (seedOn) {
          'A' => inA(sx, sy),
          'B' => inB(sx, sy),
          _ => false,
        };
        final base = Uint8List(kW * kH);
        for (int y = 0; y < kH; y++) {
          for (int x = 0; x < kW; x++) {
            if (inSel(x + 0.5, y + 0.5)) base[y * kW + x] = 255;
          }
        }
        final tex = await rasterizeBrushMask(
          BrushMask(baseRaster: base, baseW: kW, baseH: kH),
          r.outW,
          r.outH,
          crop: crop,
          srcW: kW,
          srcH: kH,
        );
        final mpx = await _readRgba(tex);
        tex.dispose();
        // 只统计离 A 边界 ≥2 源像素的样本，避开过渡带（以及下面那条半像素问题）
        int aCovered = 0, aTotal = 0, outsideMasked = 0, outsideTotal = 0;
        for (final s in r.samples) {
          final m = mpx[(s.oy * r.outW + s.ox) * 4] > 127;
          final deepIn = inA(s.sx - 2, s.sy - 2) && inA(s.sx + 2, s.sy + 2);
          final farOut = !inA(s.sx - 2, s.sy - 2) &&
              !inA(s.sx + 2, s.sy + 2) &&
              !inA(s.sx - 2, s.sy + 2) &&
              !inA(s.sx + 2, s.sy - 2);
          if (deepIn) {
            aTotal++;
            if (m) aCovered++;
          } else if (farOut) {
            outsideTotal++;
            if (m) outsideMasked++;
          }
        }
        final maskAtClick = mpx[(hit.oy * r.outW + hit.ox) * 4] > 127;
        expect(
          seedOn == 'A' && aCovered == aTotal && outsideMasked == 0,
          isTrue,
          reason:
              '种子落在：$seedOn；蒙版是否覆盖点击处：$maskAtClick；'
              'A 内部被蒙版覆盖 $aCovered/$aTotal；A 外部被误覆盖 $outsideMasked/$outsideTotal',
        );
      });
    }
  });

  group('[§1.4] 像素画笔笔画进行中的 overlay：合成图经 drawSourceImageCropped 画回屏幕', () {
    // base_stamp_painter.dart:62-71：每攒 8 个 mark 合成一次，合成图用
    // drawSourceImageCropped（Canvas 正向，与 applyCropTransform 同向）画回屏幕；
    // 未合成的 mark 用 sourceToScreenNorm（forwardToOutputNorm）定位。
    // 这里验证两者在 orientation=1/3 时是否画在同一处。
    for (final o in [0, 1]) {
      final crop = CropParams(orientation: o);
      test('已合成部分与未合成部分画在同一位置（${_desc(crop)}）', () async {
        final out = cropOutputSize(crop, kW, kH);
        const click = Offset(0.25, 0.30);
        final screen = Offset(click.dx * out.width, click.dy * out.height);
        final m = screenToSourceNorm(
          screen: screen,
          imageDisplaySize: out,
          crop: crop,
          sourceWidth: kW,
          sourceHeight: kH,
        );
        final pending = sourceToScreenNorm(
          src: m,
          imageDisplaySize: out,
          crop: crop,
          sourceWidth: kW,
          sourceHeight: kH,
        );
        final dot = await _dotImage(m.dx * kW, m.dy * kH, 3);
        final rec = ui.PictureRecorder();
        drawSourceImageCropped(
          canvas: ui.Canvas(rec),
          image: dot,
          crop: crop,
          sourceWidth: kW,
          sourceHeight: kH,
          displaySize: out,
          paint: ui.Paint(),
        );
        final img = await rec.endRecording().toImage(
          out.width.toInt(),
          out.height.toInt(),
        );
        final composited = await _whiteCentroid(img);
        dot.dispose();
        img.dispose();
        expect(
          composited != null && (composited - pending).distance < 2.0,
          isTrue,
          reason: '未合成 mark 画在 $pending，已合成部分画在 $composited',
        );
      });
    }
  });

  group('[新发现] baseRaster 有裁剪路径的像素中心约定', () {
    // brush_rasterizer.dart 有裁剪路径：inverseMap 返回像素中心坐标（索引 + 0.5），
    // 送进以「索引」为坐标的 _bilinearSample 前要减 0.5，与无裁剪路径一致。
    // 阶段 1 修复前少了这一步，有裁剪时选区整体偏移半个 baseRaster 像素。
    // 用 180° 旋转（采样点正好落在像素中心）隔离这一点。
    test('180° 旋转下单列选区仍是单列、值为 255（baseRaster 与源图同尺寸）', () async {
      const crop = CropParams(orientation: 2);
      final base = Uint8List(kW * kH);
      for (int y = 0; y < kH; y++) {
        base[y * kW + 40] = 255;
      }
      final tex = await rasterizeBrushMask(
        BrushMask(baseRaster: base, baseW: kW, baseH: kH),
        kW,
        kH,
        crop: crop,
        srcW: kW,
        srcH: kH,
      );
      final px = await _readRgba(tex);
      tex.dispose();
      // 源列 40 → 180° 后在输出列 kW−1−40 = 79
      const y = kH ~/ 2;
      final row = [for (int x = 77; x <= 81; x++) px[(y * kW + x) * 4]];
      expect(row, [0, 0, 255, 0, 0], reason: '输出列 77..81 的蒙版值：$row');
    });
  });
}
