import 'package:flutter/foundation.dart';

import 'crop_params.dart';

/// Ratios of the crop panel. [free] has no limit, [original] is the ratio of the oriented,
/// uncropped photo.
enum CropRatio {
  free,
  original,
  r1x1(1, 1),
  r3x2(3, 2),
  r4x3(4, 3),
  r5x4(5, 4),
  r16x9(16, 9);

  const CropRatio([this.w = 0, this.h = 0]);

  final int w, h;

  /// Whether swapping width and height gives a different ratio.
  bool get canSwap => this != free && this != r1x1;
}

/// Locked ratio of the crop box. UI state only: when cropping starts again, [recognize] derives it
/// from the box.
@immutable
class CropAspect {
  const CropAspect(this.ratio, {this.swapped = false});

  static const free = CropAspect(CropRatio.free);

  final CropRatio ratio;

  /// Whether width and height are swapped (3:2 becomes 2:3).
  final bool swapped;

  bool get locked => ratio != CropRatio.free;

  /// Width / height, null for [free]. [photo] is the width / height of the uncropped picture.
  double? of(double photo) {
    if (!locked) return null;
    final a = ratio == CropRatio.original ? photo : ratio.w / ratio.h;
    return swapped ? 1 / a : a;
  }

  /// Ratio of the same box after a 90° turn. [CropRatio.original] turns with the picture.
  CropAspect get turned => ratio.canSwap && ratio != CropRatio.original ? CropAspect(ratio, swapped: !swapped) : this;

  /// The ratio with width and height swapped.
  CropAspect get swap => ratio.canSwap ? CropAspect(ratio, swapped: !swapped) : this;

  /// Finds the ratio of the box of [crop], within 0.5%. [free] when uncropped or nothing matches.
  static CropAspect recognize(CropParams crop, double photo) {
    if (crop.width == 1 && crop.height == 1) return free;
    final now = crop.width / crop.height * photo;
    final fixed = CropRatio.values.where((r) => r.w > 0);
    for (final a in [
      const CropAspect(CropRatio.original),
      for (final r in fixed) CropAspect(r),
      for (final r in fixed) CropAspect(r, swapped: true),
      const CropAspect(CropRatio.original, swapped: true),
    ]) {
      if ((now / a.of(photo)! - 1).abs() < 0.005) return a;
    }
    return free;
  }

  @override
  bool operator ==(Object other) => other is CropAspect && other.ratio == ratio && other.swapped == swapped;

  @override
  int get hashCode => Object.hash(ratio, swapped);
}
