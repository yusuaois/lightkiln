// Tests of test/helpers/image_metrics.dart. The consistency tests rely on these metrics, so the
// metrics have to be right first.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'helpers/image_metrics.dart';

/// A deterministic textured image: a smooth gradient with some squares, shifted by [dx] and [dy].
Rgba8 _scene(int w, int h, {int dx = 0, int dy = 0}) {
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final sx = x - dx, sy = y - dy;
      var v = 60 + 40 * math.sin(sx / 7) * math.cos(sy / 11) + (sx * 3 + sy * 5) % 40;
      if ((sx ~/ 23 + sy ~/ 17) % 5 == 0) v += 60;
      final o = (y * w + x) * 4;
      px[o] = v.round().clamp(0, 255);
      px[o + 1] = (v * 0.8).round().clamp(0, 255);
      px[o + 2] = (255 - v).round().clamp(0, 255);
      px[o + 3] = 255;
    }
  }
  return Rgba8(px, w, h);
}

void main() {
  test('CIEDE2000 matches the reference data of Sharma et al.', () {
    // (L1, a1, b1, L2, a2, b2, ΔE00) from Sharma, Wu, Dalal (2005), table 1.
    const pairs = [
      [50.0, 2.6772, -79.7751, 50.0, 0.0, -82.7485, 2.0425],
      [50.0, 3.1571, -77.2803, 50.0, 0.0, -82.7485, 2.8615],
      [50.0, 2.5, 0.0, 50.0, 0.0, -2.5, 4.3065],
      [50.0, 2.5, 0.0, 73.0, 25.0, -18.0, 27.1492],
      [50.0, 2.49, -0.001, 50.0, -2.49, 0.0009, 7.1792],
      [50.0, 2.49, -0.001, 50.0, -2.49, 0.0011, 7.2195],
      [50.0, -0.001, 2.49, 50.0, 0.0009, -2.49, 4.8045],
      [60.2574, -34.0099, 36.2677, 60.4626, -34.1751, 39.4387, 1.2644],
      [22.7233, 20.0904, -46.6940, 23.0331, 14.9730, -42.5619, 2.0373],
      [90.9257, -0.5406, -0.9208, 88.6381, -0.8985, -0.7239, 1.5381],
    ];
    for (final p in pairs) {
      expect(deltaE00(p[0], p[1], p[2], p[3], p[4], p[5]), closeTo(p[6], 1e-4));
    }
  });

  test('identical images: infinite PSNR, ΔE00 of 0, phase correlation shift of 0, consistent at the same LOD', () {
    final a = _scene(256, 192);
    expect(psnrLuma(a, a), double.infinity);
    expect(deltaE00Stats(a, a).max, 0);
    final pc = phaseCorrelation(a, a);
    expect(pc.dx.abs(), lessThan(1e-6));
    expect(pc.dy.abs(), lessThan(1e-6));
    final s = sameLodStats(a, a);
    expect((s.ratio, s.maxDelta), (1.0, 0));
  });

  test('phase correlation measures a known shift (b relative to a)', () {
    final a = _scene(320, 320);
    final b = _scene(320, 320, dx: 3, dy: -2);
    final pc = phaseCorrelation(a, b, maxSize: 256);
    expect(pc.dx, closeTo(3, 0.15));
    expect(pc.dy, closeTo(-2, 0.15));
  });

  test('box downsampling keeps constant blocks and rounds the size down', () {
    final px = Uint8List(5 * 4 * 4)..fillRange(0, 5 * 4 * 4, 200);
    final d = boxDownsample(Rgba8(px, 5, 4), 2);
    expect((d.w, d.h), (2, 2));
    expect(d.px.every((v) => v == 200), isTrue);
  });

  test('area averaging to 1/2 equals box downsampling', () {
    final a = _scene(64, 48);
    final x = areaResize(a, 32, 24), y = boxDownsample(a, 2);
    expect(sameLodStats(x, y).maxDelta, lessThanOrEqualTo(1));
  });

  test('more noise raises highPassStd, blurring lowers edgeSteepness', () {
    final a = _scene(128, 128);
    final noisy = Rgba8(Uint8List.fromList(a.px), a.w, a.h);
    var seed = 1;
    for (var i = 0; i < noisy.px.length; i++) {
      if (i % 4 == 3) continue;
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      noisy.px[i] = (noisy.px[i] + (seed >> 16) % 21 - 10).clamp(0, 255);
    }
    expect(highPassStd(noisy), greaterThan(highPassStd(a) + 1));
    final blurred = areaResize(boxDownsample(a, 4), 128, 128);
    expect(edgeSteepness(blurred), lessThan(edgeSteepness(a)));
  });
}
