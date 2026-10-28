// test/crop_inverse_roundtrip_test.dart 的移植版本：同样的配置和判据，直接针对 GeometryChain
// （旧文件经 CropParams / brush_coord_utils / brush_preview_utils 的 shim 继续运行，阶段 5c 删除）。
//
// 用 applyCropTransform 渲染一张「像素颜色 = 自身坐标」的小图（R = x，G = y），读回后每个
// 输出像素直接给出管线在这里采样的源像素，再拿链的换算去对：
//   - 契约：输出 → C（像素中心 / 归一化）、C → 输出、两者自洽；
//   - 像素画笔：屏幕点击经 ChainView 落到 marks 空间，管线画出的 dab 落回点击处；
//   - SAM / 智能选区：种子经链落到源 guide 上同一块内容；选区栅格经链采样后覆盖同一块内容；
//   - 组合效应：点击物体 A 后蒙版覆盖的是 A，不是中心对称位置的 B；
//   - 笔画进行中的 overlay：已合成部分（Canvas 矩阵）与未合成 mark（点映射）画在同一处；
//   - 选区栅格的像素中心约定（180° 下单列仍是单列）。
// 阶段 2 时失败的 22 个用例（orientation 1 / 3 的契约 6 个、像素画笔 4 个、SAM 种子 4 个、
// SAM 采样 4 个、组合效应 2 个、overlay 1 个、半像素 1 个）都在这里有对应的用例。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/render/brush/brush_rasterizer.dart';
import 'package:e4pix/render/crop_transform.dart';

const int kW = 120;
const int kH = 80;

GeometryChain chainOf(CropParams c) =>
    GeometryChain.of(const SourceInfo(kW, kH), c.geometry);

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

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

/// 黑底上一个白色实心圆点，圆心 [c]（源像素坐标）
Future<ui.Image> _dotImage(Vec2 c, double r) {
  final px = Uint8List(kW * kH * 4);
  final frame = RasterFrame.covering(kW * 1.0, kH * 1.0, kW, kH);
  for (int y = 0; y < kH; y++) {
    for (int x = 0; x < kW; x++) {
      final o = (y * kW + x) * 4;
      final v = frame.centerOf(x, y).distanceTo(c) <= r ? 255 : 0;
      px[o] = px[o + 1] = px[o + 2] = v;
      px[o + 3] = 255;
    }
  }
  return _imageFromRgba(px, kW, kH);
}

class _Sample {
  final int ox, oy;

  /// 管线在这个输出像素采样到的源像素中心
  final Vec2 s;
  _Sample(this.ox, this.oy, this.s);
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
      samples.add(_Sample(ox, oy, Vec2(pixelCenter(r), pixelCenter(g))));
    }
  }
  final res = _Rendered(out.width, out.height, samples);
  _renderCache[key] = res;
  src.dispose();
  out.dispose();
  return res;
}

List<CropParams> _configsFor(int orientation) => [
  for (final flipH in [false, true])
    for (final flipV in [false, true])
      for (final st in [0.0, 7.5])
        for (final box in [false, true])
          CropParams(
            orientation: orientation,
            flipH: flipH,
            flipV: flipV,
            straighten: st,
            x: box ? 0.1 : 0.0,
            y: box ? 0.05 : 0.0,
            width: box ? 0.8 : 1.0,
            height: box ? 0.85 : 1.0,
          ),
];

double _tol(CropParams c) => c.straighten == 0 ? 0.6 : 1.5;

