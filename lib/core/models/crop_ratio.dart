import 'package:flutter/foundation.dart';

import 'crop_params.dart';

/// 裁剪面板上的比例。[free]：随便拖；[original]：照片摆正以后、裁剪以前的宽高比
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

  /// 横竖对调以后不一样的
  bool get canSwap => this != free && this != r1x1;
}

/// 裁剪框锁住的比例。只是界面上的状态，不存进编辑里：再进裁剪时照当时的框 [recognize]
@immutable
class CropAspect {
  const CropAspect(this.ratio, {this.swapped = false});

  static const free = CropAspect(CropRatio.free);

  final CropRatio ratio;

  /// 横竖对调（3:2 成了 2:3）
  final bool swapped;

  bool get locked => ratio != CropRatio.free;

  /// 宽 ÷ 高；[photo] 是裁剪以前的画面的宽 ÷ 高。[free] 是 null
  double? of(double photo) {
    if (!locked) return null;
    final a = ratio == CropRatio.original ? photo : ratio.w / ratio.h;
    return swapped ? 1 / a : a;
  }

  /// 画面转 90° 以后同一个框是什么比例。[CropRatio.original] 跟着画面自己就倒过来了
  CropAspect get turned => ratio.canSwap && ratio != CropRatio.original ? CropAspect(ratio, swapped: !swapped) : this;

  /// 横竖对调
  CropAspect get swap => ratio.canSwap ? CropAspect(ratio, swapped: !swapped) : this;

  /// [crop] 的框是哪个比例：差不到 0.5% 就算。没有裁过、和哪个都不像时是 [free]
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
