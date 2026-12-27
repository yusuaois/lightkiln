// Interpolation between lens calibrations and conversion to our parameters. The numbers in the
// first group come from Lensfun's own regression test (tests/test_modifier_regression.cpp): four
// points on a 1500×1000 image.

import 'dart:math' as math;

import 'package:lightkiln/services/lens/lens_fit.dart';
import 'package:lightkiln/services/lens/lens_match.dart';
import 'package:lightkiln/services/lens/lensfun_xml.dart';
import 'package:flutter_test/flutter_test.dart';

const _w = 1500.0, _h = 1000.0;
const _points = [(0.0, 0.0), (751.0, 497.0), (810.0, 937.0), (1270.0, 100.0)];

/// Lensfun uses pixel indices: the center is at ((W − 1) / 2, (H − 1) / 2).
const _cx = (_w - 1) / 2, _cy = (_h - 1) / 2;
final _halfDiagonal = math.sqrt(_w * _w + _h * _h) / 2;

const _noLens = [0.0, 0.0, 0.0, 0.0, 0.0];

/// Our polynomial: where the content at source radius [x] is drawn, before the scale.
double _forward(List<double> k, double x) {
  final x2 = x * x;
  return x * (1 + x2 * (k[0] + x2 * (k[1] + x2 * (k[2] + x2 * (k[3] + x2 * k[4])))));
}

