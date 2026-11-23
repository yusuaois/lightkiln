// 降噪按 shader 审计 Q8 改写之后的绝对语义（阶段 6 子步骤 e）。设备上也跑（设备套件的 develop 组）。
//
// ① 颜色降噪的残余没有稀疏取样的网格：平坦的灰 + 逐像素的色噪，颜色 100。旧算法 7×7 个点、步长 = 半径 / 3、最近邻取样，
//    核是一把梳子，0.2–0.5 周 / 像素的色噪留下约 4% 的功率（实测 Cb 4.19%、Cr 3.83%）；新的在 L0 的 4×4 上求、稠密的
//    离散高斯（0.06%）。
// ② 彩色边缘不渗：低分辨率上的双边和上采样都按亮度引导。绿 | 灰蓝（亮度差 0.13）的竖边（不对齐 4 像素网格），色度的
//    10%–90% 过渡宽度：旧的 6 px，新的 3 px（跨在边上的那一个 4×4 块里两边的颜色混在一起）；只按色度差的低分辨率
//    双边是 8 px（颜色 60 时值域 σ 比两边的色度差还大）。
// ③ 平滑的色度渐变上没有台阶：低分辨率的色度按 12 位存；8 位的 Cb 一级约等于 B 通道的 1.86 级，渐变上会出 2 级的台阶。
// 跨 LOD 的一致性在 consistency_test ③（噪声量 ±20%、边缘陡度 ±10%）。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/image_metrics.dart';
import '../../helpers/render_helpers.dart';

/// YCbCr（BT.709，编码值，Cb / Cr 偏移 0）→ RGB
List<double> _rgb(double y, double cb, double cr) {
  final r = y + cr / 0.6350;
  final b = y + cb / 0.5389;
  final g = (y - 0.2126 * r - 0.0722 * b) / 0.7152;
  return [r, g, b];
}

