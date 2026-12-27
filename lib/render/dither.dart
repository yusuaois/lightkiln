import 'graph/v2/named_uniforms.dart';

/// Dither for 8-bit quantization (`quantize8` in the shaders).
///
/// All intermediates of the render graph are 8-bit. Without noise, a smooth gradient is quantized
/// into steps that later exposure or curves amplify into bands. Passes that write an 8-bit image
/// therefore round with a uniform dither of ±(0.5 − 1/64) level:
/// - The mean of an area is preserved, and no pixel is more than 1 level off.
/// - Values already on a level do not move. `quantize8Near` returns the input for channels that
///   change by less than 1/8 level, so pixels that a pass does not change stay bit-identical.
/// - All three channels use the same dither, so grays stay gray.
///
/// The dither depends only on the layer pixel index and the salt of the pass, so whole-layer,
/// tiled, cached and exported renders match bit for bit. Each pass has its own salt: with the same
/// dither twice, the second rounding would correlate with the first and shift the mean.
///
/// The last pass of develop and the local adjustments does not dither, because nothing after it
/// amplifies the steps. Canonical-space passes and the warp always dither: documents share their
/// cached results, which must not depend on whether develop follows.
///
/// Coverage, masks, sharpening, retouch tools and 16-bit intermediates are not dithered.
const bool kDither8 = true;

/// Turns the dither off for tests and comparisons. Part of the render cache keys.
bool debugDisableDither = false;

/// Whether quantization dithers now.
bool get ditherNow => kDither8 && !debugDisableDither;

/// Also dithers the last pass of develop and the local adjustments, for measurements. Part of the
/// render cache keys.
bool debugDitherLastPass = false;

/// Dither salt of each pass: small integers, the third coordinate of the hash in the shader.
abstract final class DitherSalt {
  static const double denoise = 1;
  static const double pyramid = 2;
  static const double warp = 3;
  static const double develop = 4;

  /// Returns the salt of the local adjustment at [index], counting `LocalApply` and `HistoryApply`
  /// nodes together in graph order.
  static double local(int index) => 16.0 + index;
}

/// Binds `uDither`.
///
/// [originX] and [originY] are the layer pixel index of the canvas origin: 0 for passes whose
/// canvas is translated to layer coordinates (denoise, pyramid, warp), otherwise the top-left
/// corner of the drawn rectangle.
void bindDither(NamedUniforms u, double salt, {int originX = 0, int originY = 0, bool enabled = true}) {
  u.vec4('uDither', originX.toDouble(), originY.toDouble(), ditherNow && enabled ? 1 : 0, salt);
}