/// 各换算相对真值的最大误差（源像素 / 输出像素）
Future<({double inv, double o2s, double fwd, double roundTrip})> _errors(
  CropParams crop,
) async {
  final r = await _render(crop);
  final chain = chainOf(crop);
  final frame = chain.frameOf(GeoSpace.output, r.outW, r.outH);
  double inv = 0, o2s = 0, fwd = 0, rt = 0;
  for (final s in r.samples) {
    final o = frame.centerOf(s.ox, s.oy);
    // 输出像素中心 → C
    inv = math.max(inv, chain.toCanonical(o)!.distanceTo(s.s));

    // 归一化：输出 → C
    final n = chain.pxToNorm(GeoSpace.output, o);
    final c = chain.mapNorm(n, from: GeoSpace.output, to: GeoSpace.canonical)!;
    o2s = math.max(o2s, chain.normToPx(GeoSpace.canonical, c).distanceTo(s.s));

    // 归一化：C → 输出，误差按输出像素计
    final f = chain.mapNorm(
      chain.pxToNorm(GeoSpace.canonical, s.s),
      from: GeoSpace.canonical,
      to: GeoSpace.output,
    )!;
    fwd = math.max(fwd, chain.normToPx(GeoSpace.output, f).distanceTo(o));

    // 自洽
    final back = chain.mapNorm(c, from: GeoSpace.canonical, to: GeoSpace.output)!;
    rt = math.max(rt, chain.normToPx(GeoSpace.output, back).distanceTo(o));
  }
  return (inv: inv, o2s: o2s, fwd: fwd, roundTrip: rt);
}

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

Future<ui.Offset?> _whiteCentroid(ui.Image img) async {
  final px = await _readRgba(img);
  final frame = RasterFrame.covering(
    img.width * 1.0,
    img.height * 1.0,
    img.width,
    img.height,
  );
  var sum = Vec2.zero;
  var n = 0;
  for (int y = 0; y < img.height; y++) {
    for (int x = 0; x < img.width; x++) {
      if (px[(y * img.width + x) * 4] > 127) {
        sum = sum + frame.centerOf(x, y);
        n++;
      }
    }
  }
  return n == 0 ? null : (sum * (1 / n)).toOffset();
}

