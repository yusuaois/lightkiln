// Tone curve (lib/render/tone_curve.dart) in pure Dart.
//
// The curve is monotonic by construction, because the negative amplitude of each segment is limited
// by a minimum slope. As a safeguard, this sweeps the end positions of the five sliders over linear
// luminance [0, 1.5], and [1.5, 32] for raised exposure, with the same table lookup as the shader
// (ToneCurve.apply), and expects the output never to decrease.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/render/tone_curve.dart';

ToneCurve _curve(List<double> v) =>
    ToneCurve.of(contrast: v[0], highlights: v[1], shadows: v[2], whites: v[3], blacks: v[4]);

/// Five-dimensional Cartesian product of [values].
Iterable<List<double>> _combos(List<double> values) sync* {
  for (final a in values) {
    for (final b in values) {
      for (final c in values) {
        for (final d in values) {
          for (final e in values) {
            yield [a, b, c, d, e];
          }
        }
      }
    }
  }
}

const _names = ['contrast', 'highlights', 'shadows', 'whites', 'blacks'];

String _label(List<double> v) => [
  for (var i = 0; i < 5; i++)
    if (v[i] != 0) '${_names[i]} ${v[i].toInt()}',
].join(', ');

/// Largest drop of [curve] along [ys]. A value ≤ 0 means it is monotonic.
double _worstDrop(ToneCurve curve, List<double> ys) {
  var prev = curve.apply(ys.first);
  var worst = 0.0;
  for (final y in ys.skip(1)) {
    final out = curve.apply(y);
    worst = math.max(worst, prev - out);
    prev = out;
  }
  return worst;
}

