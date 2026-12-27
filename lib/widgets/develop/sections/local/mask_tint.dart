import 'dart:ui';

/// Maximum opacity of the mask hint: that of the red at coverage 1.
const double kMaskTintOpacity = 0.35;

/// Color of the mask hint: translucent red with opacity [kMaskTintOpacity] × coverage. The mask
/// image is the maskView output of the render graph, premultiplied white (c, c, c, c).
///
/// The opacity must come from **alpha**: `ColorFilter.matrix` works on unpremultiplied colors,
/// where (c, c, c, c) becomes (1, 1, 1, c). Taken from R, any coverage above 0 would be solid red,
/// and soft edges would be lost.
const ColorFilter kMaskTintFilter = ColorFilter.matrix(<double>[
  0, 0, 0, 0, 230, //
  0, 0, 0, 0, 40,
  0, 0, 0, 0, 40,
  0, 0, 0, kMaskTintOpacity, 0,
]);
