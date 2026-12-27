// Kernels and parameters of sharpen and denoise (lib/render/graph/v2/detail_kernels.dart), in pure
// Dart.
// - Discrete Gaussian: normalized, variance = σ², tends to [σ²/2, 1 − σ², σ²/2] for σ → 0.
// - The frequency response of the sharpen kernel is monotonic, without side lobes: the USM gain 1 +
//   A·(1 − H(ω)) never decreases with frequency. A 3×3 [1, 2, 1] / 4 kernel spread by the radius r
//   has H(ω) = (1 + cos rω) / 2, which for r > 1 reaches 0 at ω = π / r and rises again. Such a
//   side lobe causes double edges and moiré on textures.
// - On coarse LODs the σ of the denoise kernel is matched by white-noise variance
//   (lodMatchedSigma).
// - Low-resolution factor and halo of denoise.

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/render/graph/v2/detail_kernels.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';

double _response(List<double> half, double omega) {
  var h = half[0];
  for (var i = 1; i < half.length; i++) {
    h += 2 * half[i] * math.cos(i * omega);
  }
  return h;
}

double _variance(List<double> half) {
  var v = 0.0;
  for (var i = 1; i < half.length; i++) {
    v += 2 * half[i] * i * i;
  }
  return v;
}

void main() {
  group('discrete Gaussian', () {
    test('is normalized and has variance σ² when not truncated', () {
      for (final s in [0.1, 0.3, 0.5, 0.8, 1.0, 1.5, 2.0, 3.0]) {
        final w = discreteGaussianHalf(s, (6 * s).ceil() + 4);
        expect(w[0] + 2 * w.skip(1).fold(0.0, (a, b) => a + b), closeTo(1, 1e-12), reason: 'σ = $s');
        expect(_variance(w), closeTo(s * s, 1e-6), reason: 'σ = $s');
        for (var i = 1; i < w.length; i++) {
          expect(w[i], lessThan(w[i - 1]), reason: 'σ = $s: weights decrease with distance');
        }
      }
    });

    test('tends continuously to [σ²/2, 1 − σ², σ²/2] for σ → 0', () {
      for (final s in [0.01, 0.05, 0.1]) {
        final w = discreteGaussianHalf(s, 3);
        expect(w[1], closeTo(s * s / 2, s * s * s * s));
        expect(w[0], closeTo(1 - s * s, s * s * s * s));
      }
      expect(discreteGaussianHalf(0, 2), [1.0, 0.0, 0.0]);
    });
  });

  group('sharpen kernel', () {
    test('frequency response decreases monotonically on [0, π] (the USM gain has no side lobes) for radius 0.5–3 px and LOD 0–3', () {
      for (final r in [0.5, 1.0, 1.3, 2.0, 2.6, 3.0]) {
        for (final lod in [1.0, 2.0, 4.0, 8.0]) {
          final k = sharpenKernel(r, lod);
          var prev = _response(k.half, 0);
          expect(prev, closeTo(1, 1e-12));
          for (var i = 1; i <= 200; i++) {
            final h = _response(k.half, math.pi * i / 200);
            expect(h, lessThanOrEqualTo(prev + 3e-3), reason: 'radius $r, LOD scale $lod, ω = ${math.pi * i / 200}');
            expect(h, greaterThan(-3e-3), reason: 'the response is not negative (truncating at 3σ drops 0.3% of the mass and leaves ripples of about 1e-3)');
            prev = h;
          }
        }
      }
    });

    test('counterexample: a spread 3×3 kernel has a side lobe at radius 2.6 (the response reaches 0 and rises again)', () {
      double old(double r, double omega) => (1 + math.cos(r * omega)) / 2;
      expect(old(2.6, math.pi / 2.6), closeTo(0, 1e-12));
      expect(old(2.6, 2 * math.pi / 2.6), closeTo(1, 1e-12));
    });

    test('half width and halo', () {
      for (final r in [0.5, 1.0, 2.6, 3.0]) {
        for (final lod in [1.0, 2.0, 4.0, 8.0]) {
          final k = sharpenKernel(r, lod);
          expect(k.taps, inInclusiveRange(1, kSharpenMaxTaps));
          expect(k.half.length, k.taps + 1);
          final n = DocSharpenNode(amount: 0.6, radius: r, masking: 0);
          final halo = sharpenHalo(n, lod);
          expect(halo, greaterThanOrEqualTo(k.taps));
          expect(halo, greaterThanOrEqualTo((r / lod).ceil() + 1));
        }
      }
      expect(sharpenKernel(3.0, 1).taps, 9);
    });
  });

  group('denoise', () {
    test('lodMatchedSigma: white-noise variance gain on a coarser level equals smoothing on the finer level and box downsampling', () {
      double sumSq(List<double> w) => w.fold(0.0, (s, v) => s + v * v);
      for (final s in [0.8, 1.5, 2.0, 3.0]) {
        for (final n in [2, 4, 8]) {
          final sk = lodMatchedSigma(s, n.toDouble());
          // Finer level: discrete Gaussian ⊛ n-point box.
          final g = fullKernel(discreteGaussianHalf(s, (4 * s).ceil() + 1));
          final h = List<double>.filled(g.length + n - 1, 0);
          for (var i = 0; i < g.length; i++) {
            for (var j = 0; j < n; j++) {
              h[i + j] += g[i] / n;
            }
          }
          final coarse = sumSq(fullKernel(discreteGaussianHalf(sk, (4 * sk).ceil() + 1))) / n;
          expect(coarse, closeTo(sumSq(h), 1e-6), reason: 'σ = $s, downsampled by $n');
          // Wider than dividing by n, because box downsampling folds high-frequency noise of the
          // finer level into the result.
          expect(sk, greaterThan(s / n));
        }
      }
      expect(lodMatchedSigma(1.5, 1), 1.5);
    });

    test('low-resolution factor: for k ≤ 2 a low-resolution pixel always covers 4×4 L0 pixels', () {
      const n = DocDenoiseNode(luma: 0.5, color: 0.5);
      expect([for (final l in [1.0, 2.0, 4.0, 8.0, 16.0]) DenoisePlan.of(n, l).factor], [4, 2, 1, 1, 1]);
      // Factors that are not a power of 2 come from rounding the size of the canonical layer.
      expect(DenoisePlan.of(n, 6024 / 3013).factor, 2);
      expect(DenoisePlan.of(n, 6025 / 6024).factor, 4);
      // The chroma kernel is the same for k ≤ 2.
      final k0 = DenoisePlan.of(n, 1), k1 = DenoisePlan.of(n, 2), k2 = DenoisePlan.of(n, 4);
      expect(k1.chromaKernel, k0.chromaKernel);
      expect(k2.chromaKernel, k0.chromaKernel);
      expect(k2.chromaSigma, k0.chromaSigma);
    });

    test("kernels are normalized, half widths stay within the shader's loop limits and the halo covers every sample", () {
      for (final l in [0.0, 0.01, 0.3, 1.0]) {
        for (final c in [0.0, 0.01, 0.3, 1.0]) {
          for (final lod in [1.0, 2.0, 4.0, 8.0, 16.0]) {
            final p = DenoisePlan.of(DocDenoiseNode(luma: l, color: c), lod);
            expect(p.lumaKernel.length, 2 * p.lumaTaps + 1);
            expect(p.lumaTaps, inInclusiveRange(1, kDenoiseLumaMaxTaps));
            expect(p.chromaKernel.length, 2 * p.chromaTaps + 1);
            expect(p.chromaTaps, inInclusiveRange(1, kDenoiseChromaMaxTaps));
            expect(p.lumaKernel.fold(0.0, (a, b) => a + b), closeTo(1, 1e-12));
            expect(p.chromaKernel.fold(0.0, (a, b) => a + b), closeTo(1, 1e-12));
            expect(p.halo, greaterThanOrEqualTo(p.hasLuma ? p.lumaTaps : 0));
            if (p.hasColor) expect(p.halo, greaterThanOrEqualTo((p.chromaTaps + 2) * p.factor));
          }
        }
      }
    });
  });
}
