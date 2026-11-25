// 锐化的两个 pass 逐步对 Dart 里按浮点算的参照（阶段 7a 之前的核查；设备套件的 develop 组）。
//
// 为什么要有这一组：`sharpen_test.dart` 量的是性质（只改亮度、过冲有上界、频率响应），`tile_seam_test` 比的是
// 同一台设备上的两次渲染。2304FPN6DC（Adreno 740）的 GPU 编译器会把一种合法的窗口循环算错、不报错
// （docs/plan/spikes/S13.md），同一台设备上两条路错得一样时那两类测试查不出来。`sharpen.frag` 的 3×3 晕边限制
// 是产品 shader 里唯一一处计数器从负数起的循环，这里把它的结果对着参照逐个像素核对：
//
// ① `sharpen_blur.frag`（亮度的水平模糊，16 位拆进两个字节）≡ Dart 的参照，最多差 1 个码（65535 分之一）。
// ② `sharpen.frag` 对「读回的 ① 的结果 + 源图」在 Dart 里算的参照：输出离参照（取整之前的值）不超过
//    0.5 + [_unormSlack] 级——也就是只在取整边界附近才允许差 1 级；执行器走产品路径渲染出来的与这里直接绑定
//    uniform 画出来的逐位相同。
// ③ 3×3 的循环单独、精确地对：灰度噪声图，把晕边限制的 L 压到下限（1e-4，远小于 1 级）、数量调得很大，
//    这时被限制的像素的输出**恰好是 3×3 邻域里灰度的整数最大值 / 最小值**——没有容差。九个位置中每一个
//    都要在足够多的像素上是「唯一的最大 / 最小值所在」（少算、多算、算错任何一次迭代，这些像素就不对）。
//
// 参照用 double 算，uniform 先舍入成 float32（shader 收到的就是 float32）。① 的 16 位是 shader 自己取整的
// （floor(v·65535 + 0.5)），float32 与 double 的差别只会让恰好落在取整边界上的值差一个码。② 的输出是连续的
// 浮点数，由 GPU 转成 8 位：手机（Adreno 740）、平板（Adreno 730）、主机上与参照 0 个像素不同；开发机的
// Windows GPU（ANGLE / D3D11）上约 8% 的像素差 1 级。那不是 shader 算错：用只输出已知数值的探针量过
// （docs/plan/spikes/S13.md「7a 之前的核查」），主机和手机恰好在小数 0.5 处进位，这块 Windows GPU 上小数到
// 0.6225 仍可能被舍掉（门槛随级变，中位数约 0.53；D3D 的规范允许 float → UNORM 有 0.6 个单位的误差）。
// `sharpen.frag` 不自己量化，所以这里的判据是「输出离取整
// 之前的参照值不超过 0.5 + [_unormSlack] 级」，不是一个比例。③ 里结果离整数级只有 0.03 级，没有边界，是精确的。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/detail_kernels.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/graph/v2/passes.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/render_helpers.dart';

double _f32(double v) => (Float32List(1)..[0] = v)[0];

/// GPU 把浮点输出转成 8 位时在取整边界两侧允许的余量（级）：开发机的 Windows GPU 实测到 0.1225，别的后端是 0
const double _unormSlack = 0.13;

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 一次锐化的参数（已经是 shader 的 uniform 的含义）
typedef _Params = ({double gain, double radius, double masking, double haloBase, double haloRel});

/// Dart 的参照：与 `sharpen_blur.frag` / `sharpen.frag` 逐句对应，整层一块（uInRect = uBlurRect = uValidRect = 整层）
final class _Ref {
  final Uint8List src;
  final int w, h;
  final List<double> half;
  final int taps;

  _Ref(this.src, this.w, this.h, double radius)
    : half = [for (final v in sharpenKernel(radius, 1).half) _f32(v)],
      taps = sharpenKernel(radius, 1).taps;