void main() {
  group('Lensfun regression test', () {
    late final LensfunData db;
    setUpAll(() async => db = await readLensfunDir('assets/lensfun/data/db'));

    LensfunLens lens(String name) => db.lenses.firstWhere((l) => l.models.contains(name));
    double corner(LensfunLens l, double crop) => math.sqrt(l.aspect * l.aspect + 1) * l.crop / crop;

    /// Distance of a point from the center, in half diagonals.
    double radius((double, double) p) => math.sqrt(math.pow(p.$1 - _cx, 2) + math.pow(p.$2 - _cy, 2)) / _halfDiagonal;

    void near(double got, double want, String where) => expect(got, closeTo(want, 0.001), reason: where);

    test('distortion: three models', () {
      for (final (name, focal, crop, want) in [
        (
          'smc Pentax-DA 50-200mm f/4-5.6 DA ED',
          80.89,
          1.534,
          [(-14.016061, -9.3409109), (751.0, 497.0), (810.27203, 938.96729), (1275.1655, 96.035286)],
        ),
        (
          'Canon PowerShot G12 & compatibles (Standard)',
          10.89,
          4.6,
          [(28.805828, 19.197506), (751.0, 497.0), (809.50531, 933.42279), (1260.1396, 107.56808)],
        ),
        (
          'Pentax-F 28-80mm f/3.5-4.5',
          30.89,
          1.534,
          [(29.019449, 19.339846), (750.99969, 497.00046), (808.74231, 927.90521), (1255.1388, 111.40639)],
        ),
      ]) {
        final l = lens(name);
        final cal = interpolateFocal(l.distortion, focal)!;
        for (final (i, p) in _points.indexed) {
          final r = radius(p);
          final s = lensfunSourceRadius(cal, r, corner(l, crop)) / r;
          near(_cx + (p.$1 - _cx) * s, want[i].$1, '$name, point $i, x');
          near(_cy + (p.$2 - _cy) * s, want[i].$2, '$name, point $i, y');
        }
      }
    });

    test('lateral chromatic aberration', () {
      final l = lens('Olympus Zuiko Digital ED 14-42mm f/3.5-5.6');
      final [vr, vb, cr, cb, br, bb] = interpolateFocal(l.tca, 26.89, plain: 2)!.k;
      const want = [
        (-0.05537901, -0.03692452, 0.01445518, 0.00962087),
        (751.00061, 496.99902, 750.99982, 497.00031),
        (810.01898, 937.13733, 809.99390, 936.95599),
        (1270.11572, 99.91123, 1269.96375, 100.02781),
      ];
      for (final (i, p) in _points.indexed) {
        final r = radius(p) * corner(l, 2);
        final red = vr + cr * r + br * r * r, blue = vb + cb * r + bb * r * r;
        final (rx, ry, bx, by) = want[i];
        near(_cx + (p.$1 - _cx) * red, rx, 'red, point $i, x');
        near(_cy + (p.$2 - _cy) * red, ry, 'red, point $i, y');
        near(_cx + (p.$1 - _cx) * blue, bx, 'blue, point $i, x');
        near(_cy + (p.$2 - _cy) * blue, by, 'blue, point $i, y');
      }
    });

    test('vignetting', () {
      final l = lens('Olympus Zuiko Digital ED 14-42mm f/3.5-5.6');
      final v = interpolateVignetting(l.vignetting, 17.89, 5, focalSpan: l.maxFocal - l.minFocal)!;
      // The original test keeps multiplying one 16-bit number, with the factor truncated to 1/1024.
      var px = 16000;
      final got = <int>[];
      for (final p in _points) {
        final r = radius(p) * l.crop / 2, r2 = r * r;
        px = (px * (1024 / (1 + r2 * (v[0] + r2 * (v[1] + r2 * v[2])))).floor() / 1024).round();
        got.add(px);
      }
      expect(got, [22406, 22406, 24156, 28803]);
    });
  });

  group('interpolation between calibrations', () {
    const a = FocalCalibration(FocalModel.ptlens, 20, [0.02, -0.05, 0]);
    const b = FocalCalibration(FocalModel.ptlens, 40, [0.01, -0.01, 0.02]);

    test('an exact match is used as is, and beyond the ends the outermost one', () {
      expect(interpolateFocal(const [a, b], 20), same(a));
      expect(interpolateFocal(const [a, b], 15), same(a));
      expect(interpolateFocal(const [a, b], 50), same(b));
      expect(interpolateFocal(const [], 50), isNull);
    });

    test('with only two, coefficient × focal length is linear, and the first few coefficients, which are not multiplied, are linear themselves', () {
      final k = interpolateFocal(const [a, b], 25)!.k;
      for (var i = 0; i < 3; i++) {
        expect(k[i] * 25, closeTo(a.k[i] * 20 * 0.75 + b.k[i] * 40 * 0.25, 1e-12));
      }
      const c = FocalCalibration(FocalModel.tcaPoly3, 20, [1.001, 0.999, 0, 0, 1e-4, 0]);
      const d = FocalCalibration(FocalModel.tcaPoly3, 40, [1.003, 0.998, 0, 0, 2e-4, 0]);
      final t = interpolateFocal(const [d, c], 25, plain: 2)!.k;
      expect(t[0], closeTo(1.0015, 1e-12));
      expect(t[1], closeTo(0.99875, 1e-12));
      expect(t[4] * 25, closeTo(1e-4 * 20 * 0.75 + 2e-4 * 40 * 0.25, 1e-15));
    });

    test('with several models, only the one of the first calibration is used', () {
      const other = FocalCalibration(FocalModel.poly3, 30, [-0.03]);
      final got = interpolateFocal(const [a, other, b], 30)!;
      expect(got.model, FocalModel.ptlens);
      expect(got.k, hasLength(3));
    });

    test('vignetting: an exact match is used as is; too far away or without an aperture there is no correction', () {
      const f28 = VignettingCalibration(24, 2.8, 1000, [-1.0, 0.5, -0.1]);
      const f8 = VignettingCalibration(24, 8, 1000, [-0.3, 0.1, 0]);
      List<double>? at(double focal, double aperture) =>
          interpolateVignetting(const [f28, f8], focal, aperture, focalSpan: 46);
      expect(at(24, 2.8), same(f28.k));
      expect(at(24, 0), isNull);
      expect(at(24, 0.7), isNull, reason: 'aperture too far away');
      expect(at(100, 8), isNull, reason: 'focal length too far away');
      final k = at(24, 5.6)!;
      expect(k[0], inExclusiveRange(-1.0, -0.3));
      expect((k[0] - f8.k[0]).abs(), lessThan((k[0] - f28.k[0]).abs()), reason: 'closer to f/8');
      expect(interpolateVignetting(const [], 24, 4, focalSpan: 46), isNull);
    });
  });

  group('inverting the distortion', () {
    // Calibrated on full frame, used on full frame, 3:2.
    final corner = math.sqrt(1.5 * 1.5 + 1);

    test('barrel is stretched outward and can shrink a little; pincushion is pulled in and has to be enlarged', () {
      // In the database, content at corrected radius r comes from r·(1 + k1·r² …) in the source.
      // Barrel distortion squeezes the source toward the center.
      final barrel = fitDistortion(const FocalCalibration(FocalModel.poly3, 24, [-0.03]), corner: corner, aspect: 1.5)!;
      expect(barrel.k[0], greaterThan(0.02));
      expect(barrel.scale, lessThan(1));
      final pincushion = fitDistortion(
        const FocalCalibration(FocalModel.poly3, 24, [0.02]),
        corner: corner,
        aspect: 1.5,
      )!;
      expect(pincushion.k[0], lessThan(-0.01));
      expect(pincushion.scale, greaterThan(1));
    });

    test('corrected positions differ from the database only by a scale, and the picture is filled exactly to its border', () {
      for (final cal in const [
        FocalCalibration(FocalModel.poly3, 24, [-0.03]),
        FocalCalibration(FocalModel.poly5, 24, [-0.02, 0.004]),
        FocalCalibration(FocalModel.ptlens, 24, [0.017263, -0.049244, 0]),
        FocalCalibration(FocalModel.ptlens, 70, [0, 0.012, 0]),
      ]) {
        for (final aspect in const [1.5, 4 / 3, 16 / 9, 1.0]) {
          final fit = fitDistortion(cal, corner: corner, aspect: aspect)!;
          // Content at corrected radius r comes from s(r) in the source, and we draw it at
          // scale·f(s(r)).
          final ratios = [
            for (var i = 1; i <= 50; i++)
              if (lensfunSourceRadius(cal, i / 50, corner) case final s when s <= 1)
                fit.scale * _forward(fit.k, s) / (i / 50),
          ];
          final spread = ratios.reduce(math.max) - ratios.reduce(math.min);
          expect(spread, lessThan(0.001), reason: '$aspect ${cal.k}');

          // No border point is drawn inside the picture, and the nearest one is exactly on the
          // border.
          final near = 1 / math.sqrt(aspect * aspect + 1);
          final edge = [
            for (var i = 0; i <= 256; i++)
              if (near + (1 - near) * i / 256 case final e) fit.scale * _forward(fit.k, e) / e,
          ];
          expect(edge.reduce(math.min), closeTo(1, 1e-5), reason: '$aspect ${cal.k}');
        }
      }
    });

    test('no correction when the calibration does not reach the corners or cannot be represented', () {
      // Folds back before 1 half diagonal after the correction.
      expect(
        fitDistortion(const FocalCalibration(FocalModel.poly5, 8, [-0.3, 0]), corner: corner, aspect: 1.5),
        isNull,
      );
    });
  });

  group('vignetting', () {
    test('same sensor and no distortion correction: unchanged', () {
      const v = [-0.5, 0.2, -0.1];
      expect(fitVignetting(v, corner: 1, lensK: _noLens), same(v));
    });

    test("calibrated on a larger sensor than the camera's: radii are scaled in proportion", () {
      const v = [-0.5, 0.2, -0.1];
      final got = fitVignetting(v, corner: 0.62, lensK: _noLens);
      expect(got[0], closeTo(-0.5 * math.pow(0.62, 2), 1e-9));
      expect(got[1], closeTo(0.2 * math.pow(0.62, 4), 1e-9));
      expect(got[2], closeTo(-0.1 * math.pow(0.62, 6), 1e-9));
    });

    test('with distortion corrected too, the same source point is still divided by the number in the database', () {
      const v = [-0.546, -0.2245, -0.0825], k = [0.127388, -0.092313, 0.058389, -0.051415, 0.018623];
      final got = fitVignetting(v, corner: 1, lensK: k);
      double at(List<double> c, double r) => 1 + r * r * (c[0] + r * r * (c[1] + r * r * c[2]));
      for (var i = 1; i <= 20; i++) {
        final x = i / 20;
        expect(at(got, _forward(k, x)) / at(v, x), closeTo(1, 0.01), reason: 'source radius $x');
      }
    });
  });

  test('lateral chromatic aberration becomes one factor that minimizes the shift over the area of the picture', () {
    const cal = FocalCalibration(FocalModel.tcaPoly3, 24, [1.0011673, 1.000182, 1e-4, 0, -3.36e-5, -8.57e-5]);
    const corner = 1.80277564;
    final (red, blue) = averageTca(cal, corner);
    double left(double v, double c, double b, double k) {
      var sum = 0.0;
      for (var i = 0; i < 2000; i++) {
        final r = (i + 0.5) / 2000, x = r * corner;
        sum += math.pow(r * (v + c * x + b * x * x - k), 2) * r;
      }
      return sum;
    }

    final [vr, vb, cr, cb, br, bb] = cal.k;
    for (final d in const [-1e-6, 1e-6]) {
      expect(left(vr, cr, br, red + d), greaterThan(left(vr, cr, br, red)));
      expect(left(vb, cb, bb, blue + d), greaterThan(left(vb, cb, bb, blue)));
    }
    expect(averageTca(const FocalCalibration(FocalModel.tcaLinear, 24, [1.0005, 0.9995, 0, 0, 0, 0]), corner), (
      1.0005,
      0.9995,
    ));
  });
}
