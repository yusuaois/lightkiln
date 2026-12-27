// Reference for the luminance range mask: the rangeMask block of the shaders (identical in
// local_apply.frag, mask_compose.frag and history_apply.frag), statement by statement in double.
import 'dart:math' as math;

/// smoothstep as in GLSL.
double glslSmoothstep(double e0, double e1, double x) {
  final t = ((x - e0) / (e1 - e0)).clamp(0.0, 1.0);
  return t * t * (3 - 2 * t);
}

/// step(edge, x) as in GLSL.
double glslStep(double edge, double x) => x < edge ? 0 : 1;

/// Value of rangeMask at luminance [lum]. [r] holds the four numbers passed to the shader (a of
/// `MaskFoldItem.range`).
double rangeMaskOf((double, double, double, double) r, double lum) {
  if (r.$1 < 0.5) return 1 - glslSmoothstep(0, 0.75, lum);
  if (r.$1 < 1.5) return glslSmoothstep(0, 0.5, lum) * (1 - glslSmoothstep(0.5, 1, lum));
  if (r.$1 < 2.5) return glslSmoothstep(0.25, 1, lum);
  double edgeUp(double lo, double hi, double x) => hi - lo < 1e-6 ? glslStep(hi, x) : glslSmoothstep(lo, hi, x);
  final f = math.max(r.$4, 0.0);
  return edgeUp(r.$2 - f, r.$2, lum) * (1 - edgeUp(r.$3, r.$3 + f, lum));
}

/// Slack added at both ends when the feather is 0.
const double kHardEdgeSlack = 1e-4;

/// How much a custom range should select by its definition, independent of the numbers passed to
/// the shader. There is no upper limit when [hi] ≥ 1. With feather 0 both ends are included, with a
/// slack of [kHardEdgeSlack].
double customRangeOf(double lo, double hi, double feather, double lum) {
  if (feather < 1e-6) {
    return lum >= lo - kHardEdgeSlack && (hi >= 1 || lum < hi + kHardEdgeSlack) ? 1 : 0;
  }
  final below = glslSmoothstep(lo - feather, lo, lum);
  return hi >= 1 ? below : below * (1 - glslSmoothstep(hi, hi + feather, lum));
}
