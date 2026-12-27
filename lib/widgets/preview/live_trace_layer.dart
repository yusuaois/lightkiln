import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import '../develop/sections/local/mask_tint.dart';

/// Traces: the current stroke in frames without a rendered result, and finished strokes that are
/// not yet in the document on screen ([ViewportRenderState.liveTraces]). Above base and tiles,
/// below the brush overlay.
///
/// Drawn directly on the Canvas in the frame of this layer: a translucent polyline in display
/// coordinates with hard edges and round caps and joins, as wide as the brush at the first point,
/// or per point with pressure for size ([LiveTracePainter.outlineOf]). Local brushes use the color
/// of the mask hint, retouch tools the accent color at 25% opacity ([LiveTrace.color],
/// `retouchTraceColor`).
///
/// No offscreen pass: on phones each one costs several milliseconds and would also wait behind
/// preparation work.
class LiveTraceLayer extends ConsumerWidget {
  const LiveTraceLayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final traces = ref.watch(viewportRenderProvider.select((s) => s.liveTraces));
    if (traces.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: SizedBox.expand(child: CustomPaint(painter: LiveTracePainter(traces))),
    );
  }
}

/// Edge of a retouch trace: maximum width in logical pixels on screen, and opacity.
const double kRetouchTraceEdge = 1.5;
const double kRetouchTraceEdgeAlpha = 0.8;

/// Color of the mask hint, as [kMaskTintFilter] gives it at coverage 1.
const Color kTraceColor = Color.fromARGB(89, 230, 40, 40); // 0.35 × 255 ≈ 89

/// Paints [traces]. Public for tests, which check the geometry in an image.
class LiveTracePainter extends CustomPainter {
  final List<LiveTrace> traces;
  const LiveTracePainter(this.traces);

  /// Polyline of a stroke, a dot for a single point.
  static ui.Path pathOf(LiveTrace t) {
    final path = ui.Path();
    final pts = t.points;
    // Start at [LiveTrace.from]: the part before it is already in the rendered result.
    final first = math.min(math.max(0, t.from), math.max(0, pts.length - 1));
    if (pts.isEmpty) return path;
    path.moveTo(pts[first].dx, pts[first].dy);
    if (pts.length - first == 1) {
      path.lineTo(pts[first].dx, pts[first].dy);
    } else {
      for (var i = first + 1; i < pts.length; i++) {
        path.lineTo(pts[i].dx, pts[i].dy);
      }
    }
    return path;
  }

  /// Outline of a stroke with a width per point ([LiveTrace.scale]): a circle per point and a quad
  /// per segment, whose ends have different widths. All have the same winding and are filled at
  /// once, so overlaps do not get darker.
  ///
  /// [shrink] is subtracted from every radius, for the inside cleared when drawing an edge. Radii
  /// reduced to 0 are not drawn.
  static ui.Path outlineOf(LiveTrace t, {double shrink = 0}) {
    final path = ui.Path()..fillType = ui.PathFillType.nonZero;
    final pts = t.points, scale = t.scale!;
    if (pts.isEmpty) return path;
    final first = math.min(math.max(0, t.from), pts.length - 1);
    double r(int i) => math.max(0.0, t.width * scale[i] / 2 - shrink);
    for (var i = first; i < pts.length; i++) {
      final ri = r(i);
      if (ri > 0) path.addOval(ui.Rect.fromCircle(center: pts[i], radius: ri));
      if (i == first) continue;
      final a = pts[i - 1], b = pts[i];
      final ra = r(i - 1);
      final d = b - a;
      final len = d.distance;
      if (len < 1e-6 || (ra <= 0 && ri <= 0)) continue;
      // Normal (dy, −dx): the quads get the winding of the circles from addOval.
      final nx = d.dy / len, ny = -d.dx / len;
      path
        ..moveTo(a.dx + nx * ra, a.dy + ny * ra)
        ..lineTo(b.dx + nx * ri, b.dy + ny * ri)
        ..lineTo(b.dx - nx * ri, b.dy - ny * ri)
        ..lineTo(a.dx - nx * ra, a.dy - ny * ra)
        ..close();
    }
    return path;
  }

  /// Draws a stroke with a width per point like one of constant width (filled, with an edge for
  /// retouch tools, or only the outline for erasing), but with the shape from [outlineOf].
  void _paintVarying(Canvas canvas, LiveTrace t) {
    final w = t.width;
    final fill = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    final outline = outlineOf(t);
    final c = t.color;
    if (!t.erase) {
      canvas.drawPath(outline, fill..color = c ?? kTraceColor);
      if (c == null) return;
    }
    final edge = (w / 6).clamp(0.5, t.erase ? 2.0 : kRetouchTraceEdge);
    if (!t.erase && w <= 2 * edge) return;
    canvas.saveLayer(null, Paint());
    canvas.drawPath(
      outline,
      fill..color = t.erase ? const Color.fromARGB(200, 230, 40, 40) : c!.withValues(alpha: kRetouchTraceEdgeAlpha),
    );
    if (w > 2 * edge) {
      canvas.drawPath(
        outlineOf(t, shrink: edge),
        Paint()
          ..style = PaintingStyle.fill
          ..isAntiAlias = true
          ..blendMode = BlendMode.clear,
      );
    }
    canvas.restore();
  }

  @override
  void paint(Canvas canvas, Size size) {
    for (final t in traces) {
      if (t.points.isEmpty) continue;
      if (t.scale != null) {
        _paintVarying(canvas, t);
        continue;
      }
      final path = pathOf(t);
      final w = t.width;
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = w
        ..isAntiAlias = true
        ..color = t.color ?? kTraceColor;
      if (!t.erase) {
        // A single draw, so that overlaps with itself do not get darker.
        canvas.drawPath(path, stroke);
        // Retouch traces get an edge in the same color, more opaque: the fill is faint and hard to
        // see over bright content. Only at the outside, so that what is being retouched stays
        // visible.
        final c = t.color;
        if (c != null) _edge(canvas, path, w, c.withValues(alpha: kRetouchTraceEdgeAlpha));
        continue;
      }
      // Erasing: only the outline, to tell it from painting. Its width is 1/6 of the diameter, at
      // most about 2 pixels on screen.
      final edge = (w / 6).clamp(0.5, 2.0);
      canvas.saveLayer(null, Paint());
      canvas.drawPath(path, stroke..color = const Color.fromARGB(200, 230, 40, 40));
      if (w > 2 * edge) {
        canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..strokeWidth = w - 2 * edge
            ..blendMode = BlendMode.clear,
        );
      }
      canvas.restore();
    }
  }

  /// Draws an edge in [color] along the outside of [path], a polyline of width [w]: draws it at
  /// full width and clears the middle, which is w − 2 · edge wide.
  static void _edge(Canvas canvas, ui.Path path, double w, Color color) {
    final edge = (w / 6).clamp(0.5, kRetouchTraceEdge);
    if (w <= 2 * edge) return;
    canvas.saveLayer(null, Paint());
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = w
        ..color = color,
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = w - 2 * edge
        ..blendMode = BlendMode.clear,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant LiveTracePainter old) => !identical(old.traces, traces);
}
