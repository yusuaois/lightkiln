// "Auto" of the HDR merge: after developing synthetic histograms with the computed sliders, three
// percentiles land where they should.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/tone_curve.dart';
import 'package:lightkiln/services/hdr/raw_merge_auto.dart';

/// The log2 luminance is a sum of normal distributions, each with a share, a center and a spread.
/// Bin i (1–192) covers 1/8 stop from −16 + (i − 1) / 8.
List<int> _scene(List<(double share, double center, double spread)> parts) {
  final out = List.filled(194, 0);
  for (var i = 0; i < 194; i++) {
    final at = -16 + (i - 0.5) / 8;
    var n = 0.0;
    for (final (share, center, spread) in parts) {
      final z = (at - center) / spread;
      n += share / spread * math.exp(-z * z / 2);
    }
    out[i] = (n * 1e6).round();
  }
  return out;
}

/// log2 luminance at the middle of the bin where [share] is reached, counted from dark to light.
double _at(List<int> histogram, double share) {
  var left = share * histogram.reduce((a, b) => a + b);
  for (final (i, n) in histogram.indexed) {
    left -= n;
    if (left <= 0) return -16 + (i - 0.5) / 8;
  }
  return 8;
}

/// Perceptual luminance after developing with [d] (highlights slider of a wide-range photo).
double _shown(double log2, DevelopParams d) {
  final v = ToneParams(shadows: d.shadows / 100).map(encodePerceptual(math.pow(2, log2 + d.exposure).toDouble()));
  if (v <= 0.4) return v;
  return 0.4 + (v - 0.4) / (1 + 1.32 * -d.highlights / 100 * (v - 0.4));
}

void main() {
  /// Only these three are changed, and all are in range.
  DevelopParams auto(List<int> histogram, {double baselineExposure = 0}) {
    final d = rawMergeAuto(histogram, baselineExposure: baselineExposure);
    expect(d, DevelopParams(exposure: d.exposure, highlights: d.highlights, shadows: d.shadows));
    expect(d.exposure, inInclusiveRange(-1.5, 1.5));
    expect(d.highlights, inInclusiveRange(-100, 0));
    expect(d.shadows, inInclusiveRange(0, 60));
    return d;
  }

  final gray = encodePerceptual(0.18);

  test('normal scene: the median goes to middle gray, the brights just avoid clipping, and the darks stay', () {
    final h = _scene([(1, -3, 1.3)]);
    final d = auto(h);
    expect(_shown(_at(h, 0.5), d), closeTo(gray, 0.02));
    expect(_shown(_at(h, 0.99), d), closeTo(0.95, 0.02));
    expect(d.highlights, inExclusiveRange(-100, 0));
    expect(d.shadows, 0);
  });

  test('low contrast at a suitable brightness: hardly any change', () {
    final d = auto(_scene([(1, -2.5, 0.3)]));
    expect(d.exposure.abs(), lessThan(0.1));
    expect((d.highlights, d.shadows), (0, 0));
  });

  test('backlight: the subject is lifted, the sky goes all the way down, and the darks rise a little', () {
    final h = _scene([(0.6, -6, 1.2), (0.4, 1.5, 0.8)]);
    final d = auto(h);
    expect(d.exposure, 1.5);
    expect(d.highlights, -100);
    expect(d.shadows, inExclusiveRange(0, 60));
    expect(_shown(_at(h, 0.01), d), closeTo(0.1, 0.01));
    // The middle of the sky is not clipped.
    expect(_shown(1.5, d), lessThan(1));
  });

  test('night scene: lifted only up to the limit, so it still looks like night', () {
    final h = _scene([(0.97, -8, 1.5), (0.03, 1, 1.5)]);
    final d = auto(h);
    expect((d.exposure, d.highlights, d.shadows), (1.5, -100, 60));
    expect(_shown(_at(h, 0.5), d), lessThan(gray / 2));
  });

  test('snow: not turned gray', () {
    final h = _scene([(0.85, -0.7, 0.4), (0.15, -4, 1)]);
    final d = auto(h);
    expect(d.exposure, inExclusiveRange(-1, 0));
    expect(_shown(_at(h, 0.99), d), greaterThan(0.9));
    // Nothing bright is clipped, so exposure is not lowered.
    expect(auto(_scene([(1, -1.2, 0.2)])).exposure, 0);
  });

  test('a lamp in a room: the white wall is not turned gray for the sake of the lamp', () {
    const wall = (1.0, -1.5, 0.5);
    final d = auto(_scene([wall, (0.008, 3.5, 0.3)]));
    expect(d.highlights, closeTo(auto(_scene([wall])).highlights, 10));
  });

  test('nearly black, all black, all white, empty: there is a result, without odd numbers', () {
    final black = auto(_scene([(1, -14, 1)]));
    expect((black.exposure, black.highlights, black.shadows), (1.5, 0, 60));
    List<int> only(int i) => List.filled(194, 0)..[i] = 1000;
    expect(auto(only(0)).exposure, 1.5);
    final white = auto(only(193));
    expect((white.exposure, white.highlights, white.shadows), (-1.5, -100, 0));
    expect(auto(List.filled(194, 0)), DevelopParams.neutral);
  });

  test('the part by which the first look is brighter than the histogram counts, the 2ⁿ divided out before saving does not', () {
    final h = _scene([(1, -3, 1.3)]);
    final plain = auto(h).exposure;
    expect(auto(h, baselineExposure: 2).exposure, plain);
    expect(auto(h, baselineExposure: 2.4).exposure, closeTo(plain - 0.4, 0.051));
  });

  test('the brighter the picture, the lower the exposure', () {
    double exposure(double center) => auto(_scene([(1, center, 1.5)])).exposure;
    var last = double.infinity;
    for (var center = -10.0; center <= 4; center += 0.25) {
      expect(exposure(center), lessThanOrEqualTo(last));
      last = exposure(center);
    }
  });
}
