import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// 影调曲线：对比度、高光、阴影、白色、黑色五个滑块合成的一条 1D 亮度曲线（shader 审计 E2、E3、
/// Q3、Q4）。全局（develop.frag）和局部（local_apply.frag）用同一个函数、同一种表。
///
/// **在哪个空间**：横轴、纵轴都是「感知亮度」v = P(Y)，P 是 sRGB 的编码函数（Y > 1 时按同一个幂函数
/// 延伸），Y 是线性光的 BT.709 亮度。shader 里 `rgb *= P⁻¹(F(P(Y))) / Y`：按比例作用于线性 RGB，
/// 色相、色度比例不变。
///
/// **F 的构造**（全部在 v 上，依次复合；每一段都单调递增，所以复合也单调）：
/// 1. 黑色 b：正 = 提亮暗部（Lightroom 方向）：v + b·A·bump(v / L)，bump(0) = 0，纯黑不动；
///    负 = 压黑：v − |b|·A′·(1 − v/L)²，最暗的一段压到 0（在 0 附近用二次函数平滑接上，不是硬折）。
/// 2. 白色 w：v + w·A·smoothstep(w0, 1, v)，v ≥ 1 时是常数平移。
/// 3. 阴影 s：v + s·A±·bump(v / L)，峰值在 L/3。
/// 4. 高光 h：v + h·A·smoothstep(h0, 1, v)，v ≥ 1 时是常数平移（推过曝光的高光一起拉回）。
/// 5. 对比度 c：以中灰 P(0.18) 为支点的 S 曲线，0 → 0、1 → 1 固定，支点处斜率 2^c，
///    两端斜率 2^−c（软趾、软肩）；v > 1 时按端点斜率直线延伸。两半各是一段 Schlick gain。
/// 每一段负方向的幅度都按「这一段的最小斜率 ≥ 0.25」选（bump′ 的最小值 −2.25、smoothstep′ 的最大值
/// 1.5 / 宽度），所以单调靠构造保证；`test/render/tone_curve_test.dart` 再在 [0, 1.5] 上扫描全部
/// 端点组合兜底。F(0) = 0：纯黑一直是纯黑，`T(Y)/Y` 在 Y → 0 处是有限的（等于第一段表的斜率）。
///
/// **表**：[samples] 个点在 v ∈ [0, [vMax]] 上按 u = ln(1 + v/[knee]) 等距（暗部密、亮部疏：曲率大的
/// 黑色 / 阴影段在暗部；0 附近 u 与 v 成正比，所以第一段插值对 v 仍是线性的，T(Y)/Y 在 Y → 0 处有限），
/// shader 里在 u 上线性插值（分段线性插值保持单调）。v > [vMax] 时五段都已经是平移或直线，F 是仿射的：
/// 按 [tailSlope] 直线外推，所以曝光推到多高都单调。
///
/// **宽照片**（[wide]，`core/wide.frag`）：白以上还有内容，表伸到 [wideTop]，高光的负方向换成一段一直压缩到
/// 那里的曲线（[ToneParams.wide]），别的四段相同。
@immutable
final class ToneCurve {
  /// 表的点数（shader 的 `uniform vec4 uTone[32]`）
  static const int samples = 128;

  /// 表覆盖的感知亮度上限（线性亮度 ≈ 2.65）。白色、高光最多各平移 −0.17 / −0.22，
  /// 对比度在 v ≥ 1 时是直线：v ≥ 1.5 时每一段的输入都 ≥ 1，F 是仿射的
  static const double vMax = 1.5;

  /// 宽照片的表覆盖到的感知亮度：线性光里白的 16 倍（`core/wide.frag` 的 TOP）
  static final double wideTop = encodePerceptual(16);

  /// 表的横轴 u = ln(1 + v / knee)（shader 的 TONE_KNEE）
  static const double knee = 0.1;

  /// 表覆盖到的感知亮度：[vMax]，宽照片是 [wideTop]
  final double top;

  /// F(vᵢ)，vᵢ 是第 i 个点的 v
  final Float32List table;

  /// v > top 时的斜率
  final double tailSlope;

  /// 五个滑块都是 0：shader 里整段跳过（逐位不变）
  final bool isIdentity;

  const ToneCurve._(this.top, this.table, this.tailSlope, this.isIdentity);

  /// 滑块值 −100..100。[wide]：给宽照片的 shader 用
  factory ToneCurve.of({
    double contrast = 0,
    double highlights = 0,
    double shadows = 0,
    double whites = 0,
    double blacks = 0,
    bool wide = false,
  }) {
    final top = wide ? wideTop : vMax;
    final p = ToneParams(
      contrast: contrast / 100,
      highlights: highlights / 100,
      shadows: shadows / 100,
      whites: whites / 100,
      blacks: blacks / 100,
      wide: wide,
    );
    final t = Float32List(samples);
    for (var i = 0; i < samples; i++) {
      t[i] = p.map(i == samples - 1 ? top : knee * (math.exp(i / (samples - 1) * math.log(1 + top / knee)) - 1));
    }
    final h = 1e-3;
    final slope = (p.map(top + 2 * h) - p.map(top + h)) / h;
    return ToneCurve._(top, t, slope, p.isIdentity);
  }

