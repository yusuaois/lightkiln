// Color distance, used by color ranges: conversion coefficients, the two metrics, threshold and
// feather from the range value, and how much is selected.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/color/color_distance.dart';

ColorFeature _f(ColorMetric m, List<double> c) => colorFeature(m, c[0], c[1], c[2]);

double _d(ColorMetric m, List<double> p, List<double> s) => colorDistance(m, _f(m, p), _f(m, s));

void main() {
  group('ycc 的换算', () {
    // ITU-R BT.709-6, section 3: E'Y = 0.2126 E'R + 0.7152 E'G + 0.0722 E'B, E'CB = (E'B − E'Y) /
    // 1.8556, E'CR = (E'R − E'Y) / 1.5748, with 1.8556 = 2 · (1 − 0.0722) and 1.5748 = 2 · (1 −
    // 0.2126).
    test('系数是 BT.709 的：三个权重加起来是 1，纯蓝、纯红的色差是 0.5，黄、青是 −0.5', () {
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

    test('任何一种灰的两个色差都是 0', () {
      for (var i = 0; i <= 255; i++) {
        final f = _f(ColorMetric.ycc, [i / 255, i / 255, i / 255]);
        expect(f.x, closeTo(i / 255, 1e-15));
        expect(f.u.abs(), lessThan(1e-15), reason: '$i');
        expect(f.v.abs(), lessThan(1e-15), reason: '$i');
      }
    });
  });

  test('0–1 之外的值先收进来', () {
    for (final m in ColorMetric.values) {
      expect(_f(m, [1.5, -0.2, 0.5]), _f(m, [1, 0, 0.5]));
      expect(_f(m, [double.infinity, double.negativeInfinity, 0.5]), _f(m, [1, 0, 0.5]));
    }
  });

  test('同一个颜色的距离是 0；srgb 黑到白是 1，两个方向一样', () {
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

  test('ycc 的两个权重：明暗的差只算一成，颜色跟着明暗缩放一半', () {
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

  test('ycc 对另算的一份：20 对颜色，差不到 1e-12', () {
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
      expect(_d(ColorMetric.ycc, p, s), closeTo(want, 1e-12), reason: '$p 对 $s');
    }
    // For a very dark sample the scale divides by 0.02, never by less.
    expect(_f(ColorMetric.ycc, [0.01, 0.01, 0.03]).x, lessThan(kColorFollowFloor));
    expect(kColorFollowFloor, 0.02);
  });

  group('「范围」换成阈值和羽化', () {
    test('ycc：两头和正中是 0.0032、0.0907、0.0257，羽化和阈值一样宽', () {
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

    test('从 0 到 1 每 0.01 一步：阈值和阈值加羽化都只增；srgb 的阈值是 ycc 的 1.6 倍', () {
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

    test('0–1 之外的「范围」收进来', () {
      for (final m in ColorMetric.values) {
        expect(colorRangeBand(m, -3), colorRangeBand(m, 0));
        expect(colorRangeBand(m, 7), colorRangeBand(m, 1));
      }
    });
  });

  group('选上多少', () {
    const band = (threshold: 0.02, feather: 0.02);

    test('不到阈值的全选上，到阈值加羽化就不选，正中是一半，中间只减', () {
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

    test('几个颜色按最近的一个算；一个颜色都没有是 0', () {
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

    test('和取的颜色一模一样的像素总是全选上，「范围」是 0 时也是', () {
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

    test('「范围」越大选上的越多', () {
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

  test('写进文件的名字', () {
    expect(ColorMetric.byName('ycc'), ColorMetric.ycc);
    expect(ColorMetric.byName('srgb'), ColorMetric.srgb);
    expect(ColorMetric.byName('oklab'), isNull);
    expect(kColorRangeMaxSamples, 4);
  });
}
