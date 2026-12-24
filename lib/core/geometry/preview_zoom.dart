import 'dart:math' as math;
import 'dart:ui' show Offset, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show Matrix4;

/// 预览的缩放倍数都相对于适应窗口（1 = 适应窗口，也是下限）；百分比是「输出的一个像素占屏幕几个物理像素」，
/// 100 % 就是 1:1。

/// 上限：1:1 的这么多倍，但不低于适应窗口的这么多倍
const double kMaxZoom = 8;

/// 倍数不超过它就当作适应窗口（单击进全屏、不显示读数）
const double kFitZoomTolerance = 1.01;

/// 小图（1:1 不比适应窗口大）在适应窗口和它之间切换
const double kSmallImageZoom = 2;

/// 从这个比例起，显示照片的像素（最近邻），不再平滑
const double kPixelZoom = 2;

/// 放大 / 缩小一档的档位（100 % = 1），再往上每档 ×2
const List<double> kZoomSteps = [0.25, 1 / 3, 0.5, 2 / 3, 1, 1.5, 2, 3, 4, 6, 8];

/// 判断「正好是某个比例」时的余量（浮点的误差）
const double _ratioEps = 1e-4;

/// [ratio]（100 % = 1）到了显示像素的门槛；正好 200 % 算到了
bool isPixelZoom(double ratio) => ratio >= kPixelZoom - _ratioEps;

/// 画面摆在什么样的预览区里：缩放倍数、平移都是相对它说的
@immutable
class PreviewFrame {
  /// 预览区的逻辑尺寸
  final Size viewport;

  /// 适应窗口时画面的逻辑尺寸（在预览区里居中）
  final Size display;

  /// 输出的像素尺寸；不知道时为 null（没有百分比，上限是适应窗口的 [kMaxZoom] 倍）
  final Size? output;

  final double dpr;

  const PreviewFrame({required this.viewport, required this.display, required this.dpr, this.output});

  /// 1:1 时的倍数
  double? get oneToOne {
    final out = output;
    if (out == null || display.width <= 0 || dpr <= 0) return null;
    return out.width / (display.width * dpr);
  }

  double get maxZoom => math.max(kMaxZoom, kMaxZoom * (oneToOne ?? 0));

  /// 倍数 [zoom] 是百分之几（100 % = 1）
  double? ratioOf(double zoom) {
    final one = oneToOne;
    return one == null ? null : zoom / one;
  }

  /// 1:1 的整数倍：画面的原点落在整的物理像素上时，每个像素都落准
  bool isWholeRatio(double zoom) {
    final r = ratioOf(zoom);
    if (r == null) return false;
    final whole = r.roundToDouble();
    return whole >= 1 && (r - whole).abs() <= _ratioEps * whole;
  }

  /// 大一档的倍数（到上限为止）
  double stepUp(double zoom) => _step(zoom, up: true);

  /// 小一档的倍数（比适应窗口小的就是适应窗口）
  double stepDown(double zoom) => _step(zoom, up: false);

  double _step(double zoom, {required bool up}) {
    // 不知道 1:1 时按适应窗口的倍数走档
    final one = oneToOne ?? 1;
    final max = maxZoom;
    final steps = [for (final s in kZoomSteps) s * one];
    while (steps.last < max) {
      steps.add(steps.last * 2);
    }
    final valid = [1.0, for (final s in steps) if (s > 1 && s < max) s, max];
    const near = 1e-3;
    return up
        ? valid.firstWhere((s) => s > zoom * (1 + near), orElse: () => max)
        : valid.lastWhere((s) => s < zoom * (1 - near), orElse: () => 1);
  }

  /// 按切换键时去的倍数：适应窗口时到 1:1（小图到 [kSmallImageZoom]），否则回到适应窗口
  double toggled(double zoom) {
    if (zoom > kFitZoomTolerance) return 1;
    final one = oneToOne;
    return one == null || one <= kFitZoomTolerance ? kSmallImageZoom : one;
  }

  /// 变换 [m] 下，预览区里离 [at] 最近的、照片上的位置：[at] 就在照片上时原样，在照片外面的黑边上时收到照片的边上
  Offset nearestOnPicture(Matrix4 m, Offset at) {
    final s = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    double axis(double v, double t0, double extent, double size) {
      final from = t0 + s * (extent - size) / 2;
      return v.clamp(from, from + s * size);
    }

    return Offset(
      axis(at.dx, t.x, viewport.width, display.width),
      axis(at.dy, t.y, viewport.height, display.height),
    );
  }