Future<ui.Image> _image(int w, int h, List<double> Function(int x, int y) f) {
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final c = f(x, y);
      final o = (y * w + x) * 4;
      for (var i = 0; i < 3; i++) {
        px[o + i] = (c[i] * 255).round().clamp(0, 255);
      }
      px[o + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Rgba8> _rgba(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return Rgba8(bd!.buffer.asUint8List(), image.width, image.height);
}

double _y(Rgba8 a, int x, int y) => 0.2126 * a.at(x, y, 0) + 0.7152 * a.at(x, y, 1) + 0.0722 * a.at(x, y, 2);
double _cb(Rgba8 a, int x, int y) => (a.at(x, y, 2) - _y(a, x, y)) * 0.5389;
double _cr(Rgba8 a, int x, int y) => (a.at(x, y, 0) - _y(a, x, y)) * 0.6350;

double _gauss(math.Random r) {
  var t = 0.0;
  for (var i = 0; i < 12; i++) {
    t += r.nextDouble();
  }
  return t - 6;
}

/// 一维功率谱（每行去均值后的 DFT，按行平均）在 [lo, hi] 周 / 像素之间的总和
double _bandPower(List<List<double>> rows, double lo, double hi) {
  final n = rows.first.length;
  var total = 0.0;
  for (var k = 1; k <= n ~/ 2; k++) {
    final f = k / n;
    if (f < lo || f > hi) continue;
    for (final row in rows) {
      final m = row.reduce((a, b) => a + b) / n;
      var re = 0.0, im = 0.0;
      for (var x = 0; x < n; x++) {
        final a = 2 * math.pi * k * x / n;
        re += (row[x] - m) * math.cos(a);
        im -= (row[x] - m) * math.sin(a);
      }
      total += re * re + im * im;
    }
  }
  return total;
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  Future<(Rgba8, Rgba8)> denoise(ui.Image src, DevelopParams d) async {
    final info = SourceInfo(src.width, src.height);
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: EditDocument(source: info, develop: d),
        purpose: DocPurpose.export,
        source: CanonicalSource(src, info),
      ),
    );
    try {
      return (await _rgba(r.image), await _rgba(src));
    } finally {
      r.dispose();
    }
  }

  test('① 颜色降噪的残余没有稀疏取样的网格', () async {
    const w = 256, h = 128;
    final rnd = math.Random(7);
    final src = await _image(w, h, (x, y) => _rgb(0.5, 0.03 * _gauss(rnd), 0.03 * _gauss(rnd)));
    // 颜色 100：新旧的混合比例都是 1，只比核本身
    final (out, inp) = await denoise(src, const DevelopParams(denoiseColor: 100));
    src.dispose();
    List<List<double>> rows(Rgba8 a, double Function(Rgba8, int, int) ch) => [
      for (var y = 16; y < h - 16; y += 2) [for (var x = 0; x < w; x++) ch(a, x, y)],
    ];
    final ratios = <double>[];
    for (final ch in [_cb, _cr]) {
      final hfIn = _bandPower(rows(inp, ch), 0.2, 0.5), hfOut = _bandPower(rows(out, ch), 0.2, 0.5);
      ratios.add(hfOut / hfIn);
    }
    // ignore: avoid_print
    print('① 0.2–0.5 周 / 像素的色噪残余功率：Cb ${(ratios[0] * 100).toStringAsFixed(2)}%，Cr ${(ratios[1] * 100).toStringAsFixed(2)}%');
    for (final r in ratios) {
      expect(r, lessThan(0.005));
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('② 彩色边缘不渗：色度的过渡宽度', () async {
    const w = 256, h = 96, edge = 129;
    final rnd = math.Random(9);
    final src = await _image(w, h, (x, y) {
      final base = x < edge ? [0.25, 0.50, 0.20] : [0.55, 0.55, 0.65];
      return [for (final v in base) v + 0.01 * _gauss(rnd)];
    });
    final (out, _) = await denoise(src, const DevelopParams(denoiseColor: 60));
    src.dispose();
    // 每列的 Cb、Cr 按行平均（噪声平均掉），量 10%–90% 的宽度
    double width(double Function(Rgba8, int, int) ch) {
      final col = [
        for (var x = 0; x < w; x++) [for (var y = 8; y < h - 8; y++) ch(out, x, y)].reduce((a, b) => a + b) / (h - 16),
      ];
      final a = col.sublist(edge - 40, edge - 20).reduce((p, q) => p + q) / 20;
      final b = col.sublist(edge + 20, edge + 40).reduce((p, q) => p + q) / 20;
      int? first, last;
      for (var x = edge - 20; x < edge + 20; x++) {
        final t = (col[x] - a) / (b - a);
        if (t > 0.1 && t < 0.9) {
          first ??= x;
          last = x;
        }
      }
      return first == null ? 0 : (last! - first + 1).toDouble();
    }

    final wCb = width(_cb), wCr = width(_cr);
    // ignore: avoid_print
    print('② 色度 10%–90% 的过渡宽度：Cb $wCb px，Cr $wCr px');
    expect(wCb, lessThanOrEqualTo(3));
    expect(wCr, lessThanOrEqualTo(3));
  });

  test('③ 平滑的色度渐变上没有台阶', () async {
    const w = 512, h = 16;
    // 亮度 0.35 不变，Cb 从 −0.05 到 +0.05、Cr 从 +0.04 到 −0.04
    final src = await _image(w, h, (x, y) => _rgb(0.35, -0.05 + 0.1 * x / w, 0.04 - 0.08 * x / w));
    // 关着抖动量（四舍五入）：查的是降噪本身不产生台阶。开着抖动（产品的做法）时相邻两个像素各自随机取整，
    // 差可以再多 1 级——那是噪声，不是台阶（色带的判据在 dither_test ④）
    debugDisableDither = true;
    addTearDown(() => debugDisableDither = false);
    final (out, inp) = await denoise(src, const DevelopParams(denoiseColor: 60));
    debugDisableDither = false;
    final (dithered, _) = await denoise(src, const DevelopParams(denoiseColor: 60));
    src.dispose();
    var maxStep = 0, maxStepIn = 0, maxStepDithered = 0;
    for (var x = 24; x < w - 24; x++) {
      for (var c = 0; c < 3; c++) {
        maxStep = math.max(maxStep, (out.at(x + 1, h ~/ 2, c) - out.at(x, h ~/ 2, c)).abs());
        maxStepIn = math.max(maxStepIn, (inp.at(x + 1, h ~/ 2, c) - inp.at(x, h ~/ 2, c)).abs());
        maxStepDithered = math.max(maxStepDithered, (dithered.at(x + 1, h ~/ 2, c) - dithered.at(x, h ~/ 2, c)).abs());
      }
    }
    // ignore: avoid_print
    print('③ 相邻像素的最大差：输入 $maxStepIn 级，输出 $maxStep 级（开着抖动 $maxStepDithered 级）');
    expect(maxStep, lessThanOrEqualTo(math.max(1, maxStepIn)));
    expect(maxStepDithered, lessThanOrEqualTo(math.max(1, maxStepIn) + 1));
  });
}
