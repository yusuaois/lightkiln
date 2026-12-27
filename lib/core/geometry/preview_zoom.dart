import 'dart:math' as math;
import 'dart:ui' show Offset, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show Matrix4;

/// Zoom factors of the preview are relative to fit, which is 1 and the minimum. A percentage is the
/// number of physical pixels per output pixel: 100% is 1:1.

/// Upper limit: this many times 1:1, but at least this many times fit.
const double kMaxZoom = 8;

/// Factors up to this count as fit (a click opens fullscreen, no readout).
const double kFitZoomTolerance = 1.01;

/// Small images, whose 1:1 is not larger than fit, toggle between fit and this factor.
const double kSmallImageZoom = 2;

/// From this ratio on, image pixels are shown with nearest-neighbor sampling.
const double kPixelZoom = 2;

/// Zoom steps, 1 = 100%. Above the last one each step doubles.
const List<double> kZoomSteps = [0.25, 1 / 3, 0.5, 2 / 3, 1, 1.5, 2, 3, 4, 6, 8];

/// Tolerance for floating-point error when testing for an exact ratio.
const double _ratioEps = 1e-4;

/// Whether [ratio] (1 = 100%) is large enough to show pixels. Exactly 200% is.
bool isPixelZoom(double ratio) => ratio >= kPixelZoom - _ratioEps;

/// How the picture sits in the preview area. Zoom and pan are relative to this.
@immutable
class PreviewFrame {
  /// Logical size of the preview area.
  final Size viewport;

  /// Logical size of the picture at fit, centered in the preview area.
  final Size display;

  /// Output size in pixels. When null there are no percentages and the limit is [kMaxZoom] times
  /// fit.
  final Size? output;

  final double dpr;

  const PreviewFrame({required this.viewport, required this.display, required this.dpr, this.output});

  /// Zoom factor of 1:1.
  double? get oneToOne {
    final out = output;
    if (out == null || display.width <= 0 || dpr <= 0) return null;
    return out.width / (display.width * dpr);
  }

  double get maxZoom => math.max(kMaxZoom, kMaxZoom * (oneToOne ?? 0));

  /// Ratio of the factor [zoom], 1 = 100%.
  double? ratioOf(double zoom) {
    final one = oneToOne;
    return one == null ? null : zoom / one;
  }

  /// Whether [zoom] is a whole multiple of 1:1. Every pixel is then exact once the picture origin
  /// is on a physical pixel.
  bool isWholeRatio(double zoom) {
    final r = ratioOf(zoom);
    if (r == null) return false;
    final whole = r.roundToDouble();
    return whole >= 1 && (r - whole).abs() <= _ratioEps * whole;
  }

  /// Next larger step, up to the limit.
  double stepUp(double zoom) => _step(zoom, up: true);

  /// Next smaller step, down to fit.
  double stepDown(double zoom) => _step(zoom, up: false);

  double _step(double zoom, {required bool up}) {
    // Without a known 1:1, the steps are multiples of fit.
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

  /// Target of the zoom toggle: from fit to 1:1 ([kSmallImageZoom] for small images), otherwise
  /// back to fit.
  double toggled(double zoom) {
    if (zoom > kFitZoomTolerance) return 1;
    final one = oneToOne;
    return one == null || one <= kFitZoomTolerance ? kSmallImageZoom : one;
  }

  /// The point of the photo nearest to [at] in the preview area under [m]. Points in the margin
  /// move to the edge of the photo.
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

  /// Position in the preview area of a point of the photo under [m].
  ///
  /// Points of the photo are display coordinates at fit, with the origin at its top left.
  Offset toViewport(Matrix4 m, Offset at) {
    final s = m.getMaxScaleOnAxis(), t = m.getTranslation();
    return Offset(
      t.x + s * ((viewport.width - display.width) / 2 + at.dx),
      t.y + s * ((viewport.height - display.height) / 2 + at.dy),
    );
  }

  /// Inverse of [toViewport].
  Offset toPicture(Matrix4 m, Offset at) {
    final s = m.getMaxScaleOnAxis(), t = m.getTranslation();
    return Offset(
      (at.dx - t.x) / s - (viewport.width - display.width) / 2,
      (at.dy - t.y) / s - (viewport.height - display.height) / 2,
    );
  }

  /// Zooms from [m] to [zoom] around [focal] in the preview area, then moves the picture within its
  /// bounds.
  Matrix4 zoomTo(Matrix4 m, double zoom, Offset focal) {
    final s = zoom.clamp(1.0, maxZoom);
    if (s <= 1 + 1e-6) return Matrix4.identity();
    final s0 = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    double axis(double t0, double at, double extent) => (at - (at - t0) / s0 * s).clamp(-(s - 1) * extent, 0.0);
    return _matrix(s, axis(t.x, focal.dx, viewport.width), axis(t.y, focal.dy, viewport.height));
  }

  /// Converts the transform [m] made for the preview area [from] to this one.
  ///
  /// Keeps the size on screen (the percentage) and the point of the picture at the center, then
  /// moves it within the bounds. The zoom is clamped between fit and the limit.
  Matrix4 refit(Matrix4 m, PreviewFrame from) {
    final s0 = m.getMaxScaleOnAxis();
    if (s0 <= 1 + 1e-6) return Matrix4.identity();
    if (from == this) return m.clone();
    final s = math.min(s0 * from.display.width * from.dpr / (display.width * dpr), maxZoom);
    if (!(s > 1 + 1e-6)) return Matrix4.identity();
    final t = m.getTranslation();
    double axis(double t0, double v0, double d0, double v1, double d1) {
      // Point of the picture at the center of the preview area, 0–1.
      final n = d0 <= 0 ? 0.5 : ((v0 / 2 - t0) / s0 - (v0 - d0) / 2) / d0;
      return (v1 / 2 - s * ((v1 - d1) / 2 + n * d1)).clamp(-(s - 1) * v1, 0.0);
    }

    return _matrix(
      s,
      axis(t.x, from.viewport.width, from.display.width, viewport.width, display.width),
      axis(t.y, from.viewport.height, from.display.height, viewport.height, display.height),
    );
  }

  /// Physical screen position of the picture's top left. [origin] is the logical position of the
  /// preview area.
  Offset originOnScreen(Matrix4 m, Offset origin) {
    final s = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    return Offset(
      (origin.dx + t.x + s * (viewport.width - display.width) / 2) * dpr,
      (origin.dy + t.y + s * (viewport.height - display.height) / 2) * dpr,
    );
  }

  /// Rounds the pan so that the picture origin is on a whole physical pixel.
  ///
  /// Takes the nearest one, or the next one inside when that is out of bounds. An axis that can pan
  /// by less than one physical pixel is left alone.
  Matrix4 align(Matrix4 m, Offset origin) {
    final s = m.getMaxScaleOnAxis();
    final t = m.getTranslation();
    final at = originOnScreen(m, origin);
    double axis(double t0, double phys, double extent) {
      final lo = -(s - 1) * extent;
      if (-lo * dpr < 1) return t0;
      double to(double whole) => t0 + (whole - phys) / dpr;
      final near = phys.roundToDouble();
      // Already on a whole pixel, apart from rounding: change nothing.
      if ((near - phys).abs() < 1e-6) return t0;
      // Bounds missed only by rounding still count as inside.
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