void main() {
  group('契约：GeometryChain 是 applyCropTransform 的精确逆 / 正变换', () {
    for (int o = 0; o < 4; o++) {
      test('输出像素中心 → C（orientation=$o，16 种组合）', () async {
        final bad = await _violations(o, (e) => e.inv);
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
      test('归一化 输出 → C（orientation=$o）', () async {
        final bad = await _violations(o, (e) => e.o2s);
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
      test('归一化 C → 输出与 applyCropTransform 同向（orientation=$o）', () async {
        final bad = await _violations(o, (e) => e.fwd);
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
      test('C → 输出 ∘ 输出 → C = 恒等（orientation=$o）', () async {
        final bad = <String>[];
        for (final c in _configsFor(o)) {
          final e = await _errors(c);
          if (e.roundTrip > 1e-6) bad.add('${_desc(c)}: ${e.roundTrip}');
        }
        expect(bad, isEmpty, reason: bad.join('\n'));
      });
    }
  });

  const clicks = [ui.Offset(0.25, 0.30), ui.Offset(0.70, 0.62)];

  group('像素画笔：屏幕 → ChainView → marks 空间 → 管线画 dab → applyCropTransform', () {
    for (int o = 0; o < 4; o++) {
      for (final st in [0.0, 7.5]) {
        final crop = CropParams(orientation: o, straighten: st);
        test('松手后 dab 落在点击处（${_desc(crop)}）', () async {
          final chain = chainOf(crop);
          final out = chain.sizeOf(GeoSpace.output);
          final view = ChainView(chain, out, GeoSpace.lensCorrected);
          final bad = <String>[];
          for (final click in clicks) {
            final screen = ui.Offset(click.dx * out.width, click.dy * out.height);
            final m = view.displayToSpaceNorm(screen)!;
            // 管线：mark 在镜头校正后、透视之前（这里没有镜头和透视）按 m 绘制
            final dot = await _dotImage(
              chain.normToPx(GeoSpace.lensCorrected, Vec2.fromOffset(m)),
              3,
            );
            final rendered = await applyCropTransform(dot, crop);
            final landed = await _whiteCentroid(rendered);
            dot.dispose();
            rendered.dispose();
            final preview = view.spaceNormToDisplay(m)!;
            final landedErr = landed == null
                ? double.infinity
                : (landed - screen).distance;
            if (landedErr > 2.0 || (preview - screen).distance > 1e-6) {
              bad.add('点击 $screen → 预览 $preview，dab 落在 $landed');
            }
          }
          expect(bad, isEmpty, reason: bad.join('\n'));
        });
      }
    }
  });

  group('SAM / 智能选区', () {
    for (int o = 0; o < 4; o++) {
      for (final st in [0.0, 7.5]) {
        final crop = CropParams(orientation: o, straighten: st);

        test('种子：屏幕上点到的内容 = 种子在源 guide 上指向的内容（${_desc(crop)}）', () async {
          final r = await _render(crop);
          final chain = chainOf(crop);
          final frame = chain.frameOf(GeoSpace.output, r.outW, r.outH);
          final bad = <String>[];
          for (final click in clicks) {
            final hit = frame.pixelAt(
              chain.normToPx(GeoSpace.output, Vec2.fromOffset(click)),
            )!;
            final s = r.samples.where((s) => s.ox == hit.$1 && s.oy == hit.$2);
            if (s.isEmpty) continue;
            final seed = chain.mapNorm(
              chain.pxToNorm(GeoSpace.output, frame.centerOf(hit.$1, hit.$2)),
              from: GeoSpace.output,
              to: GeoSpace.canonical,
            )!;
            final err = chain.normToPx(GeoSpace.canonical, seed).distanceTo(s.first.s);
            if (err > _tol(crop)) {
              bad.add('点击 $hit 显示 ${s.first.s}，种子落在 $seed，偏差 ${err.toStringAsFixed(1)}px');
            }
          }
          expect(bad, isEmpty, reason: bad.join('\n'));
        });

        test('选区栅格经链采样后覆盖输出中同一块内容（${_desc(crop)}）', () async {
          final r = await _render(crop);
          final chain = chainOf(crop);
          // 半分辨率的源空间选区：源像素 [10,40)×[8,30)
          const bw = kW ~/ 2, bh = kH ~/ 2;
          final base = Uint8List(bw * bh);
          bool inSel(Vec2 p) => p.x >= 10 && p.x < 40 && p.y >= 8 && p.y < 30;
          final baseFrame = chain.frameOf(GeoSpace.canonical, bw, bh);
          for (int y = 0; y < bh; y++) {
            for (int x = 0; x < bw; x++) {
              if (inSel(baseFrame.centerOf(x, y))) base[y * bw + x] = 255;
            }
          }
          final tex = await rasterizeBrushMask(
            BrushMask(
              baseRaster: base,
              baseW: bw,
              baseH: bh,
              baseGuideSpace: RasterGuideSpace.source,
            ),
            r.outW,
            r.outH,
            geometry: chain,
          );
          final mpx = await _readRgba(tex);
          tex.dispose();
          int agree = 0, total = 0;
          const d = [Vec2(-2, -2), Vec2(2, 2), Vec2(-2, 2), Vec2(2, -2)];
          for (final s in r.samples) {
            final inner = d.every((e) => inSel(s.s + e));
            final outer = d.every((e) => !inSel(s.s + e));
            if (!inner && !outer) continue;
            total++;
            if ((mpx[(s.oy * r.outW + s.ox) * 4] > 127) == inner) agree++;
          }
          expect(agree / total, greaterThan(0.98), reason: '一致率 $agree/$total');
        });
      }
    }
  });

  group('组合效应：种子 + 选区采样，点 A 得到 A，不是对称位置的 B', () {
    bool inA(Vec2 p) => p.x >= 14 && p.x < 34 && p.y >= 12 && p.y < 20;
    bool inB(Vec2 p) => p.x >= 93 && p.x < 99 && p.y >= 52 && p.y < 76;
    for (final o in [0, 1, 2, 3]) {
      final crop = CropParams(orientation: o);
      test('点击物体 A 后蒙版覆盖的是 A（${_desc(crop)}）', () async {
        final r = await _render(crop);
        final chain = chainOf(crop);
        final frame = chain.frameOf(GeoSpace.output, r.outW, r.outH);
        final hit = r.samples.firstWhere((s) => s.s == const Vec2(24.5, 16.5));
        final seed = chain.normToPx(
          GeoSpace.canonical,
          chain.mapNorm(
            chain.pxToNorm(GeoSpace.output, frame.centerOf(hit.ox, hit.oy)),
            from: GeoSpace.output,
            to: GeoSpace.canonical,
          )!,
        );
        final seedOn = inA(seed) ? 'A' : (inB(seed) ? 'B' : '背景');
        bool inSel(Vec2 p) => switch (seedOn) {
          'A' => inA(p),
          'B' => inB(p),
          _ => false,
        };
        final baseFrame = chain.frameOf(GeoSpace.canonical, kW, kH);
        final base = Uint8List(kW * kH);
        for (int y = 0; y < kH; y++) {
          for (int x = 0; x < kW; x++) {
            if (inSel(baseFrame.centerOf(x, y))) base[y * kW + x] = 255;
          }
        }
        final tex = await rasterizeBrushMask(
          BrushMask(baseRaster: base, baseW: kW, baseH: kH),
          r.outW,
          r.outH,
          geometry: chain,
        );
        final mpx = await _readRgba(tex);
        tex.dispose();
        int aCovered = 0, aTotal = 0, outsideMasked = 0;
        const d = [Vec2(-2, -2), Vec2(2, 2), Vec2(-2, 2), Vec2(2, -2)];
        for (final s in r.samples) {
          final m = mpx[(s.oy * r.outW + s.ox) * 4] > 127;
          if (d.every((e) => inA(s.s + e))) {
            aTotal++;
            if (m) aCovered++;
          } else if (d.every((e) => !inA(s.s + e)) && m) {
            outsideMasked++;
          }
        }
        expect(
          seedOn == 'A' && aCovered == aTotal && outsideMasked == 0,
          isTrue,
          reason: '种子落在 $seedOn；A 内覆盖 $aCovered/$aTotal；A 外误覆盖 $outsideMasked',
        );
      });
    }
  });

  group('笔画进行中的 overlay：已合成部分与未合成 mark 画在同一位置', () {
    for (final o in [0, 1]) {
      final crop = CropParams(orientation: o);
      test('Canvas 矩阵与点映射一致（${_desc(crop)}）', () async {
        final chain = chainOf(crop);
        final out = chain.sizeOf(GeoSpace.output);
        final view = ChainView(chain, out, GeoSpace.lensCorrected);
        final screen = ui.Offset(0.25 * out.width, 0.30 * out.height);
        final m = view.displayToSpaceNorm(screen)!;
        final pending = view.spaceNormToDisplay(m)!;
        final dot = await _dotImage(
          chain.normToPx(GeoSpace.lensCorrected, Vec2.fromOffset(m)),
          3,
        );
        final rec = ui.PictureRecorder();
        ui.Canvas(rec)
          ..transform(view.imageToDisplayMatrix(dot.width, dot.height)!.storage)
          ..drawImage(dot, ui.Offset.zero, ui.Paint());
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

  group('选区栅格的像素中心约定（RasterFrame）', () {
    test('180° 旋转下单列选区仍是单列、值为 255', () async {
      const crop = CropParams(orientation: 2);
      final base = Uint8List(kW * kH);
      for (int y = 0; y < kH; y++) {
        base[y * kW + 40] = 255;
      }
      final tex = await rasterizeBrushMask(
        BrushMask(baseRaster: base, baseW: kW, baseH: kH),
        kW,
        kH,
        geometry: chainOf(crop),
      );
      final px = await _readRgba(tex);
      tex.dispose();
      const y = kH ~/ 2;
      final row = [for (int x = 77; x <= 81; x++) px[(y * kW + x) * 4]];
      expect(row, [0, 0, 255, 0, 0], reason: '输出列 77..81 的蒙版值：$row');
    });
  });
}