  int _cx(int x) => x < 0 ? 0 : (x >= w ? w - 1 : x);
  int _cy(int y) => y < 0 ? 0 : (y >= h ? h - 1 : y);

  /// 钳到层内之后的下标处的通道值（0..1）
  double ch(int x, int y, int c) => src[(_cy(y) * w + _cx(x)) * 4 + c] / 255.0;

  double luma(int x, int y) => 0.2126 * ch(x, y, 0) + 0.7152 * ch(x, y, 1) + 0.0722 * ch(x, y, 2);

  /// `sharpen_blur.frag`：每个像素的 n = round(水平模糊后的亮度 · 65535)
  Int32List blurCodes() {
    final out = Int32List(w * h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        var acc = half[0] * luma(x, y);
        for (var i = 1; i <= taps; i++) {
          acc += half[i] * (luma(x - i, y) + luma(x + i, y));
        }
        out[y * w + x] = (acc.clamp(0.0, 1.0) * 65535.0 + 0.5).floor();
      }
    }
    return out;
  }

  /// `sampleLuma`：层的像素位置 (px, py) 处亮度的双线性插值
  double _sampleLuma(double px, double py) {
    final ux = px.clamp(0.5, math.max(w - 0.5, 0.5)) - 0.5;
    final uy = py.clamp(0.5, math.max(h - 0.5, 0.5)) - 0.5;
    final x0 = ux.floor(), y0 = uy.floor();
    final fx = ux - x0, fy = uy - y0;
    final x1 = math.min(x0 + 1, math.max(w - 1, 0)), y1 = math.min(y0 + 1, math.max(h - 1, 0));
    final t00 = luma(x0, y0), t10 = luma(x1, y0), t01 = luma(x0, y1), t11 = luma(x1, y1);
    double mix(double a, double b, double t) => a + (b - a) * t;
    return mix(mix(t00, t10, fx), mix(t01, t11, fx), fy);
  }

  /// 3×3 邻域亮度的最小 / 最大值。[skip] 给出时不算那一个位置（测试自己用：看少算一次迭代会不会被发现）
  (double, double) range3(int x, int y, {(int, int)? skip}) {
    var mn = luma(x, y), mx = mn;
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        if (skip != null && skip.$1 == dx && skip.$2 == dy) continue;
        final v = luma(x + dx, y + dy);
        mn = math.min(mn, v);
        mx = math.max(mx, v);
      }
    }
    return (mn, mx);
  }

  /// `sharpen.frag` 在 (x, y) 处限制之前的亮度 ys（[blur] 是读回的 ① 的码）
  double ysAt(int x, int y, Int32List blur, _Params p) {
    double fb(int yy) => blur[_cy(yy) * w + x] / 65535.0;
    var b = half[0] * fb(y);
    for (var i = 1; i <= taps; i++) {
      b += half[i] * (fb(y - i) + fb(y + i));
    }
    final yv = luma(x, y);
    final detail = yv - b;
    final r = math.max(p.radius, 0.0);
    final cx = x + 0.5, cy = y + 0.5;
    final gx = _sampleLuma(cx + r, cy) - _sampleLuma(cx - r, cy);
    final gy = _sampleLuma(cx, cy + r) - _sampleLuma(cx, cy - r);
    final grad = math.sqrt(gx * gx + gy * gy);
    final e1 = math.max(1.0 + (0.15 - 1.0) * p.masking, 1e-3);
    final t = (grad / e1).clamp(0.0, 1.0);
    final edge = t * t * (3 - 2 * t);
    final mask = 1.0 + (edge - 1.0) * p.masking;
    return yv + p.gain * detail * mask;
  }

  /// `sharpen.frag` 的输出（三个通道，0..1，取整之前）
  List<double> outAt(int x, int y, Int32List blur, _Params p) {
    final yv = luma(x, y);
    var ys = ysAt(x, y, blur, p);
    final (mn, mx) = range3(x, y);
    final lim = math.max(p.haloBase + p.haloRel * (mx - mn), 1e-4);
    if (ys > mx) {
      final e = ys - mx;
      ys = mx + e * lim / (e + lim);
    } else if (ys < mn) {
      final e = mn - ys;
      ys = mn - e * lim / (e + lim);
    }
    return [for (var c = 0; c < 3; c++) (ch(x, y, c) + (ys - yv)).clamp(0.0, 1.0)];
  }
}

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());
  tearDown(() => debugSharpenHaloLimit = null);

  /// 直接绑定 uniform 跑两个 pass（整层一块，与 `DocRenderExecutor._sharpen` 的绑定相同），返回两步各自的字节
  Future<({Uint8List blur, Uint8List out})> runPasses(ui.Image src, _Params p) async {
    final w = src.width, h = src.height;
    final rect = TileRect(0, 0, w, h);
    final kernel = sharpenKernel(p.radius, 1);
    void common(NamedUniforms u) {
      u.vec4('uInRect', 0, 0, w.toDouble(), h.toDouble());
      u.vec4('uValidRect', 0, 0, w.toDouble(), h.toDouble());
      u.vec4Array('uKernel', kernel.half);
      u.float('uTaps', kernel.taps.toDouble());
      u.sampler('uImage', src);
    }

    final b = NamedUniforms.of(shaders, ShaderId.sharpenBlur);
    common(b);
    b.debugExpectAll(shaderUniformNames[ShaderId.sharpenBlur]!);
    final blur = await passToRect(b, rect);
    try {
      final u = NamedUniforms.of(shaders, ShaderId.sharpen);
      common(u);
      u.vec4('uBlurRect', 0, 0, w.toDouble(), h.toDouble());
      u.float('uAmount', p.gain);
      u.float('uRadius', p.radius);
      u.float('uMasking', p.masking);
      u.vec2('uHalo', p.haloBase, p.haloRel);
      u.sampler('uBlur', blur);
      u.debugExpectAll(shaderUniformNames[ShaderId.sharpen]!);
      final out = await passToRect(u, rect);
      try {
        return (blur: await _bytes(blur), out: await _bytes(out));
      } finally {
        out.dispose();
      }
    } finally {
      blur.dispose();
    }
  }

  Int32List codesOf(Uint8List blurBytes) =>
      Int32List.fromList([for (var i = 0; i < blurBytes.length; i += 4) blurBytes[i] * 256 + blurBytes[i + 1]]);

  /// 彩色的测试图：左边平滑渐变 + 弱噪声，中间色块（硬边），右边满幅噪声——掩蔽、梯度、晕边限制都用得上
  Uint8List colourSource(int w, int h) {
    final rnd = math.Random(20261124);
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final o = (y * w + x) * 4;
        for (var c = 0; c < 3; c++) {
          double v;
          if (x < w ~/ 3) {
            v = 0.25 + 0.5 * x / (w / 3) + 0.2 * (y / h - 0.5) * (c - 1) + (rnd.nextDouble() - 0.5) * 0.04;
          } else if (x < 2 * w ~/ 3) {
            final cell = ((x ~/ 7) * 31 + (y ~/ 5) * 17 + c * 5) % 11;
            v = 0.08 + 0.084 * cell;
          } else {
            v = rnd.nextDouble();
          }
          px[o + c] = (v.clamp(0.0, 1.0) * 255).round();
        }
        px[o + 3] = 255;
      }
    }
    return px;
  }

  for (final radius in [2.0, 2.6]) {
    test('①② 半径 $radius：两个 pass 逐步对 Dart 的参照；执行器的结果与直接绑定的逐位相同', () async {
      const w = 168, h = 120;
      final px = colourSource(w, h);
      final src = await _toImage(px, w, h);
      final p = (
        gain: _f32(sharpenGain(1.0)),
        radius: _f32(radius),
        masking: _f32(0.4),
        haloBase: _f32(kSharpenHaloLimit.base),
        haloRel: _f32(kSharpenHaloLimit.rel),
      );
      final got = await runPasses(src, p);
      final ref = _Ref(px, w, h, radius);

      // ① 水平模糊
      final want = ref.blurCodes();
      final codes = codesOf(got.blur);
      var off1 = 0, worst = 0;
      for (var i = 0; i < w * h; i++) {
        final d = (codes[i] - want[i]).abs();
        if (d > 0) off1++;
        worst = math.max(worst, d);
      }
      // ignore: avoid_print
      print('① 半径 $radius：水平模糊 ${w * h} 个像素，与参照不同的 $off1 个，最多差 $worst 个码（65535 分之一）');
      expect(worst, lessThanOrEqualTo(1), reason: '水平模糊对参照最多只应差在取整边界上');
      expect(off1, lessThan(w * h * 0.02));

      // ② 锐化：参照从读回的 ① 的码算
      var d1 = 0, changed = 0;
      var farthest = 0.0; // 输出离取整之前的参照值最远多少级（精确取整时 ≤ 0.5）
      String? first;
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final o = ref.outAt(x, y, codes, p);
          var pixelOff = false;
          for (var c = 0; c < 3; c++) {
            final v = o[c] * 255.0;
            final gotC = got.out[(y * w + x) * 4 + c];
            if (gotC != (v + 0.5).floor()) pixelOff = true;
            final d = (gotC - v).abs();
            if (d > farthest) farthest = d;
            if (d > 0.5 + _unormSlack) first ??= '($x, $y) 通道 $c：输出 $gotC，参照 ${v.toStringAsFixed(3)}';
            if (gotC != px[(y * w + x) * 4 + c]) changed++;
          }
          if (pixelOff) d1++;
        }
      }
      // ignore: avoid_print
      print(
        '② 半径 $radius：锐化与取整后的参照不同的像素 $d1 个（共 ${w * h}）；输出离取整之前的参照最远 '
        '${farthest.toStringAsFixed(3)} 级（精确取整 ≤ 0.5）；被锐化改动的通道值 $changed 个',
      );
      expect(changed, greaterThan(w * h), reason: '锐化应当改动大部分像素（否则这一条什么都没有量）');
      expect(first, isNull, reason: '锐化的输出只应在 8 位取整的边界附近与参照差 1 级：$first');

      // 产品路径（执行器）≡ 这里直接绑定的
      const info = SourceInfo(w, h);
      final r = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: EditDocument(
            source: info,
            develop: DevelopParams(sharpenAmount: 100, sharpenRadius: radius, sharpenMasking: 40),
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
        expect(diff, 0, reason: '执行器渲染的锐化与直接绑定 uniform 画的应当逐位相同');
      } finally {
        r.dispose();
        src.dispose();
      }
    });
  }

  test('③ 3×3 晕边限制的循环：被限制的像素恰好等于邻域的整数最大 / 最小值，九个位置都起作用', () async {
    const w = 168, h = 120;
    final rnd = math.Random(7);
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      final v = rnd.nextInt(256);
      px[i * 4] = v;
      px[i * 4 + 1] = v;
      px[i * 4 + 2] = v;
      px[i * 4 + 3] = 255;
    }
    final src = await _toImage(px, w, h);
    // L 压到下限 1e-4（0.03 级）；数量很大：几乎每个像素都被限制到邻域的最大 / 最小值上
    final p = (gain: 64.0, radius: 1.0, masking: 0.0, haloBase: 0.0, haloRel: 0.0);
    final got = await runPasses(src, p);
    src.dispose();
    final ref = _Ref(px, w, h, 1.0);
    final codes = codesOf(got.blur);

    int gray(int x, int y) => px[(y.clamp(0, h - 1) * w + x.clamp(0, w - 1)) * 4];
    // 每个位置（dy + 1）·3 +（dx + 1）上，「唯一的最大 / 最小值在这里、并且输出被限制到它」的像素数
    final decidesMax = List<int>.filled(9, 0), decidesMin = List<int>.filled(9, 0);
    var hi = 0, lo = 0, between = 0, wrong = 0, worstBetween = 0;
    String? first;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        var mn = 255, mx = 0, atMax = -1, atMin = -1, nMax = 0, nMin = 0;
        for (var dy = -1; dy <= 1; dy++) {
          for (var dx = -1; dx <= 1; dx++) {
            final v = gray(x + dx, y + dy);
            final k = (dy + 1) * 3 + dx + 1;
            if (v > mx) {
              mx = v;
              atMax = k;
              nMax = 1;
            } else if (v == mx) {
              nMax++;
            }
            if (v < mn) {
              mn = v;
              atMin = k;
              nMin = 1;
            } else if (v == mn) {
              nMin++;
            }
          }
        }
        final ys = ref.ysAt(x, y, codes, p);
        final o = (y * w + x) * 4;
        final g = got.out[o];
        expect(got.out[o + 1], g);
        expect(got.out[o + 2], g, reason: '灰度图锐化后仍是灰度');
        // 限制是连续的：ys 刚好在范围边上时，限制前后都取整到同一级，不需要余量之外的分类
        if (ys >= mx / 255.0 - 1e-5) {
          hi++;
          if (g != mx) {
            wrong++;
            first ??= '($x, $y)：输出 $g，3×3 的最大值 $mx';
          } else if (nMax == 1) {
            decidesMax[atMax]++;
          }
        } else if (ys <= mn / 255.0 + 1e-5) {
          lo++;
          if (g != mn) {
            wrong++;
            first ??= '($x, $y)：输出 $g，3×3 的最小值 $mn';
          } else if (nMin == 1) {
            decidesMin[atMin]++;
          }
        } else {
          between++;
          worstBetween = math.max(worstBetween, (g - (ys * 255.0 + 0.5).floor()).abs());
        }
      }
    }
    // ignore: avoid_print
    print(
      '③ ${w * h} 个像素：限制到最大值 $hi、最小值 $lo、没被限制 $between（对参照最多差 $worstBetween 级）；'
      '不等于整数最大 / 最小值的 $wrong 个${first == null ? '' : '，第一个 $first'}；'
      '各位置唯一决定最大值的像素数 $decidesMax，最小值 $decidesMin',
    );
    expect(wrong, 0, reason: '3×3 的循环算出的范围与整数的最大 / 最小值不符：$first');
    expect(worstBetween, lessThanOrEqualTo(1));
    expect(hi + lo, greaterThan(w * h * 0.9), reason: '这一条靠被限制的像素来量，应当占绝大多数');
    for (var k = 0; k < 9; k++) {
      expect(decidesMax[k], greaterThan(300), reason: '位置 $k 很少决定最大值：这一次迭代没有被量到');
      expect(decidesMin[k], greaterThan(300), reason: '位置 $k 很少决定最小值：这一次迭代没有被量到');
    }

    // 这组数据查得出「少算一次迭代」：参照里去掉任何一个邻居，都有上百个像素的结果要变
    for (var k = 0; k < 9; k++) {
      if (k == 4) continue; // 中心是初值，循环里少算它不改变结果
      final skip = (k % 3 - 1, k ~/ 3 - 1);
      var moved = 0;
      for (var y = 1; y < h - 1; y++) {
        for (var x = 1; x < w - 1; x++) {
          final (mn0, mx0) = ref.range3(x, y);
          final (mn1, mx1) = ref.range3(x, y, skip: skip);
          if (mn0 != mn1 || mx0 != mx1) moved++;
        }
      }
      expect(moved, greaterThan(1000), reason: '去掉位置 $k 之后范围变了的像素太少');
    }
  });
}
