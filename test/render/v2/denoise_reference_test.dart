// 降噪的三个 pass 逐步对 Dart 里按浮点算的参照（阶段 7a；设备套件的 develop 组）。
//
// 为什么要有这一组：`denoise_test.dart` 量的是性质（没有网格、彩色边缘不渗、没有台阶），`denoise_from_full_test`、
// `tile_seam_test` 比的是同一台设备上的两次渲染。2304FPN6DC（Adreno 740）的 GPU 编译器会把一种窗口循环算错、不报错
// （docs/plan/spikes/S13.md），同一台设备上两条路错得一样时那两类测试查不出来。降噪的三个 shader 是产品里窗口最大的
// 循环（15×15、9×9，里面取样、按权重累加），写法是从 0 起、`break` 结束——那种写法在探针里是对的，但出错与否随周围的
// 代码变，所以每一步都对着独立的参照核对，办法与 `sharpen_reference_test.dart` 相同：
//
// A `denoise_chroma_down.frag`（f×f 块的色度、亮度平均；色度 12 位 × 2、亮度 16 位拆进字节）对 Dart 的参照；
// B `denoise_chroma.frag`（低分辨率上按亮度引导的双边）对「**读回的** A 的结果」在 Dart 里算的参照；
// C `denoise.frag`（明度双边 + 色度按亮度引导上采样 + 量化）对「读回的 B 的结果 + 源图」在 Dart 里算的参照。
// 低分辨率因子 f = 4（L0，导出和 1:1 用的）、2、1（f = 1 时没有 A，B 直接读 RGB）各跑一遍；f = 4 时再核对执行器走产品
// 路径渲染出来的与这里直接绑定 uniform 画出来的逐位相同。抖动关掉（抖动的哈希在 `dither_test` 里核对）。
//
// 容差（量到的，见各条的打印）：A、B 的结果是 shader 自己取整的 12 / 16 位的码，float32 与 double 的差别只会让恰好落在
// 取整边界上的值差 1 个码；C 也是 shader 自己量化的（`quantize8Near`），输出离取整之前的参照值不超过 0.5 + [_slack] 级。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/float32.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/detail_kernels.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/graph/v2/passes.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/render_helpers.dart';

/// C 的输出离取整之前的参照值最多可以比 0.5 级多出多少（float32、`exp` 的精度让边界附近的值取到另一边）
const double _slack = 0.05;

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

typedef _Ycc = ({double y, double cb, double cr});

/// 低分辨率层：每个像素的色度（12 位的码）和亮度（16 位的码；f = 1 时没有，B 直接读 RGB）
final class _Low {
  final int w, h;
  final Int32List cb, cr;
  final Int32List? y;
  _Low(this.w, this.h, this.cb, this.cr, this.y);
}

/// Dart 的参照：与三个 shader 逐句对应，整层一块（各个 uInRect / uChromaRect = 整层，uValidRect = 整层）
final class _Ref {
  final Uint8List src;
  final int w, h;
  final DenoisePlan plan;

  _Ref(this.src, this.w, this.h, this.plan);

  int get f => plan.factor;
  int get lw => (w + f - 1) ~/ f;
  int get lh => (h + f - 1) ~/ f;

  /// 层里下标 (x, y) 的通道值（下标先钳到层内）
  double ch(int x, int y, int c) => src[(y.clamp(0, h - 1) * w + x.clamp(0, w - 1)) * 4 + c] / 255.0;

  static double _luma(double r, double g, double b) => 0.2126 * r + 0.7152 * g + 0.0722 * b;

  double luma(int x, int y) => _luma(ch(x, y, 0), ch(x, y, 1), ch(x, y, 2));

  _Ycc ycc(int x, int y) {
    final r = ch(x, y, 0), g = ch(x, y, 1), b = ch(x, y, 2);
    final yv = _luma(r, g, b);
    return (y: yv, cb: (b - yv) * 0.5389 + 0.5, cr: (r - yv) * 0.6350 + 0.5);
  }

  static int _code(double v, int max) => (v.clamp(0.0, 1.0) * max + 0.5).floor();

