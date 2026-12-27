// The two passes of sharpen step by step against a floating-point reference in Dart (develop group
// of the device suite). `sharpen_test.dart` measures properties and `tile_seam_test` compares two
// renders on one device; neither can detect a GPU compiler that miscompiles a valid window loop in
// the same way everywhere. The 3×3 halo limit in `sharpen.frag` is a loop whose counter starts
// below zero.
//
// - `sharpen_blur.frag` (horizontal blur of the luma, 16 bits split into two bytes) matches the
//   reference within 1 code (1/65535).
// - `sharpen.frag` against a reference computed from the blur **read back** and the source: at most
//   0.5 + [_unormSlack] levels from the unrounded value. The render of the executor matches the
//   passes bound here bit for bit.
// - The 3×3 loop alone, exactly: on gray noise with the halo limit L at its minimum (1e-4, far
//   below a level) and a very large amount, a limited pixel is **exactly the integer maximum or
//   minimum of its 3×3 neighborhood**. Each of the nine positions must be the only maximum or
//   minimum for enough pixels, so that an iteration that is missing, extra or wrong shows up.
//
// The reference uses double, with uniforms rounded to float32 as the shader gets them. The shader
// rounds the blur to 16 bits itself (floor(v·65535 + 0.5)), so float32 matters only for values on a
// rounding boundary. `sharpen.frag` does not quantize; the GPU converts its output to 8 bits, and
// D3D allows an error of 0.6 units there, hence the slack. In the test of the 3×3 loop results are
// only 0.03 levels from an integer, so it is exact.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/detail_kernels.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/named_uniforms.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/render_helpers.dart';

double _f32(double v) => (Float32List(1)..[0] = v)[0];

/// Margin in levels on both sides of a rounding boundary when the GPU converts float output to 8
/// bits.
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

/// Parameters of one sharpen, with the meaning of the shader uniforms.
typedef _Params = ({double gain, double radius, double masking, double haloBase, double haloRel});

