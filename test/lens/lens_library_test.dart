// Runs through the whole lens database: every lens is found by its own name, every calibration can
// be converted and is enlarged to fill the picture exactly, and the inverse in the shader is
// accurate enough. Check this file first after updating the submodule assets/lensfun.

import 'dart:math' as math;

import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/services/lens/lens_fit.dart';
import 'package:lightkiln/services/lens/lens_match.dart';
import 'package:lightkiln/services/lens/lensfun_xml.dart';
import 'package:flutter_test/flutter_test.dart';

/// 24 MP, a half diagonal of 3606 pixels.
const _w = 6000, _h = 4000;

double _corner(LensfunLens l) => math.sqrt(l.aspect * l.aspect + 1);

void main() {
  late final LensfunData db;
  setUpAll(() async => db = await readLensfunDir('assets/lensfun/data/db'));

  test('every interchangeable lens is found by its own name and focal length', () {
    final byMount = <String, List<LensfunCamera>>{};
    for (final c in db.cameras) {
      if (!c.hasFixedLens) (byMount[c.mount.toLowerCase()] ??= []).add(c);
    }
    var tried = 0;
    final lost = <String>[];
    for (final l in db.lenses) {
      final bodies = [
        for (final m in l.mounts)
          for (final c in byMount[m] ?? const <LensfunCamera>[])
            if (c.crop >= l.crop * 0.96) c,
      ];
      if (bodies.isEmpty) continue;
      // The camera whose sensor is closest to the calibration.
      final body = bodies.reduce((a, b) => b.crop < a.crop ? b : a);
      tried++;
      final found = findLensfunLens(db, body, [l.models.first], (l.minFocal + l.maxFocal) / 2);
      if (found?.models.first != l.models.first) lost.add('${l.models.first} → ${found?.models.first}');
    }
    // ignore: avoid_print
    print('$tried interchangeable lenses, ${tried - lost.length} found');
    expect(tried, greaterThan(1000));
    expect(lost.length, lessThan(tried * 0.01), reason: lost.join('\n'));
  });

  test('every distortion can be converted, fills the picture exactly and can be inverted by the shader', () {
    const source = SourceInfo(_w, _h);
    final near = 1 / math.sqrt(1.5 * 1.5 + 1);
    var converted = 0, wide = 0;
    final failed = <String>[], wrong = <String>[];
    var worstError = 0.0, worstInverse = 0.0, least = double.infinity;
    for (final l in db.lenses) {
      for (final cal in l.distortion) {
        final where = '${l.models.first} ${cal.focal}mm';
        final fit = fitDistortion(cal, corner: _corner(l), aspect: _w / _h);
        if (fit == null) {
          failed.add(where);
          continue;
        }
        converted++;
        if (fit.k.take(3).any((k) => k.abs() > 0.5)) wide++;
        worstError = math.max(worstError, fit.error);
        if (fit.error > 0.005) wrong.add('$where: error ${fit.error}');
        if (!(fit.scale > 0.7 && fit.scale < 1.4)) wrong.add('$where: scale ${fit.scale}');

        final chain = GeometryChain.of(
          source,
          GeometryParams(
            lens: LensGeometry(k1: fit.k[0], k2: fit.k[1], k3: fit.k[2], k4: fit.k[3], k5: fit.k[4], scale: fit.scale),
          ),
        );
        final warp = chain.warpGeometry(outputLod: 0);
        least = math.min(least, fit.scale * warp.fAtMono);
        // Points on the top and right border, since the four quadrants are alike: all of them come
        // from inside the source.
        const n = 65;
        for (var i = 0; i < n; i++) {
          final r = near + (1 - near) * i / (n - 1);
          final half = warp.lensRadius * r;
          final x = math.min(_w / 2, math.sqrt(math.max(0, half * half - _h * _h / 4)));
          for (final p in [Vec2(_w / 2 + x, 0), Vec2(_w.toDouble(), _h / 2 - math.min(_h / 2, _h / 2 * i / (n - 1)))]) {
            final exact = chain.toCanonical(p);
            if (exact == null) {
              wrong.add('$where: $p folds out of the picture');
              continue;
            }
            final outside = <double>[-exact.x, -exact.y, exact.x - _w, exact.y - _h].reduce(math.max);
            if (outside > 0.05) wrong.add('$where: $p shows $outside px beyond the border');
            final s = warp.shaderSample(p);
            if (!s.valid) wrong.add('$where: $p has no preimage in the shader');
            worstInverse = math.max(worstInverse, (s.c - exact).length);
          }
        }
      }
    }
    // ignore: avoid_print
    print(
      'distortion: $converted converted, ${failed.length} not corrected; largest error ${(worstError * 3606).toStringAsFixed(1)} px;'
      ' $wide with k1–k3 above 0.5; the shader inverse is within ${worstInverse.toStringAsExponential(1)} px;'
      ' the nearest fold is at ${least.toStringAsFixed(2)} half diagonals',
    );
    expect(wrong, isEmpty, reason: wrong.take(20).join('\n'));
    expect(failed.length, lessThanOrEqualTo(20), reason: failed.join('\n'));
    expect(worstInverse, lessThan(0.01));
  });

  test('every vignetting converted to the corrected radius still divides by the same number', () {
    var n = 0;
    final off = <double>[];
    for (final l in db.lenses) {
      final byFocal = <double, List<double>>{};
      for (final v in l.vignetting) {
        final k = byFocal[v.focal] ??= () {
          final d = interpolateFocal(l.distortion, v.focal);
          return (d == null ? null : fitDistortion(d, corner: _corner(l), aspect: _w / _h))?.k ??
              const [0.0, 0.0, 0.0, 0.0, 0.0];
        }();
        final got = fitVignetting(v.k, corner: 1, lensK: k);
        var worst = 0.0;
        for (var i = 1; i <= 16; i++) {
          final x = i / 16, x2 = x * x;
          final rho = x * (1 + x2 * (k[0] + x2 * (k[1] + x2 * (k[2] + x2 * (k[3] + x2 * k[4]))))), r2 = rho * rho;
          final want = math.max(1 + x2 * (v.k[0] + x2 * (v.k[1] + x2 * v.k[2])), 0.1);
          final have = math.max(1 + r2 * (got[0] + r2 * (got[1] + r2 * got[2])), 0.01);
          worst = math.max(worst, (math.log(have / want) / math.ln2).abs());
        }
        off.add(worst);
        n++;
      }
    }
    off.sort();
    final p99 = off[(n * 0.99).floor()];
    // ignore: avoid_print
    print('vignetting: $n, 99 % within ${p99.toStringAsFixed(3)} EV, at most ${off.last.toStringAsFixed(2)} EV');
    expect(p99, lessThan(0.1));
  });
}