  static final identity = ToneCurve.of();

  /// shader 里的查表（同样的插值）：v ≥ 0
  double lookup(double v) {
    final x = math.log(1 + v.clamp(0.0, top) / knee) / math.log(1 + top / knee) * (samples - 1);
    final i = math.min(x.floor(), samples - 2);
    final f = x - i;
    var out = table[i] * (1 - f) + table[i + 1] * f;
    if (v > top) out += (v - top) * tailSlope;
    return out;
  }

  /// 线性亮度 y → 曲线后的线性亮度（与 shader 相同：y 下限 1e-6）
  double apply(double y) {
    if (isIdentity) return y;
    final yc = math.max(y, 1e-6);
    return decodePerceptual(lookup(encodePerceptual(yc)));
  }
}

/// 五个滑块（−1..1）和 F 的解析形式
@immutable
final class ToneParams {
  final double contrast, highlights, shadows, whites, blacks;

  /// 宽照片：高光往回拉时，[highlightFrom] 以上全部压缩，−1 时白的 16 倍正好落到白
  final bool wide;
  const ToneParams({
    this.contrast = 0,
    this.highlights = 0,
    this.shadows = 0,
    this.whites = 0,
    this.blacks = 0,
    this.wide = false,
  });

  bool get isIdentity =>
      contrast == 0 && highlights == 0 && shadows == 0 && whites == 0 && blacks == 0;

  // 各段的形状和幅度（见 [ToneCurve] 的说明）
  static const _blackWidth = 0.35, _blackLift = 0.11, _blackCrush = 0.14;
  static const _whiteFrom = 0.65, _whiteAmount = 0.17;
  static const _shadowWidth = 0.65, _shadowLift = 0.16, _shadowDeepen = 0.07;
  static const highlightFrom = 0.40, wideHighlight = 1.32, _highlightAmount = 0.22;

  /// 中灰（线性 0.18）的感知亮度
  static final double pivot = encodePerceptual(0.18);

  double map(double v) {
    v = _blacks(v);
    v = v + whites * _whiteAmount * _smooth(_whiteFrom, 1, v);
    v = v + shadows * (shadows >= 0 ? _shadowLift : _shadowDeepen) * _bump(v / _shadowWidth);
    if (wide && highlights < 0) {
      final x = math.max(v - highlightFrom, 0.0);
      v = v - x + x / (1 - highlights * wideHighlight * x);
    } else {
      v = v + highlights * _highlightAmount * _smooth(highlightFrom, 1, v);
    }
    return _contrast(v);
  }

  double _blacks(double v) {
    if (blacks >= 0) return v + blacks * _blackLift * _bump(v / _blackWidth);
    final t = v / _blackWidth;
    final w = t < 1 ? (1 - t) * (1 - t) : 0.0;
    final x = v + blacks * _blackCrush * w;
    // 压到 0 的地方不用硬折（max(0, x)），在 ±e 内用二次函数接上：C¹、单调；e ≤ 压黑量的一半，
    // 所以 v = 0 处 x = −压黑量 ≤ −e，F(0) 仍是 0
    final e = math.min(0.05, -0.5 * blacks * _blackCrush);
    if (x <= -e) return 0;
    if (x >= e) return x;
    return (x + e) * (x + e) / (4 * e);
  }

  double _contrast(double v) {
    if (contrast == 0) return v;
    final s = math.pow(2.0, contrast).toDouble();
    if (v > 1) return 1 + (v - 1) / s;
    final c = s - 1;
    double gain(double t) => t / (c * (1 - t) + 1);
    final p = pivot;
    if (v < p) return p * gain((v / p).clamp(0.0, 1.0));
    final u = ((v - p) / (1 - p)).clamp(0.0, 1.0);
    return p + (1 - p) * (1 - gain(1 - u));
  }

  /// 6.75·t·(1 − t)²，t ∈ [0, 1] 外为 0；峰值 1 在 t = 1/3，导数在 [−2.25, 6.75]
  static double _bump(double t) {
    if (t <= 0 || t >= 1) return 0;
    return 6.75 * t * (1 - t) * (1 - t);
  }

  static double _smooth(double a, double b, double x) {
    final t = ((x - a) / (b - a)).clamp(0.0, 1.0);
    return t * t * (3 - 2 * t);
  }
}

/// sRGB 编码函数（Y > 1 时按同一个幂函数延伸）
double encodePerceptual(double y) =>
    y <= 0.0031308 ? 12.92 * y : 1.055 * math.pow(y, 1 / 2.4) - 0.055;

double decodePerceptual(double v) =>
    v <= 0.04045 ? v / 12.92 : math.pow(math.max((v + 0.055) / 1.055, 0.0), 2.4).toDouble();