  /// A：每个低分辨率像素 = 它那一块里（层内的）像素的平均
  _Low down() {
    final cb = Int32List(lw * lh), cr = Int32List(lw * lh), yy = Int32List(lw * lh);
    for (var j = 0; j < lh; j++) {
      for (var i = 0; i < lw; i++) {
        var sy = 0.0, sb = 0.0, sr = 0.0, n = 0;
        for (var dy = 0; dy < f; dy++) {
          for (var dx = 0; dx < f; dx++) {
            final x = i * f + dx, y = j * f + dy;
            if (x >= w || y >= h) continue;
            final c = ycc(x, y);
            sy += c.y;
            sb += c.cb;
            sr += c.cr;
            n++;
          }
        }
        final k = math.max(n, 1);
        cb[j * lw + i] = _code(sb / k, 4095);
        cr[j * lw + i] = _code(sr / k, 4095);
        yy[j * lw + i] = _code(sy / k, 65535);
      }
    }
    return _Low(lw, lh, cb, cr, yy);
  }

  /// B 读到的低分辨率像素：[low] 是读回的 A 的结果；f = 1 时为 null，直接从 RGB 算
  _Ycc _cell(_Low? low, int i, int j) {
    final ci = i.clamp(0, lw - 1), cj = j.clamp(0, lh - 1);
    if (low == null) return ycc(ci, cj);
    final k = cj * lw + ci;
    return (y: low.y![k] / 65535.0, cb: low.cb[k] / 4095.0, cr: low.cr[k] / 4095.0);
  }

  /// B：低分辨率上按亮度引导的双边。返回每个像素取整之前的 (Cb, Cr)（码的单位，0..4095）
  (Float64List, Float64List) chroma(_Low? low) {
    final taps = plan.chromaTaps;
    final kernel = [for (final v in plan.chromaKernel) f32(v)];
    final kc = f32Inv2Sigma2(plan.chromaSigma.chroma), kl = f32Inv2Sigma2(plan.chromaSigma.luma);
    final outB = Float64List(lw * lh), outR = Float64List(lw * lh);
    for (var j = 0; j < lh; j++) {
      for (var i = 0; i < lw; i++) {
        final c0 = _cell(low, i, j);
        var ab = 0.0, ar = 0.0, sw = 0.0;
        for (var b = 0; b <= 2 * taps; b++) {
          for (var a = 0; a <= 2 * taps; a++) {
            final c = _cell(low, i + a - taps, j + b - taps);
            final db = c.cb - c0.cb, dr = c.cr - c0.cr, dy = c.y - c0.y;
            final wgt = kernel[a] * kernel[b] * math.exp(-(db * db + dr * dr) * kc - dy * dy * kl);
            ab += c.cb * wgt;
            ar += c.cr * wgt;
            sw += wgt;
          }
        }
        outB[j * lw + i] = (sw > 0 ? ab / sw : c0.cb).clamp(0.0, 1.0) * 4095.0;
        outR[j * lw + i] = (sw > 0 ? ar / sw : c0.cr).clamp(0.0, 1.0) * 4095.0;
      }
    }
    return (outB, outR);
  }

  /// 低分辨率像素那一块中心 2×2（f = 1 时就是它自己）的平均亮度
  double _guideLuma(int ci, int cj) {
    if (f == 1) return luma(ci, cj);
    final x = ci * f + f ~/ 2 - 1, y = cj * f + f ~/ 2 - 1;
    return 0.25 * (luma(x, y) + luma(x + 1, y) + luma(x, y + 1) + luma(x + 1, y + 1));
  }

