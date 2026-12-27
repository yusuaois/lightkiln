import 'dart:math' as math;
import 'dart:typed_data';

/// Arithmetic of shader floats (float32) in Dart, for quotients that depend only on uniforms.
///
/// Do not divide in the shader: on some GPUs `a / b` is `a · rcp(b)` and off in the last bit for
/// some divisors. Multiplied by a coordinate of thousands of pixels, that is enough to change
/// interpolation weights and pixels. Computed here, every backend gets the same number.
final Float32List _f = Float32List(1);

/// Rounds [v] to float32, the value a uniform has in the shader.
double f32(double v) {
  _f[0] = v;
  return _f[0];
}

/// Returns the correctly rounded float32 `a / b`. Dividing in double and rounding again gives the
/// same result.
double f32Div(double a, double b) => f32(f32(a) / f32(b));

/// Returns the correctly rounded float32 `a * b`. The product is exact in double.
double f32Mul(double a, double b) => f32(f32(a) * f32(b));

/// Returns the quotient that the shader wrote as `x / c` with a literal constant c, computed as `x
/// · (1 / c)` with a rounded reciprocal.
///
/// SkSL compiles a division by a constant this way, and it differs from [f32Div] in the last bit
/// for about half of all x. Use [f32Div] when both operands were variables.
double f32DivByConst(double x, double c) => f32Mul(x, f32Div(1.0, c));

/// Returns k = 1 / (2σ²) of the bilateral range weight `exp(−d² · k)` in denoise.frag and
/// denoise_chroma.frag, with σ at least 1e-4.
double f32Inv2Sigma2(double sigma) {
  final s = math.max(f32(sigma), f32(1e-4));
  return f32Div(1.0, f32Mul(2.0 * s, s));
}
