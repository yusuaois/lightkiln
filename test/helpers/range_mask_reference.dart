// 明亮度范围蒙版的参照：shader 里 rangeMask 的那一段（local_apply.frag、mask_compose.frag、history_apply.frag 逐字相同），
// 用 double 逐句算
import 'dart:math' as math;

/// GLSL 的 smoothstep
double glslSmoothstep(double e0, double e1, double x) {
  final t = ((x - e0) / (e1 - e0)).clamp(0.0, 1.0);
  return t * t * (3 - 2 * t);
}

/// GLSL 的 step(edge, x)
double glslStep(double edge, double x) => x < edge ? 0 : 1;

/// rangeMask 在亮度 [lum] 处的值。[r]：交给 shader 的四个数（`MaskFoldItem.range` 的 a）
double rangeMaskOf((double, double, double, double) r, double lum) {
  if (r.$1 < 0.5) return 1 - glslSmoothstep(0, 0.75, lum);
  if (r.$1 < 1.5) return glslSmoothstep(0, 0.5, lum) * (1 - glslSmoothstep(0.5, 1, lum));
  if (r.$1 < 2.5) return glslSmoothstep(0.25, 1, lum);
  double edgeUp(double lo, double hi, double x) => hi - lo < 1e-6 ? glslStep(hi, x) : glslSmoothstep(lo, hi, x);
  final f = math.max(r.$4, 0.0);
  return edgeUp(r.$2 - f, r.$2, lum) * (1 - edgeUp(r.$3, r.$3 + f, lum));
}

/// 羽化是 0 时两端各让出的量
const double kHardEdgeSlack = 1e-4;

/// 自己定两端的曲线按规则该选中多少，不经过交给 shader 的数：[hi] ≥ 1 没有上限；羽化是 0 时两端都算在内
/// （各让出 [kHardEdgeSlack]）
double customRangeOf(double lo, double hi, double feather, double lum) {
  if (feather < 1e-6) {
    return lum >= lo - kHardEdgeSlack && (hi >= 1 || lum < hi + kHardEdgeSlack) ? 1 : 0;
  }
  final below = glslSmoothstep(lo - feather, lo, lum);
  return hi >= 1 ? below : below * (1 - glslSmoothstep(hi, hi + feather, lum));
}
