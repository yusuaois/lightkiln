// Properties of sharpen. Also runs on devices (develop group of the device suite).
// - Color edges: only the luma is sharpened (rgb += ΔY, which changes only Y in YCbCr), so the
//   chroma of the output equals the input and there are no colored halos.
// - Limited overshoot: at a gray step, what exceeds the luma range of the 3×3 neighborhood is
//   softly compressed to within L = 0.02 + 0.15·(max − min). More than 2 px from the edge, where
//   the neighborhood has a single luma, halos are at most 0.02 (5 levels).
// - Frequency response with the halo limit off, to measure only the linear part: with a radius of
//   2–3 px the gain of vertical stripes does not decrease with frequency and equals 1 + A·(1 −
//   H(ω)) of the kernel in Dart, so there are no side lobes.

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

import '../../helpers/image_metrics.dart';
import '../../helpers/render_helpers.dart';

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

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());
  tearDown(() => debugSharpenHaloLimit = null);

  /// Exports once (L0) and returns the pixels of the result and of the source.
  Future<(Rgba8, Rgba8)> sharpen(ui.Image src, DevelopParams d) async {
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

  test('color edges: only the luma is sharpened, the chroma stays', () async {
    const w = 256, h = 64;
    // Red | teal with a luma difference of 0.09. The second edge is dark red | light yellow, with a
    // large luma difference.
    final src = await _image(w, h, (x, y) {
      if (y < 32) return x < 128 ? [0.75, 0.20, 0.15] : [0.15, 0.45, 0.70];
      return x < 129 ? [0.45, 0.08, 0.10] : [0.95, 0.85, 0.40];
    });
    final (out, inp) = await sharpen(src, const DevelopParams(sharpenAmount: 100, sharpenRadius: 2.0));
    src.dispose();
    var maxDc = 0.0, maxDy = 0.0, clipped = 0;
    for (var y = 4; y < h - 4; y++) {
      for (var x = 4; x < w - 4; x++) {
        // Where a channel is clipped to 0 / 255 the chroma has to change, so such pixels do not
        // count (G of the dark red side is only 20 and the undershoot takes it to 0).
        if ([0, 1, 2].any((c) => out.at(x, y, c) == 0 || out.at(x, y, c) == 255)) {
          clipped++;
          continue;
        }
        maxDc = math.max(maxDc, (_cb(out, x, y) - _cb(inp, x, y)).abs());
        maxDc = math.max(maxDc, (_cr(out, x, y) - _cr(inp, x, y)).abs());
        maxDy = math.max(maxDy, (_y(out, x, y) - _y(inp, x, y)).abs());
      }
    }
    // ignore: avoid_print
    print('largest change of chroma ${maxDc.toStringAsFixed(2)} levels, of luma ${maxDy.toStringAsFixed(1)} levels, $clipped pixels with a clipped channel');
    expect(maxDy, greaterThan(8), reason: 'the luma at the edge should be sharpened');
    expect(clipped, lessThan(4 * (h - 8)), reason: 'only a few columns on the dark side of the second edge should be clipped');
    // 8-bit rounding: ±0.5 levels per channel, chroma ≤ 0.6 levels.
    expect(maxDc, lessThanOrEqualTo(1.0), reason: 'the chroma should not change (only the luma is sharpened)');
  });

  test('limited overshoot: gray step 0.2 → 0.8, amount 100, radius 3', () async {
    const w = 256, h = 32;
    final src = await _image(w, h, (x, y) => x < 128 ? [0.2, 0.2, 0.2] : [0.8, 0.8, 0.8]);
    final (out, _) = await sharpen(src, const DevelopParams(sharpenAmount: 100, sharpenRadius: 3.0));
    src.dispose();
    final row = [for (var x = 0; x < w; x++) out.at(x, h ~/ 2, 1)];
    final lim = (kSharpenHaloLimit.base + kSharpenHaloLimit.rel * 0.6) * 255;
    var far = 0;
    for (var x = 0; x < w; x++) {
      final want = x < 128 ? 51 : 204;
      final d = (row[x] - want).abs();
      expect(d, lessThanOrEqualTo(lim + 1), reason: 'x = $x: overshoot of $d levels exceeds the limit ${lim.toStringAsFixed(1)}');
      // More than 2 px from the edge the 3×3 neighborhood has a single luma: halo ≤ base.
      if (x < 126 || x > 129) far = math.max(far, d);
    }
    // ignore: avoid_print
    print('overshoot at the edge ${(row[128] - 204).abs()} / ${(row[127] - 51).abs()} levels, more than 2 px away at most $far levels, row ${row.sublist(120, 137)}');
    expect(row[128] - 204, greaterThanOrEqualTo(8), reason: 'there should be overshoot at the edge (sharpen has an effect)');
    expect(51 - row[127], greaterThanOrEqualTo(8));
    expect(far, lessThanOrEqualTo(kSharpenHaloLimit.base * 255 + 1));
  });

  for (final radius in [2.0, 2.6, 3.0]) {
    test('frequency response: radius $radius, the gain of vertical stripes is monotonic in frequency and matches the kernel (no side lobes)', () async {
      debugSharpenHaloLimit = (base: 100.0, rel: 0.0);
      const w = 512, band = 32;
      final freqs = [for (var i = 1; i <= 15; i++) 0.03 * i]; // 0.03 .. 0.45 cycles per pixel.
      final h = band * freqs.length;
      final src = await _image(w, h, (x, y) {
        final f = freqs[y ~/ band];
        final v = 0.5 + 0.1 * math.sin(2 * math.pi * f * x + 0.3);
        return [v, v, v];
      });
      const amount = 30.0;
      final (out, inp) = await sharpen(src, DevelopParams(sharpenAmount: amount, sharpenRadius: radius));
      src.dispose();
      final k = sharpenKernel(radius, 1);
      double amp(Rgba8 a, int y, double f) {
        // Least-squares fit of a·sin + b·cos + c in the middle part, away from the left and right
        // edge.
        var ss = 0.0, sc = 0.0, cc = 0.0, ys = 0.0, yc = 0.0, s1 = 0.0, c1 = 0.0, y1 = 0.0;
        var n = 0;
        for (var x = 40; x < w - 40; x++) {
          final s = math.sin(2 * math.pi * f * x), c = math.cos(2 * math.pi * f * x);
          final v = a.at(x, y, 1).toDouble();
          ss += s * s;
          sc += s * c;
          cc += c * c;
          ys += v * s;
          yc += v * c;
          s1 += s;
          c1 += c;
          y1 += v;
          n++;
        }
        // Remove the mean and solve 2×2.
        final sss = ss - s1 * s1 / n, ssc = sc - s1 * c1 / n, scc = cc - c1 * c1 / n;
        final sys = ys - y1 * s1 / n, syc = yc - y1 * c1 / n;
        final det = sss * scc - ssc * ssc;
        final aa = (sys * scc - syc * ssc) / det, bb = (syc * sss - sys * ssc) / det;
        return math.sqrt(aa * aa + bb * bb);
      }

      var prev = 0.0;
      final got = <String>[];
      for (var i = 0; i < freqs.length; i++) {
        final y = i * band + band ~/ 2;
        final g = amp(out, y, freqs[i]) / amp(inp, y, freqs[i]);
        var hResp = k.half[0];
        for (var j = 1; j < k.half.length; j++) {
          hResp += 2 * k.half[j] * math.cos(2 * math.pi * freqs[i] * j);
        }
        final want = 1 + sharpenGain(amount / 100) * (1 - hResp);
        got.add('${freqs[i].toStringAsFixed(2)}: ${g.toStringAsFixed(3)}/${want.toStringAsFixed(3)}');
        expect(g, closeTo(want, 0.03), reason: 'frequency ${freqs[i]}: gain $g, the kernel gives $want');
        expect(g, greaterThanOrEqualTo(prev - 0.02), reason: 'frequency ${freqs[i]}: gain $g is below $prev of the lower frequency (side lobe)');
        prev = g;
      }
      // ignore: avoid_print
      print('radius $radius (measured / kernel): ${got.join(', ')}');
    });
  }
}
