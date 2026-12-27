import 'dart:math' as math;

import 'doc_graph.dart';

// Kernels and parameters of sharpen and denoise. Spatial weights are computed here and passed as
// uniforms; the shaders compute only the range weights.

/// Returns half of a discrete Gaussian, `[T(0), T(1), …, T(r)]`, normalized over ±[r].
///
/// T(n) = e^(−t)·I_n(t) with t = σ², where I_n is the modified Bessel function of the first kind. A
/// sampled Gaussian has the wrong variance for σ < 1 and collapses below 0.5, so detail would
/// vanish on coarse LODs. This one has the variance σ² at any σ.
List<double> discreteGaussianHalf(double sigma, int r) {
  assert(r >= 0);
  final t = sigma * sigma;
  if (t <= 0) return [1.0, for (var i = 0; i < r; i++) 0.0];
  final w = [for (var n = 0; n <= r; n++) math.exp(-t) * _besselI(n, t)];
  var sum = w[0];
  for (var i = 1; i <= r; i++) {
    sum += 2 * w[i];
  }
  return [for (final v in w) v / sum];
}

/// Returns the modified Bessel function of the first kind I_n(t), as a series. Accurate enough for
/// t up to a few tens.
double _besselI(int n, double t) {
  final h = t / 2;
  // Term 0: (t/2)^n / n!
  var term = 1.0;
  for (var k = 1; k <= n; k++) {
    term *= h / k;
  }
  var sum = term;
  for (var m = 1; m < 200; m++) {
    term *= h * h / (m * (m + n));
    sum += term;
    if (term < sum * 1e-17) break;
  }
  return sum;
}

/// Expands half a kernel to all 2r + 1 weights at offsets −r..r, which the shader can index with
/// its loop variable.
List<double> fullKernel(List<double> half) {
  final r = half.length - 1;
  return [for (var j = -r; j <= r; j++) half[j.abs()]];
}

double _sumSq(List<double> w) => w.fold(0.0, (s, v) => s + v * v);