  /// C：(x, y) 处量化之前的输出（三个通道，级的单位 0..255）和「变化不到 1/8 级就原样输出」那一条用的中心像素。
  /// [low] 是读回的 B 的结果（没有颜色降噪时不读）
  List<double> outAt(int x, int y, _Low? low) {
    final c0 = ycc(x, y);
    if (!plan.hasLuma && !plan.hasColor) return [for (var c = 0; c < 3; c++) ch(x, y, c) * 255.0];
    var outY = c0.y;
    if (plan.hasLuma) {
      final taps = plan.lumaTaps;
      final kernel = [for (final v in plan.lumaKernel) f32(v)];
      final k = f32Inv2Sigma2(plan.lumaSigma);
      var acc = 0.0, sw = 0.0;
      for (var b = 0; b <= 2 * taps; b++) {
        for (var a = 0; a <= 2 * taps; a++) {
          final yv = luma(x + a - taps, y + b - taps);
          final d = yv - c0.y;
          final wgt = kernel[a] * kernel[b] * math.exp(-d * d * k);
          acc += yv * wgt;
          sw += wgt;
        }
      }
      if (sw > 0) outY = c0.y + (acc / sw - c0.y) * f32(plan.lumaMix);
    }
    var outB = c0.cb, outR = c0.cr;
    if (plan.hasColor) {
      final ux = (x + 0.5) / f - 0.5, uy = (y + 0.5) / f - 0.5;
      final i0 = ux.floor(), j0 = uy.floor();
      final fx = ux - i0, fy = uy - j0;
      final sy = math.max(f32(plan.guide.luma), 1e-4), sc = math.max(f32(plan.guide.chroma), 1e-4);
      var ab = 0.0, ar = 0.0, sw = 0.0, bb = 0.0, br = 0.0;
      for (var b = 0; b < 2; b++) {
        for (var a = 0; a < 2; a++) {
          final ci = (i0 + a).clamp(0, lw - 1), cj = (j0 + b).clamp(0, lh - 1);
          final bil = (a == 0 ? 1 - fx : fx) * (b == 0 ? 1 - fy : fy);
          final cb = low!.cb[cj * lw + ci] / 4095.0, cr = low.cr[cj * lw + ci] / 4095.0;
          final dy = c0.y - _guideLuma(ci, cj);
          final db = c0.cb - cb, dr = c0.cr - cr;
          final wgt = bil * math.exp(-dy * dy / (2 * sy * sy)) * math.exp(-(db * db + dr * dr) / (2 * sc * sc));
          ab += cb * wgt;
          ar += cr * wgt;
          sw += wgt;
          bb += cb * bil;
          br += cr * bil;
        }
      }
      final mix = f32(plan.colorMix);
      outB = c0.cb + ((sw > 1e-6 ? ab / sw : bb) - c0.cb) * mix;
      outR = c0.cr + ((sw > 1e-6 ? ar / sw : br) - c0.cr) * mix;
    }
    final r = outY + (outR - 0.5) * 1.5748;
    final b = outY + (outB - 0.5) * 1.8556;
    final g = (outY - 0.2126 * r - 0.0722 * b) / 0.7152;
    return [for (final v in [r, g, b]) v.clamp(0.0, 1.0) * 255.0];
  }
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());
  setUp(() => debugDisableDither = true);
  tearDown(() => debugDisableDither = false);

  /// 直接绑定 uniform 跑三个 pass（整层一块，与 `DocRenderExecutor._denoise` 的绑定相同），返回每一步的字节
  Future<({Uint8List? down, Uint8List? chroma, Uint8List out})> runPasses(ui.Image src, DenoisePlan plan) async {
    final w = src.width, h = src.height;
    final f = plan.factor;
    final lw = (w + f - 1) ~/ f, lh = (h + f - 1) ~/ f;
    final layer = TileRect(0, 0, w, h), low = TileRect(0, 0, lw, lh);
    ui.Image? down, chroma;
    try {
      if (plan.hasColor) {
        if (f > 1) {
          final a = NamedUniforms.of(shaders, ShaderId.denoiseChromaDown);
          a.vec4('uInRect', 0, 0, w.toDouble(), h.toDouble());
          a.vec4('uValidRect', 0, 0, w.toDouble(), h.toDouble());
          a.float('uFactor', f.toDouble());
          a.sampler('uImage', src);
          a.debugExpectAll(shaderUniformNames[ShaderId.denoiseChromaDown]!);
          down = await passToRect(a, TileRect(0, 0, 2 * lw, lh));
        }
        final b = NamedUniforms.of(shaders, ShaderId.denoiseChroma);
        b.vec4('uInRect', 0, 0, f > 1 ? lw.toDouble() : w.toDouble(), f > 1 ? lh.toDouble() : h.toDouble());
        b.vec4('uValidRect', 0, 0, lw.toDouble(), lh.toDouble());
        b.vec4Array('uKernel', plan.chromaKernel);
        b.float('uTaps', plan.chromaTaps.toDouble());
        b.vec2('uInv2s2', f32Inv2Sigma2(plan.chromaSigma.chroma), f32Inv2Sigma2(plan.chromaSigma.luma));
        b.float('uDirect', f > 1 ? 0.0 : 1.0);
        b.sampler('uImage', down ?? src);
        b.debugExpectAll(shaderUniformNames[ShaderId.denoiseChroma]!);
        chroma = await passToRect(b, low);
      }
      final u = NamedUniforms.of(shaders, ShaderId.denoise);
      u.vec4('uInRect', 0, 0, w.toDouble(), h.toDouble());
      u.vec4('uValidRect', 0, 0, w.toDouble(), h.toDouble());
      u.vec4Array('uLumaKernel', plan.lumaKernel);
      u.float('uLumaTaps', plan.lumaTaps.toDouble());
      u.float('uLumaInv2s2', f32Inv2Sigma2(plan.lumaSigma));
      u.float('uLuma', plan.lumaMix);
      u.vec4('uChromaRect', 0, 0, plan.hasColor ? lw.toDouble() : 1, plan.hasColor ? lh.toDouble() : 1);
      u.vec2('uLowSize', lw.toDouble(), lh.toDouble());
      u.float('uFactor', f.toDouble());
      u.vec2('uGuide', plan.guide.luma, plan.guide.chroma);
      u.float('uColor', plan.hasColor ? plan.colorMix : 0.0);
      bindDither(u, DitherSalt.denoise);
      u.sampler('uImage', src);
      u.sampler('uChroma', chroma ?? blankSamplerImage());
      u.debugExpectAll(shaderUniformNames[ShaderId.denoise]!);
      final out = await passToRect(u, layer);
      try {
        return (
          down: down == null ? null : await _bytes(down),
          chroma: chroma == null ? null : await _bytes(chroma),
          out: await _bytes(out),
        );
      } finally {
        out.dispose();
      }
    } finally {
      down?.dispose();
      chroma?.dispose();
    }
  }

  /// 源图：左半渐变 + 噪声，右半色块（硬边）+ 噪声。边长不是 4 的倍数：最后一列 / 行的块不满
  const w = 114, h = 81;
  Uint8List source() {
    final rnd = math.Random(29);
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final o = (y * w + x) * 4;
        for (var c = 0; c < 3; c++) {
          final base = x < w ~/ 2
              ? 0.3 + 0.4 * x / (w / 2) + 0.1 * (c - 1) * y / h
              : 0.15 + 0.07 * (((x ~/ 9) * 5 + (y ~/ 7) * 3 + c * 2) % 10);
          px[o + c] = ((base + (rnd.nextDouble() - 0.5) * 0.24).clamp(0.0, 1.0) * 255).round();
        }
        px[o + 3] = 255;
      }
    }
    return px;
  }

  int cb12(Uint8List t, int i) => t[i * 4] * 16 + (t[i * 4 + 2] >> 4);
  int cr12(Uint8List t, int i) => t[i * 4 + 1] * 16 + (t[i * 4 + 2] & 15);
  int y16(Uint8List t, int i) => t[i * 4] * 256 + t[i * 4 + 1];

  // (明度, 颜色, 规范层的缩放)：缩放 1 → f = 4（L0），2 → f = 2，4 → f = 1
  const cases = <(double, double, double)>[
    (0.6, 0.6, 1),
    (0.0, 1.0, 1),
    (1.0, 0.0, 1),
    (0.6, 0.6, 2),
    (0.6, 0.6, 4),
  ];
  for (final (luma, color, lod) in cases) {
    final name = '明度 ${(luma * 100).round()}、颜色 ${(color * 100).round()}，缩放 ${lod.round()}';
    test('$name：三个 pass 逐步对 Dart 的参照${lod == 1 ? '；执行器的结果与直接绑定的逐位相同' : ''}', () async {
      final px = source();
      final src = await _toImage(px, w, h);
      final plan = DenoisePlan.of(DocDenoiseNode(luma: luma, color: color), lod);
      expect(plan.factor, lod == 1 ? 4 : (lod == 2 ? 2 : 1));
      final got = await runPasses(src, plan);
      final ref = _Ref(px, w, h, plan);
      final lw = ref.lw, lh = ref.lh;
      final note = <String>[];

      // A：块平均
      _Low? lowA;
      if (got.down != null) {
        final want = ref.down();
        final t = got.down!;
        var off = 0, worst = 0;
        final cb = Int32List(lw * lh), cr = Int32List(lw * lh), yy = Int32List(lw * lh);
        for (var k = 0; k < lw * lh; k++) {
          cb[k] = cb12(t, 2 * k);
          cr[k] = cr12(t, 2 * k);
          yy[k] = y16(t, 2 * k + 1);
          for (final d in [(cb[k] - want.cb[k]).abs(), (cr[k] - want.cr[k]).abs(), (yy[k] - want.y![k]).abs()]) {
            if (d > 0) off++;
            worst = math.max(worst, d);
          }
        }
        note.add('A 块平均 ${lw * lh * 3} 个值，与参照不同 $off 个，最多差 $worst 个码');
        expect(worst, lessThanOrEqualTo(1), reason: 'A：块平均对参照最多只应差在取整边界上');
        expect(off, lessThan(lw * lh * 3 * 0.02));
        lowA = _Low(lw, lh, cb, cr, yy);
      } else {
        expect(plan.hasColor && plan.factor > 1, isFalse);
      }

      // B：低分辨率上的双边（参照从读回的 A 的码算）
      _Low? lowB;
      if (got.chroma != null) {
        final (wantB, wantR) = ref.chroma(lowA);
        final t = got.chroma!;
        final cb = Int32List(lw * lh), cr = Int32List(lw * lh);
        var off = 0, changed = 0;
        var farthest = 0.0;
        for (var k = 0; k < lw * lh; k++) {
          cb[k] = cb12(t, k);
          cr[k] = cr12(t, k);
          for (final (g, v) in [(cb[k], wantB[k]), (cr[k], wantR[k])]) {
            if (g != (v + 0.5).floor()) off++;
            farthest = math.max(farthest, (g - v).abs());
          }
          // 滤波确实改了东西（不然这一条什么都没有量）
          final before = lowA == null ? ref.ycc(k % lw, k ~/ lw).cb * 4095 : lowA.cb[k].toDouble();
          if ((cb[k] - before).abs() > 4) changed++;
        }
        note.add('B 双边 ${lw * lh * 2} 个值，与取整后的参照不同 $off 个，离取整之前的参照最远 ${farthest.toStringAsFixed(3)} 个码；改动超过 4 个码的像素 $changed 个');
        expect(farthest, lessThanOrEqualTo(0.5 + 0.5), reason: 'B：双边对参照最多只应差在取整边界上');
        expect(off, lessThan(lw * lh * 2 * 0.02));
        expect(changed, greaterThan(lw * lh ~/ 4));
        lowB = _Low(lw, lh, cb, cr, null);
      } else {
        expect(plan.hasColor, isFalse);
      }

      // C：明度双边 + 色度上采样 + 量化（参照从读回的 B 的码算）
      var off = 0, changed = 0;
      var farthest = 0.0;
      String? first;
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final o = ref.outAt(x, y, lowB);
          var pixelOff = false;
          for (var c = 0; c < 3; c++) {
            final g = got.out[(y * w + x) * 4 + c];
            if (g != (o[c] + 0.5).floor()) pixelOff = true;
            final d = (g - o[c]).abs();
            if (d > farthest) farthest = d;
            if (d > 0.5 + _slack) first ??= '($x, $y) 通道 $c：输出 $g，参照 ${o[c].toStringAsFixed(3)}';
            if (g != px[(y * w + x) * 4 + c]) changed++;
          }
          if (pixelOff) off++;
        }
      }
      note.add('C 输出 ${w * h} 个像素，与取整后的参照不同 $off 个，离取整之前的参照最远 ${farthest.toStringAsFixed(3)} 级；被降噪改动的通道值 $changed 个');
      // ignore: avoid_print
      print('$name（f = ${plan.factor}）：${note.join('；')}');
      expect(first, isNull, reason: 'C：输出只应在 8 位取整的边界附近与参照差 1 级：$first');
      expect(changed, greaterThan(w * h), reason: '降噪应当改动大部分像素');

      // 产品路径（执行器）≡ 这里直接绑定的（L0：f = 4）
      if (lod == 1) {
        const info = SourceInfo(w, h);
        final r = await DocRenderExecutor(shaders).render(
          DocRenderRequest(
            document: EditDocument(
              source: info,
              develop: DevelopParams(denoiseLuma: luma * 100, denoiseColor: color * 100),
            ),
            purpose: DocPurpose.export,
            source: CanonicalSource(src, info),
          ),
        );
        try {
          final viaExecutor = await _bytes(r.image);
          var diff = 0;
          for (var i = 0; i < viaExecutor.length; i++) {
            if (viaExecutor[i] != got.out[i]) diff++;
          }
          expect(diff, 0, reason: '执行器渲染的降噪与直接绑定 uniform 画的应当逐位相同');
        } finally {
          r.dispose();
        }
      }
      src.dispose();
    });
  }
}