/// Dart reference that follows `sharpen_blur.frag` and `sharpen.frag` statement by statement, on
/// the whole layer at once (uInRect = uBlurRect = uValidRect = the layer).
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

  /// Channel value (0..1) at an index clamped to the layer.
  double ch(int x, int y, int c) => src[(_cy(y) * w + _cx(x)) * 4 + c] / 255.0;

  double luma(int x, int y) => 0.2126 * ch(x, y, 0) + 0.7152 * ch(x, y, 1) + 0.0722 * ch(x, y, 2);

  /// `sharpen_blur.frag`: n = round(horizontally blurred luma · 65535) of every pixel.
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

  /// `sampleLuma`: bilinear luma at the layer position (px, py).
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

  /// Minimum and maximum luma of the 3×3 neighborhood. [skip] leaves out one position, to check
  /// that a missing iteration is detected.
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

  /// Luma ys of `sharpen.frag` at (x, y) before the limit; [blur] has the codes read back from the
  /// blur pass.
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

  /// Output of `sharpen.frag`: three channels, 0..1, before rounding.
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

  /// Runs both passes on the whole layer with uniforms bound as in `DocRenderExecutor._sharpen`,
  /// and returns the bytes of each step.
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

  /// Color test image that exercises masking, gradients and the halo limit: smooth gradient + low
  /// noise on the left, patches with hard edges in the middle, full-range noise on the right.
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
    test('radius $radius: both passes match the Dart reference step by step; the executor matches the passes bound here bit for bit', () async {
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

      // Horizontal blur.
      final want = ref.blurCodes();
      final codes = codesOf(got.blur);
      var off1 = 0, worst = 0;
      for (var i = 0; i < w * h; i++) {
        final d = (codes[i] - want[i]).abs();
        if (d > 0) off1++;
        worst = math.max(worst, d);
      }
      // ignore: avoid_print
      print('radius $radius: horizontal blur of ${w * h} pixels, $off1 differ from the reference, by at most $worst codes (1/65535)');
      expect(worst, lessThanOrEqualTo(1), reason: 'the horizontal blur may differ from the reference only on rounding boundaries');
      expect(off1, lessThan(w * h * 0.02));

      // Sharpen, with the reference computed from the codes read back from the blur.
      var d1 = 0, changed = 0;
      var farthest = 0.0; // Largest distance in levels from the unrounded reference (≤ 0.5 with exact rounding).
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
            if (d > 0.5 + _unormSlack) first ??= '($x, $y) channel $c: output $gotC, reference ${v.toStringAsFixed(3)}';
            if (gotC != px[(y * w + x) * 4 + c]) changed++;
          }
          if (pixelOff) d1++;
        }
      }
      // ignore: avoid_print
      print(
        'radius $radius: $d1 of ${w * h} sharpened pixels differ from the rounded reference; largest distance from the unrounded one'
        ' ${farthest.toStringAsFixed(3)} levels (exact rounding ≤ 0.5); $changed channel values changed by sharpen',
      );
      expect(changed, greaterThan(w * h), reason: 'sharpen should change most pixels, otherwise this measures nothing');
      expect(first, isNull, reason: 'the output of sharpen may differ from the reference by 1 level only near 8-bit rounding boundaries: $first');

      // The product path (executor) matches the passes bound here.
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
        expect(diff, 0, reason: 'sharpen from the executor should match the directly bound passes bit for bit');
      } finally {
        r.dispose();
        src.dispose();
      }
    });
  }

  test('loop of the 3×3 halo limit: limited pixels equal the integer maximum / minimum of the neighborhood, and all nine positions matter', () async {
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
    // L is at its minimum 1e-4 (0.03 levels) and the amount is very large, so almost every pixel is
    // limited to the maximum / minimum of its neighborhood.
    final p = (gain: 64.0, radius: 1.0, masking: 0.0, haloBase: 0.0, haloRel: 0.0);
    final got = await runPasses(src, p);
    src.dispose();
    final ref = _Ref(px, w, h, 1.0);
    final codes = codesOf(got.blur);

    int gray(int x, int y) => px[(y.clamp(0, h - 1) * w + x.clamp(0, w - 1)) * 4];
    // For each position (dy + 1)·3 + (dx + 1), the number of pixels whose only maximum / minimum is
    // there and whose output is limited to it.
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
        expect(got.out[o + 2], g, reason: 'a gray image stays gray after sharpen');
        // The limit is continuous: when ys is right at the edge of the range it rounds to the same
        // level with and without the limit, so the classification needs no extra margin.
        if (ys >= mx / 255.0 - 1e-5) {
          hi++;
          if (g != mx) {
            wrong++;
            first ??= '($x, $y): output $g, 3×3 maximum $mx';
          } else if (nMax == 1) {
            decidesMax[atMax]++;
          }
        } else if (ys <= mn / 255.0 + 1e-5) {
          lo++;
          if (g != mn) {
            wrong++;
            first ??= '($x, $y): output $g, 3×3 minimum $mn';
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
      '${w * h} pixels: $hi limited to the maximum, $lo to the minimum, $between not limited (at most $worstBetween levels from the reference);'
      ' $wrong not equal to the integer maximum / minimum${first == null ? '' : ', first $first'};'
      ' pixels whose maximum is decided by each position alone $decidesMax, minimum $decidesMin',
    );
    expect(wrong, 0, reason: 'the range of the 3×3 loop does not match the integer maximum / minimum: $first');
    expect(worstBetween, lessThanOrEqualTo(1));
    expect(hi + lo, greaterThan(w * h * 0.9), reason: 'this measures limited pixels, which should be the vast majority');
    for (var k = 0; k < 9; k++) {
      expect(decidesMax[k], greaterThan(300), reason: 'position $k rarely decides the maximum: this iteration is not measured');
      expect(decidesMin[k], greaterThan(300), reason: 'position $k rarely decides the minimum: this iteration is not measured');
    }

    // This data detects a missing iteration: leaving any neighbor out of the reference changes
    // hundreds of pixels.
    for (var k = 0; k < 9; k++) {
      if (k == 4) continue; // The center is the initial value, so leaving it out of the loop changes nothing.
      final skip = (k % 3 - 1, k ~/ 3 - 1);
      var moved = 0;
      for (var y = 1; y < h - 1; y++) {
        for (var x = 1; x < w - 1; x++) {
          final (mn0, mx0) = ref.range3(x, y);
          final (mn1, mx1) = ref.range3(x, y, skip: skip);
          if (mn0 != mn1 || mx0 != mx1) moved++;
        }
      }
      expect(moved, greaterThan(1000), reason: 'too few pixels change their range without position $k');
    }
  });
}
