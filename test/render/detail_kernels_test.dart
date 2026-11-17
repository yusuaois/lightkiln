// 锐化 / 降噪的核与参数（lib/render/graph/v2/detail_kernels.dart，shader 审计 Q7 / Q8，阶段 6 子步骤 e）。纯 Dart。
//
// - 离散高斯：归一化、方差 = σ²、σ → 0 时退化成 [σ²/2, 1 − σ², σ²/2]；
// - 锐化核的频率响应单调（没有旁瓣）：USM 的增益 1 + A·(1 − H(ω)) 随频率单调不减。旧核（3×3 的 [1, 2, 1] / 4 按半径 r 拉开）
//   的响应是 H(ω) = (1 + cos rω) / 2，r > 1 时在 ω = π / r 处为 0、之后又回升到 1（r = 2.6 时 0.19 周 / 像素处增益 1 + A，
//   0.38 周 / 像素处回到 1），这就是审计说的旁瓣：纹理上出现双边 / 摩尔纹；
// - 粗 LOD 上降噪核的 σ 按白噪声的方差对齐（lodMatchedSigma）；
// - 降噪的低分辨率因子、halo。

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/render/graph/v2/detail_kernels.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';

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
  group('离散高斯', () {
    test('归一化、方差 = σ²（不截断时）', () {
      for (final s in [0.1, 0.3, 0.5, 0.8, 1.0, 1.5, 2.0, 3.0]) {
        final w = discreteGaussianHalf(s, (6 * s).ceil() + 4);
        expect(w[0] + 2 * w.skip(1).fold(0.0, (a, b) => a + b), closeTo(1, 1e-12), reason: 'σ = $s');
        expect(_variance(w), closeTo(s * s, 1e-6), reason: 'σ = $s');
        for (var i = 1; i < w.length; i++) {
          expect(w[i], lessThan(w[i - 1]), reason: 'σ = $s：权重随距离递减');
        }
      }
    });

    test('σ → 0 时连续地退化成 [σ²/2, 1 − σ², σ²/2]', () {
      for (final s in [0.01, 0.05, 0.1]) {
        final w = discreteGaussianHalf(s, 3);
        expect(w[1], closeTo(s * s / 2, s * s * s * s));
        expect(w[0], closeTo(1 - s * s, s * s * s * s));
      }
      expect(discreteGaussianHalf(0, 2), [1.0, 0.0, 0.0]);
    });
  });

  group('锐化核', () {
    test('频率响应在 [0, π] 上单调递减（USM 的增益单调不减，没有旁瓣）：半径 0.5–3 px，LOD 0–3', () {
      for (final r in [0.5, 1.0, 1.3, 2.0, 2.6, 3.0]) {
        for (final lod in [1.0, 2.0, 4.0, 8.0]) {
          final k = sharpenKernel(r, lod);
          var prev = _response(k.half, 0);
          expect(prev, closeTo(1, 1e-12));
          for (var i = 1; i <= 200; i++) {
            final h = _response(k.half, math.pi * i / 200);
            expect(h, lessThanOrEqualTo(prev + 3e-3), reason: '半径 $r、LOD 缩放 $lod、ω = ${math.pi * i / 200}');
            expect(h, greaterThan(-3e-3), reason: '响应不为负（截到 3σ 时尾部 0.3% 的质量留下 1e-3 量级的波纹）');
            prev = h;
          }
        }
      }
    });

    test('对照：旧核在半径 2.6 时有旁瓣（响应先降到 0 又回升）', () {
      double old(double r, double omega) => (1 + math.cos(r * omega)) / 2;
      expect(old(2.6, math.pi / 2.6), closeTo(0, 1e-12));
      expect(old(2.6, 2 * math.pi / 2.6), closeTo(1, 1e-12));
    });

    test('半宽、halo', () {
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

  group('降噪', () {
    test('lodMatchedSigma：粗一层上对白噪声的方差增益与「细层平滑再盒式缩小」相同', () {
      double sumSq(List<double> w) => w.fold(0.0, (s, v) => s + v * v);
      for (final s in [0.8, 1.5, 2.0, 3.0]) {
        for (final n in [2, 4, 8]) {
          final sk = lodMatchedSigma(s, n.toDouble());
          // 细层：离散高斯 ⊛ n 点盒子
          final g = fullKernel(discreteGaussianHalf(s, (4 * s).ceil() + 1));
          final h = List<double>.filled(g.length + n - 1, 0);
          for (var i = 0; i < g.length; i++) {
            for (var j = 0; j < n; j++) {
              h[i + j] += g[i] / n;
            }
          }
          final coarse = sumSq(fullKernel(discreteGaussianHalf(sk, (4 * sk).ceil() + 1))) / n;
          expect(coarse, closeTo(sumSq(h), 1e-6), reason: 'σ = $s，缩小 $n 倍');
          // 比直接除以 n 宽（盒式缩小把细层的高频噪声折叠进来）
          expect(sk, greaterThan(s / n));
        }
      }
      expect(lodMatchedSigma(1.5, 1), 1.5);
    });

    test('低分辨率因子：k ≤ 2 时一个低分辨率像素都是 L0 的 4×4', () {
      const n = DocDenoiseNode(luma: 0.5, color: 0.5);
      expect([for (final l in [1.0, 2.0, 4.0, 8.0, 16.0]) DenoisePlan.of(n, l).factor], [4, 2, 1, 1, 1]);
      // 规范层的尺寸取整带来的非 2 的幂
      expect(DenoisePlan.of(n, 6024 / 3013).factor, 2);
      expect(DenoisePlan.of(n, 6025 / 6024).factor, 4);
      // k ≤ 2 时颜色核相同
      final k0 = DenoisePlan.of(n, 1), k1 = DenoisePlan.of(n, 2), k2 = DenoisePlan.of(n, 4);
      expect(k1.chromaKernel, k0.chromaKernel);
      expect(k2.chromaKernel, k0.chromaKernel);
      expect(k2.chromaSigma, k0.chromaSigma);
    });

    test('核归一化、半宽不超过 shader 的循环上限，halo 包住所有取样', () {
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
