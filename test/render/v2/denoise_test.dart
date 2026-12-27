// Quality of denoise. Also runs on devices (develop group of the device suite).
// - The residue of color denoise shows no grid of sparse samples: flat gray with per-pixel chroma
//   noise, color 100. A sparse kernel (7×7 points with nearest sampling) is a comb and leaves about
//   4% of the noise power at 0.2–0.5 cycles per pixel; the dense discrete Gaussian on 4×4 blocks
//   leaves far less.
// - Color edges do not bleed, because both the bilateral at low resolution and the upsampling are
//   guided by luma. A vertical edge between green and grayish blue (luma difference 0.13, not
//   aligned to the 4 px grid) has a 10%–90% chroma transition of about 3 px, as the 4×4 block that
//   straddles the edge mixes both colors.
// - No steps on a smooth chroma gradient: low-resolution chroma is stored with 12 bits. One level
//   of an 8-bit Cb is about 1.86 levels in B and would show steps of 2 levels.
//
// consistency_test covers the agreement across LODs.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/image_metrics.dart';
import '../../helpers/render_helpers.dart';

/// YCbCr (BT.709, encoded values, Cb / Cr centered at 0) → RGB.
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

/// Sum of the one-dimensional power spectrum within [lo, hi] cycles per pixel (DFT of each row
/// minus its mean, averaged over rows).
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

  test('the residue of color denoise shows no grid of sparse samples', () async {
    const w = 256, h = 128;
    final rnd = math.Random(7);
    final src = await _image(w, h, (x, y) => _rgb(0.5, 0.03 * _gauss(rnd), 0.03 * _gauss(rnd)));
    // Color 100 blends fully, so this compares only the kernel.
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
    print('residual power of chroma noise at 0.2–0.5 cycles per pixel: Cb ${(ratios[0] * 100).toStringAsFixed(2)}%, Cr ${(ratios[1] * 100).toStringAsFixed(2)}%');
    for (final r in ratios) {
      expect(r, lessThan(0.005));
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('color edges do not bleed: width of the chroma transition', () async {
    const w = 256, h = 96, edge = 129;
    final rnd = math.Random(9);
    final src = await _image(w, h, (x, y) {
      final base = x < edge ? [0.25, 0.50, 0.20] : [0.55, 0.55, 0.65];
      return [for (final v in base) v + 0.01 * _gauss(rnd)];
    });
    final (out, _) = await denoise(src, const DevelopParams(denoiseColor: 60));
    src.dispose();
    // Averages Cb and Cr per column to remove the noise and measures the 10%–90% width.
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
    print('10%–90% width of the chroma transition: Cb $wCb px, Cr $wCr px');
    expect(wCb, lessThanOrEqualTo(3));
    expect(wCr, lessThanOrEqualTo(3));
  });

  test('no steps on a smooth chroma gradient', () async {
    const w = 512, h = 16;
    // Luma stays at 0.35, Cb goes from −0.05 to +0.05 and Cr from +0.04 to −0.04.
    final src = await _image(w, h, (x, y) => _rgb(0.35, -0.05 + 0.1 * x / w, 0.04 - 0.08 * x / w));
    // Measure without dither (plain rounding) to see only steps made by denoise. With dither,
    // neighboring pixels round randomly and can differ by one more level, which is noise and not a
    // step.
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
    print('largest difference between neighboring pixels: input $maxStepIn levels, output $maxStep levels (with dither $maxStepDithered levels)');
    expect(maxStep, lessThanOrEqualTo(math.max(1, maxStepIn)));
    expect(maxStepDithered, lessThanOrEqualTo(math.max(1, maxStepIn) + 1));
  });
}
