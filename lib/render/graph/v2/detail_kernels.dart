import 'dart:math' as math;

import 'doc_graph.dart';

// 锐化、降噪的核与参数（shader 审计 Q7 / Q8 / P4，阶段 6 子步骤 e）。空间权重全部在这里算好、作为 uniform
// 传给 shader；shader 只算值域的 exp。纯 Dart，`test/render/detail_kernels_test.dart` 直接测它们。

/// 离散高斯（Lindeberg）的一半：`[T(0), T(1), …, T(r)]`，T(n) = e^(−t)·I_n(t)，t = σ²（I_n 是第一类修正
/// 贝塞尔函数）。截到 ±[r] 后归一化（T(0) + 2·ΣT(i) = 1）。
///
/// 为什么不用点采样的高斯：它的方差在 σ < 1 时偏离 σ²，σ < 0.5 时几乎是 δ——粗 LOD 上半径缩小到不足一个像素时
/// 锐化 / 降噪会比 L0 消失得快，跨 LOD 的一致性（§3.5.10）过不了。离散高斯的方差恰好是 σ²，σ → 0 时连续地
/// 退化成 [σ²/2, 1 − σ², σ²/2]，频率响应 e^(−2t·(1 − cos ω)) 单调、没有旁瓣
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

/// 第一类修正贝塞尔函数 I_n(t)（级数，t ≤ 几十时足够准）
double _besselI(int n, double t) {
  final h = t / 2;
  // 第 0 项 (t/2)^n / n!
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

/// 一维核摊开成完整的 2r + 1 个权重（偏移 −r..r）：shader 用循环变量直接下标
List<double> fullKernel(List<double> half) {
  final r = half.length - 1;
  return [for (var j = -r; j <= r; j++) half[j.abs()]];
}

double _sumSq(List<double> w) => w.fold(0.0, (s, v) => s + v * v);

/// 粗一层上平滑核的 σ（粗层的像素）：让「在细层上用 σ = [sigmaFine]（细层像素）平滑、再按 [ratio]×[ratio] 盒式缩小」
/// 与「先缩小、再在粗层上用这个 σ 平滑」对白噪声的方差增益相同（一维的增益相同，二维可分离，也相同）。
///
/// 为什么不直接用 σ / ratio：盒式缩小把细层上高于粗层奈奎斯特频率的噪声折叠进来，细层上那部分噪声本来会被
/// 平滑核去掉。照 σ / ratio 的话，预览上的残余噪声比导出缩小后多（2 倍时约 1.2 倍，§3.5.10 的判据是 ±20%）。
/// 只对平滑（降噪）用；锐化的核仍是 σ / ratio（它放大细节，按信号而不是噪声对齐）
double lodMatchedSigma(double sigmaFine, double ratio) {
  final n = ratio.round();
  if (n <= 1 || sigmaFine <= 0) return sigmaFine / math.max(ratio, 1.0);
  // 细层：离散高斯 ⊛ n 个点的盒子（归一化），粗层的一个样本 = 它与白噪声的内积
  final rf = (4 * sigmaFine).ceil() + 1;
  final g = fullKernel(discreteGaussianHalf(sigmaFine, rf));
  final h = List<double>.filled(g.length + n - 1, 0);
  for (var i = 0; i < g.length; i++) {
    for (var j = 0; j < n; j++) {
      h[i + j] += g[i] / n;
    }
  }
  // 粗层：盒式平均后的白噪声方差是 1/n，再乘离散高斯的平方和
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

// ── 锐化 ──

/// 锐化核的最大半宽（`sharpen_blur.frag` / `sharpen.frag` 的循环上限 9，`uKernel[3]` 放 10 个权重）
const int kSharpenMaxTaps = 9;

/// 锐化的模糊核：σ = 半径 / [lodScale]（渲染像素），截到 ⌈3σ⌉（1..[kSharpenMaxTaps]）
({List<double> half, int taps}) sharpenKernel(double radiusL0, double lodScale) {
  final sigma = math.max(radiusL0, 0.0) / math.max(lodScale, 1.0);
  final taps = (3 * sigma).ceil().clamp(1, kSharpenMaxTaps);
  return (half: discreteGaussianHalf(sigma, taps), taps: taps);
}

/// 锐化读到的邻域半径（渲染像素）：模糊核的半宽，和蒙版的梯度取样（±r，双线性多 1 个纹素）。画 tile 时
/// 输入要包住 tile ⊕ 它；3×3 的晕边限制（1）不会超过这两者
int sharpenHalo(DocSharpenNode n, double lodScale) {
  final taps = sharpenKernel(n.radius, lodScale).taps;
  final r = math.max(n.radius, 0.0) / math.max(lodScale, 1.0);
  return math.max(taps, r.ceil() + 1);
}

/// 「数量」（0..1，滑块 / 100）→ 细节的增益
double sharpenGain(double amount) => amount * kSharpenGainPerAmount;

/// 滑块 100 时细节的增益（滑块 / 100 × 它）
const double kSharpenGainPerAmount = 1.0;

/// 晕边限制：亮度超出 3×3 邻域 [min, max] 的量 e 压缩成 e·L / (e + L)，L = base + rel·(max − min)（编码值）
const ({double base, double rel}) kSharpenHaloLimit = (base: 0.02, rel: 0.15);

/// 测试用：替换 [kSharpenHaloLimit]（频率响应的测试把 L 设得很大，只量线性的部分）
({double base, double rel})? debugSharpenHaloLimit;

// ── 降噪 ──

/// 明度降噪空间核的 σ（L0 像素）：各 LOD 覆盖同样的 L0 范围
const double kDenoiseLumaSigmaL0 = 1.5;

/// 明度的值域 σ 在粗 LOD 上除以 (2^k)^它。旧的是除以 2^k（「盒式平均把噪声降到 1/2^k」，只对白噪声成立）；空间核已经
/// 按噪声方差对齐之后再这样除，预览比导出缩小后的噪声多（合成噪声 k = 1 时 1.16 倍；真实 RAW 的噪声在像素之间相关，
/// 缩小时降得更少，预览上更明显）。量过 1、0.75、0.5、0.25：合成源图的噪声量比 1.16 / 1.10 / 1.05 / 1.01（k = 1），
/// PANA7231 的三个局部（明度 25 / 50 / 100）0.98–1.22，取 0.25
const double kDenoiseLumaRangeLodExponent = 0.25;

/// 明度核的最大半宽（`denoise.frag` 的循环上限 9 = 2·4 + 1，`uLumaKernel[3]`）
const int kDenoiseLumaMaxTaps = 4;

/// 颜色核在低分辨率上的最大半宽（`denoise_chroma.frag` 的循环上限 15 = 2·7 + 1，`uKernel[4]`）
const int kDenoiseChromaMaxTaps = 7;

/// 「颜色」滑块（0..1）到这个值时滤波结果完全替换原来的色度（混合比例 = min(1, 颜色 / 它)）。旧算法的混合比例就是
/// 滑块值（25 时只去掉约 1/4 的色噪）。这里让 25 起完全替换，0–25 是部分替换，再往上加的是半径和值域（色块更大、
/// 颜色更容易渗）。同一场景 ISO 204800 对 ISO 6400 参照验证过（阶段 6 子步骤 e）：平坦区域的色噪 25 时 6.9–9.7（a*b* 标准差；
/// 混合比例 = 滑块值时 14.9–19.2，参照 3.0–4.2），有颜色的区域没有量出被抹淡
const double kDenoiseColorFullAt = 0.25;

/// 低分辨率上交叉双边的亮度值域 σ（编码值）：块平均之后亮度的噪声远小于它，真实的边缘（≥ 0.05）大于它
const double kDenoiseChromaLumaSigma = 0.04;

/// 降噪一次渲染要用的全部参数（`denoise_chroma_down.frag` / `denoise_chroma.frag` / `denoise.frag` 的 uniform）
final class DenoisePlan {
  /// 明度：混合比例 0..1（0 = 不做）、一维空间核（2·taps + 1 个）、值域 σ
  final double lumaMix;
  final List<double> lumaKernel;
  final int lumaTaps;
  final double lumaSigma;

  /// 颜色：混合比例 0..1（0 = 不做）、低分辨率因子 f（1 / 2 / 4）、低分辨率上的一维空间核、值域 σ（色度差、亮度差）、
  /// 上采样的引导 σ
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

  /// [n] 在规范层上（1 个规范像素 = [lodScale] 个 L0 像素）的参数
  factory DenoisePlan.of(DocDenoiseNode n, double lodScale) {
    final lod = math.max(lodScale, 1.0);
    // 明度：L0 上 σ = 1.5 px，粗 LOD 上按噪声方差对齐（[lodMatchedSigma]），截到 ⌈2σ⌉；值域 σ ÷ 2^(k/4)
    // （[kDenoiseLumaRangeLodExponent]）
    final ls = lodMatchedSigma(kDenoiseLumaSigmaL0, lod);
    final lt = (2 * ls).ceil().clamp(1, kDenoiseLumaMaxTaps);
    // 颜色：因子 f 让一个低分辨率像素在 k ≤ 2 时都是 L0 的 4×4（S = f·2^k = 4），这几层的低分辨率输入统计上相同、
    // 核也相同；k ≥ 3 时 S > 4，核按噪声方差从 S = 4 的那一层对齐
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

  /// 降噪读到的邻域半径（规范层的像素）：明度核的半宽；颜色在低分辨率上读 ±chromaTaps 个块、上采样再多 1 块、
  /// 引导取块中心。按区域降噪、输入不是整层时，输入要包住输出 ⊕ 它
  int get halo {
    var h = hasLuma ? lumaTaps : 0;
    if (hasColor) h = math.max(h, (chromaTaps + 2) * factor);
    return h;
  }
}
