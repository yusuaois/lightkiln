// Color distance, used by color ranges: conversion coefficients, the two metrics, threshold and
// feather from the range value, and how much is selected.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/color/color_distance.dart';

ColorFeature _f(ColorMetric m, List<double> c) => colorFeature(m, c[0], c[1], c[2]);

double _d(ColorMetric m, List<double> p, List<double> s) => colorDistance(m, _f(m, p), _f(m, s));

void main() {
  group('ycc conversion', () {
    // ITU-R BT.709-6, section 3: E'Y = 0.2126 E'R + 0.7152 E'G + 0.0722 E'B, E'CB = (E'B − E'Y) /
    // 1.8556, E'CR = (E'R − E'Y) / 1.5748, with 1.8556 = 2 · (1 − 0.0722) and 1.5748 = 2 · (1 −
    // 0.2126).
    test('BT.709 coefficients: the weights add up to 1, pure blue and red have a chroma of 0.5, yellow and cyan of −0.5', () {
      const m = ColorMetric.ycc;
      expect(_f(m, [1, 1, 1]).x, closeTo(1, 1e-15));
      expect(_f(m, [1, 0, 0]).x, 0.2126);
      expect(_f(m, [0, 1, 0]).x, 0.7152);
      expect(_f(m, [0, 0, 1]).x, 0.0722);
      expect(2 * (1 - 0.0722), closeTo(1.8556, 1e-15));
      expect(2 * (1 - 0.2126), closeTo(1.5748, 1e-15));
      expect(_f(m, [0, 0, 1]).u, closeTo(0.5, 1e-15));
      expect(_f(m, [1, 1, 0]).u, closeTo(-0.5, 1e-15));
      expect(_f(m, [1, 0, 0]).v, closeTo(0.5, 1e-15));
      expect(_f(m, [0, 1, 1]).v, closeTo(-0.5, 1e-15));
    });

    test('both chroma values of every gray are 0', () {
      for (var i = 0; i <= 255; i++) {
        final f = _f(ColorMetric.ycc, [i / 255, i / 255, i / 255]);
        expect(f.x, closeTo(i / 255, 1e-15));
        expect(f.u.abs(), lessThan(1e-15), reason: '$i');
        expect(f.v.abs(), lessThan(1e-15), reason: '$i');
      }
    });
  });

  test('values outside 0–1 are clamped first', () {
    for (final m in ColorMetric.values) {
      expect(_f(m, [1.5, -0.2, 0.5]), _f(m, [1, 0, 0.5]));
      expect(_f(m, [double.infinity, double.negativeInfinity, 0.5]), _f(m, [1, 0, 0.5]));
    }
  });

  test('the distance of a color to itself is 0; in srgb, black to white is 1 in both directions', () {
    final rnd = math.Random(8);
    for (final m in ColorMetric.values) {
      for (var i = 0; i < 200; i++) {
        final c = [rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble()];
        expect(_d(m, c, c), 0);
      }
      expect(_d(m, [0, 0, 0], [0, 0, 0]), 0);
    }
    expect(_d(ColorMetric.srgb, [0, 0, 0], [1, 1, 1]), closeTo(1, 1e-15));
    expect(_d(ColorMetric.srgb, [1, 1, 1], [0, 0, 0]), closeTo(1, 1e-15));
    // srgb is the Euclidean RGB distance divided by √3.
    expect(_d(ColorMetric.srgb, [0.2, 0.4, 0.8], [0.5, 0.1, 0.7]), closeTo(math.sqrt((0.09 + 0.09 + 0.01) / 3), 1e-15));
  });

  test('the two ycc weights: lightness counts for a tenth, and half of the chroma scales with lightness', () {
    expect((ColorMetric.ycc.lumaWeight, ColorMetric.ycc.follow), (0.1, 0.5));
    expect((ColorMetric.srgb.lumaWeight, ColorMetric.srgb.follow), (1, 0));
    // Two grays differ only in lightness: d = √0.1 · difference.
    expect(_d(ColorMetric.ycc, [0.8, 0.8, 0.8], [0.3, 0.3, 0.3]), closeTo(math.sqrt(0.1) * 0.5, 1e-15));
    // The same color twice as bright: half of the chroma difference remains. With λ = 0.5, g = 1.5,
    // and the pixel has twice the chroma of the sample.
    final s = _f(ColorMetric.ycc, [0.2, 0.3, 0.45]), p = _f(ColorMetric.ycc, [0.4, 0.6, 0.9]);
    final want = math.sqrt(0.1 * (p.x - s.x) * (p.x - s.x) + 0.25 * (s.u * s.u + s.v * s.v));
    expect(colorDistance(ColorMetric.ycc, p, s), closeTo(want, 1e-15));
  });

  test('ycc matches separately computed values within 1e-12 for 20 pairs of colors', () {
    // Computed in Python from the ycc formula (λ 0.5, w 0.1). Includes pairs far apart in
    // lightness, samples with a lightness below 0.02, pure black and pure white.
    const pairs = <(List<double>, List<double>, double)>[
      ([0.5, 0.5, 0.5], [0.5, 0.5, 0.5], 0.0),
      ([0.2, 0.4, 0.8], [0.25, 0.45, 0.75], 0.061027253523858314),
      ([0.9, 0.1, 0.1], [0.1, 0.9, 0.1], 0.6784022028122392),
      ([0.0, 0.0, 0.0], [1.0, 1.0, 1.0], 0.31622776601683794),
      ([1.0, 1.0, 1.0], [0.0, 0.0, 0.0], 0.31622776601683794),
      ([0.05, 0.1, 0.2], [0.4, 0.8, 1.0], 0.2205890940589316),
      ([0.4, 0.8, 1.0], [0.05, 0.1, 0.2], 0.23542968115340415),
      ([0.3, 0.3, 0.3], [0.01, 0.01, 0.03], 0.12157411970691155),
      ([0.01, 0.01, 0.03], [0.3, 0.3, 0.3], 0.09180031206878723),
      ([0.8, 0.6, 0.2], [0.02, 0.015, 0.005], 0.24296331313083297),
      ([0.02, 0.015, 0.005], [0.8, 0.6, 0.2], 0.2256848799558866),
      ([0.0, 0.0, 0.0], [0.0, 0.0, 0.05], 0.012604242634347743),
      ([1.0, 0.0, 0.0], [1.0, 0.0, 0.0], 0.0),
      ([1.0, 0.0, 0.0], [0.5, 0.0, 0.0], 0.13257221416232323),
      ([0.5, 0.0, 0.0], [1.0, 0.0, 0.0], 0.13257221416232323),
      ([0.6, 0.7, 0.9], [0.55, 0.72, 0.95], 0.042317872119769305),
      ([0.123, 0.456, 0.789], [0.987, 0.654, 0.321], 0.49909217390388266),
      ([0.2031, 0.4375, 0.7422], [0.9102, 0.8516, 0.5], 0.38061813090789437),
      ([0.7, 0.7, 0.72], [0.3, 0.3, 0.31], 0.12673050142127085),
      ([0.0, 1.0, 0.0], [0.0, 0.0, 1.0], 3.125193443499828),
    ];
    for (final (p, s, want) in pairs) {
      expect(_d(ColorMetric.ycc, p, s), closeTo(want, 1e-12), reason: '$p against $s');
    }
    // For a very dark sample the scale divides by 0.02, never by less.
    expect(_f(ColorMetric.ycc, [0.01, 0.01, 0.03]).x, lessThan(kColorFollowFloor));
    expect(kColorFollowFloor, 0.02);
  });

  group('threshold and feather from the range value', () {
    test('ycc: 0.0032, 0.0907 and 0.0257 at the two ends and the middle, and the feather is as wide as the threshold', () {
      final lo = colorRangeBand(ColorMetric.ycc, 0), mid = colorRangeBand(ColorMetric.ycc, 0.5);
      final hi = colorRangeBand(ColorMetric.ycc, 1);
      expect(lo.threshold, closeTo(0.0257 / 8, 1e-15));
      expect(mid.threshold, closeTo(0.0257, 1e-15));
      expect(hi.threshold, closeTo(0.0257 * 3.53, 1e-15));
      expect(lo.threshold.toStringAsFixed(4), '0.0032');
      expect(hi.threshold.toStringAsFixed(4), '0.0907');
      for (final b in [lo, mid, hi]) {
        expect(b.feather, b.threshold);
      }
    });

    test('in steps of 0.01 from 0 to 1, the threshold and threshold + feather only increase, and the srgb threshold is 1.6 times the ycc one', () {
      for (final m in ColorMetric.values) {
        var last = colorRangeBand(m, 0);
        for (var i = 1; i <= 100; i++) {
          final b = colorRangeBand(m, i / 100);
          expect(b.threshold, greaterThan(last.threshold), reason: '${m.name} $i');
          expect(b.threshold + b.feather, greaterThan(last.threshold + last.feather), reason: '${m.name} $i');
          last = b;
        }
      }
      for (var i = 0; i <= 100; i++) {
        final y = colorRangeBand(ColorMetric.ycc, i / 100), s = colorRangeBand(ColorMetric.srgb, i / 100);
        expect(s.threshold, closeTo(1.6 * y.threshold, 1e-15));
        expect(s.feather, s.threshold);
      }
    });

    test('a range value outside 0–1 is clamped', () {
      for (final m in ColorMetric.values) {
        expect(colorRangeBand(m, -3), colorRangeBand(m, 0));
        expect(colorRangeBand(m, 7), colorRangeBand(m, 1));
      }
    });
  });

  group('how much is selected', () {
    const band = (threshold: 0.02, feather: 0.02);

    test('all below the threshold, nothing from threshold + feather, half in the middle, and only decreasing in between', () {
      expect(colorRangeSelect(0, band), 1);
      expect(colorRangeSelect(0.02, band), 1);
      expect(colorRangeSelect(0.04, band), 0);
      expect(colorRangeSelect(9, band), 0);
      expect(colorRangeSelect(0.03, band), closeTo(0.5, 1e-12));
      var last = 1.0;
      for (var i = 0; i <= 400; i++) {
        final x = colorRangeSelect(i * 1e-4, band);
        expect(x, inInclusiveRange(0, 1));
        expect(x, lessThanOrEqualTo(last));
        last = x;
      }
    });

    test('with several colors the nearest one counts; with none the result is 0', () {
      const m = ColorMetric.ycc;
      const a = [0.8, 0.2, 0.2], b = [0.2, 0.3, 0.8];
      for (final px in [
        [0.78, 0.22, 0.2],
        [0.22, 0.3, 0.77],
        [0.5, 0.5, 0.5],
        [0.8, 0.2, 0.2],
      ]) {
        final both = colorRangeCoverage(m, [a, b], 0.5, px[0], px[1], px[2]);
        final onlyA = colorRangeCoverage(m, [a], 0.5, px[0], px[1], px[2]);
        final onlyB = colorRangeCoverage(m, [b], 0.5, px[0], px[1], px[2]);
        expect(both, math.max(onlyA, onlyB));
        expect(colorRangeCoverage(m, [b, a], 0.5, px[0], px[1], px[2]), both);
      }
      expect(colorRangeCoverage(m, const [], 0.5, 0.8, 0.2, 0.2), 0);
    });

    test('a pixel identical to a picked color is always fully selected, even with range 0', () {
      final rnd = math.Random(3);
      for (final m in ColorMetric.values) {
        for (var i = 0; i < 100; i++) {
          final c = [rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble()];
          for (final r in [0.0, 0.5, 1.0]) {
            expect(colorRangeCoverage(m, [c], r, c[0], c[1], c[2]), 1);
          }
        }
      }
    });

    test('a larger range selects more', () {
      const s = [0.3, 0.5, 0.8];
      final rnd = math.Random(5);
      for (final m in ColorMetric.values) {
        for (var i = 0; i < 200; i++) {
          final px = [rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble()];
          var last = 0.0;
          for (var r = 0; r <= 20; r++) {
            final x = colorRangeCoverage(m, [s], r / 20, px[0], px[1], px[2]);
            expect(x, greaterThanOrEqualTo(last));
            last = x;
          }
        }
      }
    });
  });

  test('names written to the file', () {
    expect(ColorMetric.byName('ycc'), ColorMetric.ycc);
    expect(ColorMetric.byName('srgb'), ColorMetric.srgb);
    expect(ColorMetric.byName('oklab'), isNull);
    expect(kColorRangeMaxSamples, 4);
  });
}
