import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart' show Colors;

import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import '../../core/geometry/view_transform.dart';
import '../../input/stroke_input_sampler.dart';

/// When the smoothed tip lags more than this behind the pointer (logical pixels on screen), a line
/// connects the cursor ring to the tip.
const double kBrushLeashAbove = 2;

/// Position of the tip in display coordinates when a line should connect [cursor] to the tip of the
/// current [stroke], otherwise null. [markScale] = 1 / zoom.
Offset? brushLeashEnd(StrokeInputSampler? stroke, Offset? cursor, double markScale) {
  final tip = stroke?.smoothedTip;
  if (tip == null || cursor == null) return null;
  return (tip - cursor).distance > kBrushLeashAbove * markScale ? tip : null;
}

/// Draws a thin line from the center of the cursor ring at [cursor] to the tip at [end], with a dot
/// at the tip. [scale] = 1 / zoom.
void drawBrushLeash(Canvas canvas, Offset cursor, Offset end, {double scale = 1}) {
  final outline = Paint()
    ..color = Colors.black54
    ..strokeWidth = 2.5 * scale;
  final line = Paint()
    ..color = Colors.white
    ..strokeWidth = 1.2 * scale;
  canvas.drawLine(cursor, end, outline);
  canvas.drawLine(cursor, end, line);
  canvas.drawCircle(end, 2.7 * scale, Paint()..color = Colors.black54);
  canvas.drawCircle(end, 2 * scale, Paint()..color = Colors.white);
}

/// Tip of the brush at the cursor: the circle in canonical space around [center] with radius
/// [radiusC], which is the area one point of a stroke paints, as it looks in display coordinates.
///
/// Without lens correction and perspective the geometry is a similarity and the tip stays a circle
/// ([circle]). Otherwise points on the circle are mapped one by one through the geometry chain
/// ([outer]). [inner] is the ring where the coverage starts to fall off, with radius hardness ·
/// radiusC; there is none when the hardness is 0 or 1. Points without an image are skipped, and
/// only the remaining arcs are drawn.
class BrushTip {
  /// Center in display coordinates.
  final Offset at;

  /// Radius of the outer ring in display coordinates when the geometry is a similarity, otherwise
  /// null.
  final double? circle;

  /// Outer and inner ring when the geometry is not a similarity.
  final Path? outer;
  final Path? inner;

  /// Radius of the inner ring relative to the outer one, 0 without an inner ring.
  final double innerRatio;

  /// Bounds of the outer ring in display coordinates.
  final Rect bounds;

  const BrushTip._(this.at, this.circle, this.outer, this.inner, this.innerRatio, this.bounds);

  /// Number of points used to map a circle.
  static const int segments = 96;

  /// Returns null when [center] (canonical space) has no image, outside the domain. [display] is
  /// the known center in display coordinates (the pointer): with a similarity the circle is drawn
  /// there, without a round trip through canonical space.
  static BrushTip? of(
    GeometryChain chain,
    ViewTransform view,
    Vec2 center,
    double radiusC,
    double hardness, {
    Offset? display,
  }) {
    final o = chain.toOutput(center);
    if (o == null) return null;
    final at = display ?? view.outputToDisplay(o);
    final h = hardness.clamp(0.0, 1.0);
    final ratio = h > 0.02 && h < 0.98 ? h : 0.0;
    if (chain.lens.isIdentity && chain.perspective.isIdentity) {
      final s = chain.similarityAt(center)?.scale ?? 1.0;
      final r = view.outputLengthToDisplay(radiusC * s);
      return BrushTip._(at, r, null, null, ratio, Rect.fromCircle(center: at, radius: r));
    }
    final outer = _ring(chain, view, center, radiusC);
    if (outer == null) return null;
    final inner = ratio > 0 ? _ring(chain, view, center, radiusC * ratio)?.$1 : null;
    return BrushTip._(at, null, outer.$1, inner, ratio, outer.$2);
  }

  static (Path, Rect)? _ring(GeometryChain chain, ViewTransform view, Vec2 c, double r) {
    final path = Path();
    var open = false, any = false;
    var l = double.infinity, t = double.infinity, rt = -double.infinity, b = -double.infinity;
    for (var i = 0; i <= segments; i++) {
      final a = i * 2 * math.pi / segments;
      final o = chain.toOutput(Vec2(c.x + r * math.cos(a), c.y + r * math.sin(a)));
      if (o == null) {
        open = false;
        continue;
      }
      final d = view.outputToDisplay(o);
      open ? path.lineTo(d.dx, d.dy) : path.moveTo(d.dx, d.dy);
      open = true;
      any = true;
      l = math.min(l, d.dx);
      t = math.min(t, d.dy);
      rt = math.max(rt, d.dx);
      b = math.max(b, d.dy);
    }
    return any ? (path, Rect.fromLTRB(l, t, rt, b)) : null;
  }

  /// Size of the outer ring on screen in logical pixels: half of the shorter side of its bounds.
  /// [markScale] = 1 / zoom.
  double screenRadius(double markScale) => math.min(bounds.width, bounds.height) / 2 / markScale;

  /// Draws the outer ring in white with thin black edges and the inner one as a thin translucent
  /// line. [markScale] keeps line widths constant on screen.
  void paint(Canvas canvas, {double markScale = 1}) {
    final white = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2 * markScale
      ..color = Colors.white;
    final dark = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.6 * markScale
      ..color = Colors.black54;
    final soft = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8 * markScale
      ..color = const Color(0x99FFFFFF);
    final r = circle;
    if (r != null) {
      canvas.drawCircle(at, r, white);
      canvas.drawCircle(at, r, dark);
      if (innerRatio > 0) canvas.drawCircle(at, r * innerRatio, soft);
      return;
    }
    canvas.drawPath(outer!, white);
    canvas.drawPath(outer!, dark);
    final i = inner;
    if (i != null) canvas.drawPath(i, soft);
  }
}
