import 'dart:math' as math;
import 'dart:typed_data';

/// shader 的 float（float32）在 Dart 里的算术：只依赖 uniform 的商、倒数在这里算好，当 uniform 传进去。
///
/// **为什么不在 shader 里除**：GPU 上的 `a / b` 不是精确舍入的除法——手机的 Adreno 和开发机的 Windows GPU 上都
/// 像 `a · rcp(b)`，约 15% 的除数上差一个末位（2^-24）；主机测试的软件光栅化器做的是精确的除法，所以主机上的
/// 渲染测试测不到。差一个末位的比例乘上几千像素的坐标就是万分之几个像素，进了插值权重就有像素差 1 级
/// （`geometry_warp.frag` 原来的 `texels / size`：没编辑过的照片在这些层宽上不再逐位等于源图；阶段 6 审查的收尾，
/// 第 13 项）。在这里算出来的是同一个数，各个后端都一样；与除法精确的后端原来在 shader 里算的逐位相同。
/// `test/architecture_test.dart` 扫 .frag 里两个操作数都只来自 uniform 的除法。
final Float32List _f = Float32List(1);

/// [v] 舍入成 float32（uniform 写进 shader 时就是这个值）
double f32(double v) {
  _f[0] = v;
  return _f[0];
}

/// float32 的 `a / b`，精确舍入：两个数先舍入成 float32，在双精度里相除，再舍入成 float32
/// （双精度有 53 位，两个 24 位的数的商先舍入到 53 位再舍入到 24 位，与直接舍入到 24 位相同）
double f32Div(double a, double b) => f32(f32(a) / f32(b));

/// float32 的 `a * b`，精确舍入（两个 24 位的数的积在双精度里是精确的）
double f32Mul(double a, double b) => f32(f32(a) * f32(b));

/// 双边滤波的值域权重 `exp(−d² · k)` 里的 k = 1 / (2σ²)，按 shader 原来的算式在 float32 里算：
/// σ 的下限 1e-4，`(2·σ)·σ`，再取倒数（`denoise.frag` / `denoise_chroma.frag`）
double f32Inv2Sigma2(double sigma) {
  final s = math.max(f32(sigma), f32(1e-4));
  return f32Div(1.0, f32Mul(2.0 * s, s));
}
