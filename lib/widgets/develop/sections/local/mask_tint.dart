import 'dart:ui';

/// 蒙版提示的透明度上限：覆盖率 1 时的红色不透明度
const double kMaskTintOpacity = 0.35;

/// 蒙版提示（红色、半透明，透明度 = [kMaskTintOpacity] × 覆盖率）。蒙版图是渲染图 maskView 的
/// 输出：预乘白色 (c, c, c, c)。
///
/// 透明度必须取 **alpha**：`ColorFilter.matrix` 作用在非预乘颜色上，(c, c, c, c) 解预乘后是
/// (1, 1, 1, c)。以前按 R 取透明度，覆盖率只要 > 0（8 位里 ≥ 1/255）就是满的红色，等于把蒙版
/// 阈值化：软边、明亮度范围的过渡看不出来，反相后「覆盖率 < 1」的地方全部变红（5c 手测 B8 / D1）
const ColorFilter kMaskTintFilter = ColorFilter.matrix(<double>[
  0, 0, 0, 0, 230, //
  0, 0, 0, 0, 40,
  0, 0, 0, 0, 40,
  0, 0, 0, kMaskTintOpacity, 0,
]);