/// Returns the σ of a smoothing kernel on a coarser level, in pixels of that level.
///
/// Matches the noise variance of two orders: smoothing the fine level with [sigmaFine] and box
/// downsampling by [ratio], or downsampling first and smoothing with the result. σ / ratio would
/// leave more noise in the preview than in the export, because downsampling folds high-frequency
/// noise into the coarse level. Only for denoising; sharpening uses σ / ratio.
double lodMatchedSigma(double sigmaFine, double ratio) {
  final n = ratio.round();
  if (n <= 1 || sigmaFine <= 0) return sigmaFine / math.max(ratio, 1.0);
  // Fine level: discrete Gaussian ⊛ normalized box of n. A coarse sample is its inner product with
  // white noise.
  final rf = (4 * sigmaFine).ceil() + 1;
  final g = fullKernel(discreteGaussianHalf(sigmaFine, rf));
  final h = List<double>.filled(g.length + n - 1, 0);
  for (var i = 0; i < g.length; i++) {
    for (var j = 0; j < n; j++) {
      h[i + j] += g[i] / n;
    }
  }
  // Coarse level: white noise has the variance 1/n after the box average, times the sum of squares
  // of the Gaussian.
  final target = n * _sumSq(h);
  double gain(double s) => s <= 0 ? 1.0 : _sumSq(fullKernel(discreteGaussianHalf(s, (4 * s).ceil() + 1)));
  if (target >= 1) return 0;
  var lo = 0.0, hi = sigmaFine / n + 2;
  for (var it = 0; it < 50; it++) {
    final mid = (lo + hi) / 2;
    if (gain(mid) > target) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  return (lo + hi) / 2;
}

// ---- Sharpen ----

/// Maximum half width of the sharpen kernel, the loop bound of the shaders. `uKernel[3]` holds 10
/// weights.
const int kSharpenMaxTaps = 9;

/// Returns the blur kernel of sharpen: σ = radius / [lodScale] in rendered pixels, truncated at
/// ⌈3σ⌉, at most [kSharpenMaxTaps].
({List<double> half, int taps}) sharpenKernel(double radiusL0, double lodScale) {
  final sigma = math.max(radiusL0, 0.0) / math.max(lodScale, 1.0);
  final taps = (3 * sigma).ceil().clamp(1, kSharpenMaxTaps);
  return (half: discreteGaussianHalf(sigma, taps), taps: taps);
}

/// Returns the halo that sharpen reads, in rendered pixels: the larger of the kernel's half width
/// and the gradient samples for masking. The input of a tile must be expanded by it.
int sharpenHalo(DocSharpenNode n, double lodScale) {
  final taps = sharpenKernel(n.radius, lodScale).taps;
  final r = math.max(n.radius, 0.0) / math.max(lodScale, 1.0);
  return math.max(taps, r.ceil() + 1);
}

/// Returns the gain of the detail for an amount of 0..1 (slider / 100).
double sharpenGain(double amount) => amount * kSharpenGainPerAmount;

/// Gain of the detail at slider value 100.
const double kSharpenGainPerAmount = 1.0;

/// Overshoot limit: an excess e over the 3×3 luma range [min, max] becomes e·L / (e + L), with L =
/// base + rel·(max − min), in encoded values.
const ({double base, double rel}) kSharpenHaloLimit = (base: 0.02, rel: 0.15);

/// Replaces [kSharpenHaloLimit] in tests.
({double base, double rel})? debugSharpenHaloLimit;

// ---- Denoise ----

/// Spatial σ of luma denoising in L0 pixels, so that every LOD covers the same area.
const double kDenoiseLumaSigmaL0 = 1.5;

/// Exponent for coarse LODs: the luma range σ is divided by (2^k)^this.
///
/// The spatial kernel already matches the noise variance. With an exponent of 1, previews would
/// keep more noise than the reduced export.
const double kDenoiseLumaRangeLodExponent = 0.25;

/// Maximum half width of the luma kernel. The loop bound of denoise.frag is 9 = 2·4 + 1.
const int kDenoiseLumaMaxTaps = 4;

/// Maximum half width of the chroma kernel at low resolution. The loop bound of denoise_chroma.frag
/// is 15 = 2·7 + 1.
const int kDenoiseChromaMaxTaps = 7;

/// Value of the color slider (0..1) from which the filtered chroma fully replaces the original.
/// Higher values increase the radius and range instead.
const double kDenoiseColorFullAt = 0.25;

/// Luma range σ of the cross-bilateral filter at low resolution, in encoded values. Above the noise
/// left after block averaging, below real edges (≥ 0.05).
const double kDenoiseChromaLumaSigma = 0.04;

/// All parameters of one denoise run, the uniforms of its three shaders.
final class DenoisePlan {
  /// Luma: mix ratio 0..1 (0 = off), 1D spatial kernel of 2·taps + 1 weights, range σ.
  final double lumaMix;
  final List<double> lumaKernel;
  final int lumaTaps;
  final double lumaSigma;

  /// Chroma: mix ratio 0..1 (0 = off), low-resolution factor f (1, 2 or 4), 1D spatial kernel at
  /// low resolution, range σ for chroma and luma, and σ of the upsampling guide.
  final double colorMix;
  final int factor;
  final List<double> chromaKernel;
  final int chromaTaps;
  final ({double chroma, double luma}) chromaSigma;
  final ({double luma, double chroma}) guide;

  const DenoisePlan._({
    required this.lumaMix,
    required this.lumaKernel,
    required this.lumaTaps,
    required this.lumaSigma,
    required this.colorMix,
    required this.factor,
    required this.chromaKernel,
    required this.chromaTaps,
    required this.chromaSigma,
    required this.guide,
  });

  bool get hasLuma => lumaMix > 0.001;
  bool get hasColor => colorMix > 0.001;

  /// Returns the parameters of [n] for a canonical layer with [lodScale] L0 pixels per pixel.
  factory DenoisePlan.of(DocDenoiseNode n, double lodScale) {
    final lod = math.max(lodScale, 1.0);
    // Luma: σ = 1.5 px in L0, matched by noise variance on coarse LODs ([lodMatchedSigma]) and
    // truncated at ⌈2σ⌉. Range σ / 2^(k/4), see [kDenoiseLumaRangeLodExponent].
    final ls = lodMatchedSigma(kDenoiseLumaSigmaL0, lod);
    final lt = (2 * ls).ceil().clamp(1, kDenoiseLumaMaxTaps);
    // Chroma: for k ≤ 2, f makes a low-resolution pixel cover 4×4 L0 pixels (S = f·2^k = 4), so
    // these levels share one kernel. For k ≥ 3, S > 4 and the kernel is matched by noise variance.
    final f = lod < 1.5 ? 4 : (lod < 3 ? 2 : 1);
    final s = f * lod;
    final radiusL0 = 4 + 8 * n.color;
    final cs = lodMatchedSigma(0.59 * radiusL0 / 4, s / 4);
    final ct = (2.5 * cs).ceil().clamp(1, kDenoiseChromaMaxTaps);
    return DenoisePlan._(
      lumaMix: n.luma,
      lumaKernel: fullKernel(discreteGaussianHalf(ls, lt)),
      lumaTaps: lt,
      lumaSigma: (0.004 + (0.08 - 0.004) * n.luma) / math.pow(lod, kDenoiseLumaRangeLodExponent),
      colorMix: n.color <= 0 ? 0 : math.min(1.0, n.color / kDenoiseColorFullAt),
      factor: f,
      chromaKernel: fullKernel(discreteGaussianHalf(cs, ct)),
      chromaTaps: ct,
      chromaSigma: (
        chroma: (0.015 + (0.30 - 0.015) * n.color) * math.min(1.0, 4 / s),
        luma: kDenoiseChromaLumaSigma,
      ),
      guide: (luma: 0.05, chroma: 0.08),
    );
  }

  /// Halo that denoise reads, in canonical pixels: half width of the luma kernel, or ±chromaTaps
  /// blocks plus one for upsampling. The input of a region must be expanded by it.
  int get halo {
    var h = hasLuma ? lumaTaps : 0;
    if (hasColor) h = math.max(h, (chromaTaps + 2) * factor);
    return h;
  }
}