void main() {
  // 4001 points on [0, 1.5], evenly spaced in perceptual luminance and thus denser in the shadows.
  final ys = [
    for (var i = 0; i <= 4000; i++) decodePerceptual(encodePerceptual(1.5) * i / 4000),
  ];
  final highYs = [for (var i = 0; i <= 400; i++) 1.5 * math.pow(32 / 1.5, i / 400)];

  test('the end positions of the five sliders (−100 / 0 / 100, 243 combinations) are monotonic on [0, 1.5] and [1.5, 32]', () {
    for (final v in _combos(const [-100, 0, 100])) {
      final c = _curve(v);
      expect(_worstDrop(c, ys), lessThanOrEqualTo(0), reason: _label(v));
      expect(_worstDrop(c, highYs), lessThanOrEqualTo(0), reason: '${_label(v)} (raised exposure)');
    }
  });

  test('intermediate values (−100 / −50 / 0 / 50 / 100, 3125 combinations) are monotonic', () {
    final coarse = [for (var i = 0; i < ys.length; i += 4) ys[i]];
    for (final v in _combos(const [-100, -50, 0, 50, 100])) {
      expect(_worstDrop(_curve(v), coarse), lessThanOrEqualTo(0), reason: _label(v));
    }
  });

  test('the table is strictly increasing except where blacks crush to 0, and pure black stays black', () {
    for (final v in _combos(const [-100, 0, 100])) {
      final t = _curve(v).table;
      expect(t.first, 0, reason: _label(v));
      for (var i = 1; i < t.length; i++) {
        if (t[i - 1] > 0) expect(t[i], greaterThan(t[i - 1]), reason: '${_label(v)}: point $i');
      }
    }
  });

  test('all zeros is the identity (the shader skips the block), any nonzero slider is not', () {
    final id = ToneCurve.of();
    expect(id.isIdentity, isTrue);
    for (final y in [0.0, 0.01, 0.18, 1.0, 4.0]) {
      expect(id.apply(y), y);
    }
    for (var i = 0; i < 5; i++) {
      final v = [0.0, 0.0, 0.0, 0.0, 0.0]..[i] = 1;
      expect(_curve(v).isIdentity, isFalse, reason: _names[i]);
    }
  });

  // The table has 128 points along ln(1 + v/0.1). The error of a single slider is below 0.001. The
  // largest, about 0.002, occurs when several sliders are at their ends and their curvatures add
  // up, in the darkest part (where raised blacks begin) or near the white point.
  test('the table differs from the analytic F by at most 0.0025 (perceptual luminance, about 0.6 level), and the linear extrapolation above v = 1.5 is exact', () {
    for (final v in _combos(const [-100, 0, 100])) {
      final c = _curve(v);
      final p = ToneParams(
        contrast: v[0] / 100,
        highlights: v[1] / 100,
        shadows: v[2] / 100,
        whites: v[3] / 100,
        blacks: v[4] / 100,
      );
      for (var i = 0; i <= 1000; i++) {
        final x = 1.5 * i / 1000;
        final limit = v.where((e) => e != 0).length <= 1 ? 0.001 : 0.0025;
        expect((c.lookup(x) - p.map(x)).abs(), lessThanOrEqualTo(limit), reason: '${_label(v)}: v = $x');
      }
      for (final x in [1.6, 2.0, 3.0, 4.4]) {
        expect((c.lookup(x) - p.map(x)).abs(), lessThanOrEqualTo(1e-5), reason: '${_label(v)}: v = $x');
      }
    }
  });

  group('directions match Lightroom (positive = brighter / stronger), each in its own tonal range', () {
    double ev(List<double> v, double y) => math.log(_curve(v).apply(y) / y) / math.ln2;

    test('contrast: mid gray stays, + darkens the shadows and brightens the highlights, − does the reverse, and −100 is not a flat gray', () {
      expect(ev([100, 0, 0, 0, 0], 0.18).abs(), lessThan(1e-3));
      expect(ev([100, 0, 0, 0, 0], 0.03), lessThan(-0.5));
      expect(ev([100, 0, 0, 0, 0], 0.5), greaterThan(0.2));
      expect(ev([-100, 0, 0, 0, 0], 0.03), greaterThan(0.5));
      expect(ev([-100, 0, 0, 0, 0], 0.5), lessThan(-0.2));
      final flat = _curve(const [-100, 0, 0, 0, 0]);
      expect(flat.apply(0.9) / flat.apply(0.02), greaterThan(10), reason: '−100 keeps the tonal range');
    });

    test('highlights: change only the bright part (−100 darkens 0.7 by at least 0.5 EV and leaves the shadows), and recover highlights pushed past white by exposure', () {
      expect(ev([0, -100, 0, 0, 0], 0.7), lessThan(-0.5));
      expect(ev([0, 100, 0, 0, 0], 0.7), greaterThan(0.5));
      expect(ev([0, -100, 0, 0, 0], 0.02).abs(), lessThan(1e-3));
      expect(_curve(const [0, -100, 0, 0, 0]).apply(1.4), lessThan(1.0));
    });

    test('shadows: change only the dark part (+100 brightens 0.03 by at least 1 EV and leaves the highlights)', () {
      expect(ev([0, 0, 100, 0, 0], 0.03), greaterThan(1));
      expect(ev([0, 0, -100, 0, 0], 0.03), lessThan(-0.5));
      expect(ev([0, 0, 100, 0, 0], 0.7).abs(), lessThan(1e-3));
    });

    test('whites: change only the brightest part', () {
      expect(ev([0, 0, 0, 100, 0], 0.8), greaterThan(0.3));
      expect(ev([0, 0, 0, -100, 0], 0.8), lessThan(-0.3));
      expect(ev([0, 0, 0, 100, 0], 0.18).abs(), lessThan(1e-3));
    });

    test('blacks: positive lifts the darkest part as in Lightroom, negative crushes it (the darkest clips to 0), mid gray stays', () {
      expect(ev([0, 0, 0, 0, 100], 0.01), greaterThan(0.8));
      expect(_curve(const [0, 0, 0, 0, -100]).apply(0.002), 0);
      expect(ev([0, 0, 0, 0, -100], 0.02), lessThan(-0.3));
      expect(ev([0, 0, 0, 0, 100], 0.18).abs(), lessThan(1e-3));
      expect(ev([0, 0, 0, 0, -100], 0.18).abs(), lessThan(1e-3));
    });
  });

  group('curve of a wide-range photo (content above white, the table reaches 16 times white)', () {
    ToneCurve wide(List<double> v) =>
        ToneCurve.of(contrast: v[0], highlights: v[1], shadows: v[2], whites: v[3], blacks: v[4], wide: true);
    final top = ToneCurve.wideTop;

    test('slider combinations are monotonic on [0, 16] and beyond, for raised exposure', () {
      final ys = [for (var i = 0; i <= 1500; i++) decodePerceptual(top * i / 1500)];
      final higher = [for (var i = 0; i <= 200; i++) 16 * math.pow(32, i / 200).toDouble()];
      for (final v in _combos(const [-100, -50, 0, 100])) {
        final c = wide(v);
        expect(_worstDrop(c, ys), lessThanOrEqualTo(0), reason: _label(v));
        expect(_worstDrop(c, higher), lessThanOrEqualTo(0), reason: '${_label(v)} (raised exposure)');
      }
    });

    test('highlights −100: 16 times white lands exactly on white and the shadows stay', () {
      final c = wide(const [0, -100, 0, 0, 0]);
      expect(c.lookup(top), closeTo(1, 0.001));
      expect(c.apply(4), inInclusiveRange(0.6, 0.95));
      for (final v in [0.05, 0.2, 0.4]) {
        expect(c.lookup(v), closeTo(v, 0.001), reason: 'v = $v');
      }
    });

    test('without recovering highlights, the curve below white is that of a standard photo', () {
      for (final v in _combos(const [-100, 0, 100])) {
        if (v[1] < 0) continue;
        final a = wide(v), b = _curve(v);
        for (var x = 0.0; x <= 1; x += 0.01) {
          expect((a.lookup(x) - b.lookup(x)).abs(), lessThanOrEqualTo(0.004), reason: '${_label(v)}: v = $x');
        }
      }
    });

    test('the table differs from the analytic F by at most 0.004 (perceptual luminance, 1 level), and the linear extrapolation beyond the table is exact', () {
      for (final v in _combos(const [-100, 0, 100])) {
        final c = wide(v);
        final p = ToneParams(
          contrast: v[0] / 100,
          highlights: v[1] / 100,
          shadows: v[2] / 100,
          whites: v[3] / 100,
          blacks: v[4] / 100,
          wide: true,
        );
        for (var i = 0; i <= 1000; i++) {
          final x = top * i / 1000;
          expect((c.lookup(x) - p.map(x)).abs(), lessThanOrEqualTo(0.004), reason: '${_label(v)}: v = $x');
        }
        if (v[1] >= 0) expect(c.lookup(6), closeTo(p.map(6), 1e-4), reason: _label(v));
      }
    });
  });
}