  /// 照片上的一点（适应窗口时的显示坐标，原点是照片的左上角）在变换 [m] 下、在预览区里的位置
  Offset toViewport(Matrix4 m, Offset at) {
    final s = m.getMaxScaleOnAxis(), t = m.getTranslation();
    return Offset(
      t.x + s * ((viewport.width - display.width) / 2 + at.dx),
      t.y + s * ((viewport.height - display.height) / 2 + at.dy),
    );
  }

  /// [toViewport] 的反函数
  Offset toPicture(Matrix4 m, Offset at) {
    final s = m.getMaxScaleOnAxis(), t = m.getTranslation();
    return Offset(
      (at.dx - t.x) / s - (viewport.width - display.width) / 2,
      (at.dy - t.y) / s - (viewport.height - display.height) / 2,
    );
  }

  /// 从 [m] 缩放到 [zoom]，预览区里的 [focal] 处看到的那一点不动（到了边上时收进边界）
  Matrix4 zoomTo(Matrix4 m, double zoom, Offset focal) {
    final s = zoom.clamp(1.0, maxZoom);
    if (s <= 1 + 1e-6) return Matrix4.identity();
    final s0 = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    double axis(double t0, double at, double extent) => (at - (at - t0) / s0 * s).clamp(-(s - 1) * extent, 0.0);
    return _matrix(s, axis(t.x, focal.dx, viewport.width), axis(t.y, focal.dy, viewport.height));
  }

  /// 在另一个预览区 [from] 里定的变换 [m] 换到这里：画面在屏幕上的大小（百分比）不变，预览区正中仍是画面上的
  /// 同一点，平移收进边界（放大后的内容盖住预览区）。小于适应窗口时是适应窗口，大于上限时是上限
  Matrix4 refit(Matrix4 m, PreviewFrame from) {
    final s0 = m.getMaxScaleOnAxis();
    if (s0 <= 1 + 1e-6) return Matrix4.identity();
    if (from == this) return m.clone();
    final s = math.min(s0 * from.display.width * from.dpr / (display.width * dpr), maxZoom);
    if (!(s > 1 + 1e-6)) return Matrix4.identity();
    final t = m.getTranslation();
    double axis(double t0, double v0, double d0, double v1, double d1) {
      // 预览区正中看到的是画面上的哪一点（0..1，相对画面；画面居中）
      final n = d0 <= 0 ? 0.5 : ((v0 / 2 - t0) / s0 - (v0 - d0) / 2) / d0;
      return (v1 / 2 - s * ((v1 - d1) / 2 + n * d1)).clamp(-(s - 1) * v1, 0.0);
    }

    return _matrix(
      s,
      axis(t.x, from.viewport.width, from.display.width, viewport.width, display.width),
      axis(t.y, from.viewport.height, from.display.height, viewport.height, display.height),
    );
  }

  /// 画面的原点（左上角）在屏幕上的物理坐标；[origin] 是预览区左上角的逻辑坐标
  Offset originOnScreen(Matrix4 m, Offset origin) {
    final s = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    return Offset(
      (origin.dx + t.x + s * (viewport.width - display.width) / 2) * dpr,
      (origin.dy + t.y + s * (viewport.height - display.height) / 2) * dpr,
    );
  }

  /// 平移取整：画面的原点落在整的物理像素上。取最近的，出了边界就取里面那一个；平移的范围不到一个物理像素的方向
  /// 不动
  Matrix4 align(Matrix4 m, Offset origin) {
    final s = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    final at = originOnScreen(m, origin);
    double axis(double t0, double phys, double extent) {
      final lo = -(s - 1) * extent;
      if (-lo * dpr < 1) return t0;
      double to(double whole) => t0 + (whole - phys) / dpr;
      final near = phys.roundToDouble();
      // 已经在整数上（只差浮点误差）：一个数都不变
      if ((near - phys).abs() < 1e-6) return t0;
      // 差一点浮点误差的边界也算在里面
      const eps = 1e-9;
      if (to(near) > eps) return to(near - 1);
      if (to(near) < lo - eps) return to(near + 1);
      return to(near);
    }

    return _matrix(s, axis(t.x, at.dx, viewport.width), axis(t.y, at.dy, viewport.height));
  }

  static Matrix4 _matrix(double s, double tx, double ty) => Matrix4.identity()
    ..translateByDouble(tx, ty, 0, 1)
    ..scaleByDouble(s, s, 1, 1);

  @override
  bool operator ==(Object other) =>
      other is PreviewFrame &&
      other.viewport == viewport &&
      other.display == display &&
      other.output == output &&
      other.dpr == dpr;

  @override
  int get hashCode => Object.hash(viewport, display, output, dpr);
}
