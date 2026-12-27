import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/geometry/geometry_chain.dart';
import '../../../../core/geometry/vec.dart';
import '../../../../core/geometry/view_transform.dart';
import '../../../../state/providers.dart';
import '../../../preview/live_trace_layer.dart';

/// Widths of the outline around a selected stroke, in logical pixels on screen: white next to the
/// stroke, black outside.
const double kStrokeOutlineWhite = 1.2, kStrokeOutlineBlack = 1.3;

/// Largest error of the drawn shape, in logical pixels on screen.
const double kStrokeOutlineError = 0.25;

/// Outline of the selected stroke ([strokeSelectionProvider]), below the cursor of the brush
/// overlay.
///
/// Watches [renderDocumentProvider], which is not throttled: the outline follows a size drag at
/// once and the picture comes later. While comparing it is the original, which has no stroke. A
/// layer of its own, so that it does not repaint with the cursor.
class SelectedStrokeOutline extends ConsumerWidget {
  final Size displaySize;
  const SelectedStrokeOutline({super.key, required this.displaySize});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sel = ref.watch(strokeSelectionProvider.select((s) => s.stroke));
    if (sel == null) return const SizedBox.shrink();
    final (stroke, chain) = ref.watch(
      renderDocumentProvider.select((doc) {
        final c = doc?.localById(sel.local)?.componentById(sel.component);
        return (c is BrushComponent ? c.strokeById(sel.id) : null, doc?.chain);
      }),
    );
    if (stroke == null || chain == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: displaySize,
          painter: StrokeOutlinePainter(stroke: stroke, chain: chain, markScale: 1 / ref.watch(zoomScaleProvider)),
        ),
      ),
    );
  }
}

/// Draws a line along the outside of a stroke and leaves the inside empty. The canvas is the
/// displayed photo, and everything beyond is clipped.
class StrokeOutlinePainter extends CustomPainter {
  final Stroke stroke;
  final GeometryChain chain;

  /// Length of one logical screen pixel in canvas coordinates: 1 / zoom.
  final double markScale;

  const StrokeOutlinePainter({required this.stroke, required this.chain, this.markScale = 1});

  @override
  void paint(Canvas canvas, Size size) {
    if (stroke.points.isEmpty) return;
    final shape = _StrokeShape.of(stroke, chain, size, kStrokeOutlineError * markScale);
    final white = kStrokeOutlineWhite * markScale, both = white + kStrokeOutlineBlack * markScale;
    final area = shape.bounds.inflate(both).intersect(Offset.zero & size);
    if (area.isEmpty) return;
    canvas
      ..save()
      ..clipRect(area)
      ..saveLayer(area, Paint());
    shape
      ..paint(canvas, both, Paint()..color = Colors.black54)
      ..paint(canvas, white, Paint()..color = Colors.white)
      ..paint(canvas, 0, Paint()..blendMode = BlendMode.clear);
    canvas
      ..restore()
      ..restore();
  }

  @override
  bool shouldRepaint(StrokeOutlinePainter old) =>
      !identical(old.stroke, stroke) || old.chain != chain || old.markScale != markScale;
}

/// Shape of a stroke on the canvas: a thick line when its width is constant ([width] is not null),
/// otherwise a filled area with a circle per point and a quad per segment.
class _StrokeShape {
  final Path path;
  final double? width;
  final Rect bounds;
  const _StrokeShape._(this.path, this.width, this.bounds);

  /// Draws the stroke itself when [extra] is 0. Otherwise covers a band of width [extra] outside
  /// its edge; what it draws inside does not matter.
  void paint(Canvas canvas, double extra, Paint paint) {
    final w = width;
    if (w != null || extra > 0) {
      paint
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = (w ?? 0) + 2 * extra;
    }
    canvas.drawPath(path, paint);
  }

  /// [error] is the largest allowed deviation in canvas coordinates.
  factory _StrokeShape.of(Stroke s, GeometryChain chain, Size size, double error) {
    final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: size);
    final scale = view.outputLengthToDisplay(_maxScale(chain, s.points.pointBounds!));
    final radii = Float64List(s.points.length), sizes = LiveTrace.scaleOf(s);
    for (var i = 0; i < radii.length; i++) {
      radii[i] = s.radius * (sizes == null ? 1 : sizes[i]);
    }
    final kept = _thinned(s.points, radii, error / scale);
    Offset? at(double x, double y) {
      final o = chain.toOutput(Vec2(x, y));
      return o == null || !o.isFinite ? null : view.outputToDisplay(o);
    }

    if (!chain.lens.isIdentity || !chain.perspective.isIdentity) {
      final path = _Warped(at, scale, error).region(s.points, radii, kept);
      return _StrokeShape._(path, null, path.getBounds());
    }
    // The geometry is a similarity: circles stay circles, and widths differ by one factor.
    final trace = LiveTrace(
      [for (final i in kept) at(s.points.x(i), s.points.y(i))!],
      2 * s.radius * scale,
      scale: sizes == null ? null : [for (final i in kept) sizes[i]],
    );
    if (sizes != null) {
      final path = LiveTracePainter.outlineOf(trace);
      return _StrokeShape._(path, null, path.getBounds());
    }
    final path = LiveTracePainter.pathOf(trace);
    return _StrokeShape._(path, trace.width, path.getBounds().inflate(trace.width / 2));
  }

  /// Largest local scale in [r] (canonical space), sampled at the corners and the center.
  static double _maxScale(GeometryChain chain, Rect r) {
    var best = 0.0;
    for (final p in [r.center, r.topLeft, r.topRight, r.bottomLeft, r.bottomRight]) {
      final s = chain.similarityAt(Vec2(p.dx, p.dy))?.scale ?? 0;
      if (s.isFinite) best = math.max(best, s);
    }
    return best > 0 ? best : 1;
  }

  /// Indices of the points to keep (Douglas–Peucker). Positions and radii of dropped points are
  /// within [error] canonical pixels of the line between the kept ones.
  static List<int> _thinned(StrokePoints pts, Float64List radii, double error) {
    final n = pts.length, kept = <int>[0];
    void split(int a, int b) {
      final ax = pts.x(a), ay = pts.y(a), dx = pts.x(b) - ax, dy = pts.y(b) - ay;
      final len2 = dx * dx + dy * dy;
      var worst = error, at = -1;
      for (var i = a + 1; i < b; i++) {
        final px = pts.x(i) - ax, py = pts.y(i) - ay;
        final t = len2 == 0 ? 0.0 : ((px * dx + py * dy) / len2).clamp(0.0, 1.0);
        final ex = px - dx * t, ey = py - dy * t;
        final off = math.max(math.sqrt(ex * ex + ey * ey), (radii[i] - radii[a] - (radii[b] - radii[a]) * t).abs());
        if (off > worst) (worst, at) = (off, i);
      }
      if (at < 0) return;
      split(a, at);
      kept.add(at);
      split(at, b);
    }

    if (n > 1) {
      split(0, n - 1);
      kept.add(n - 1);
    }
    return kept;
  }
}

/// A stroke under perspective or lens correction. The tip is no circle, so points on circles and
/// segment edges are mapped one by one from canonical space to the canvas.
class _Warped {
  final Offset? Function(double x, double y) at;

  /// Largest length of a canonical pixel on the canvas, and the largest allowed deviation in canvas
  /// coordinates.
  final double scale, error;
  _Warped(this.at, this.scale, this.error);

  final path = Path()..fillType = PathFillType.nonZero;

  Path region(StrokePoints pts, Float64List radii, List<int> kept) {
    double? before;
    for (var k = 0; k < kept.length; k++) {
      final i = kept[k], x = pts.x(i), y = pts.y(i), r = radii[i];
      final after = k + 1 < kept.length ? _segment(pts, radii, i, kept[k + 1]) : null;
      // At the ends and where the width changes, the circle extends beyond the quads: draw all of
      // it.
      final even = (k == 0 || radii[kept[k - 1]] == r) && (after == null || radii[kept[k + 1]] == r);
      if (before == null || after == null || !even) {
        _sector(x, y, r, 0, 2 * math.pi);
      } else {
        // At a turn, fill the outer side with a sector.
        final turn = (after - before + 3 * math.pi) % (2 * math.pi) - math.pi;
        turn > 0 ? _sector(x, y, r, before, turn) : _sector(x, y, r, after + math.pi, -turn);
      }
      before = after;
    }
    return path;
  }

  /// Adds the quad between two points, one screen pixel longer at both ends to overlap its
  /// neighbors without a gap. Returns the angle of the normal of its left edge, null when the
  /// points coincide.
  double? _segment(StrokePoints pts, Float64List radii, int a, int b) {
    final dx = pts.x(b) - pts.x(a), dy = pts.y(b) - pts.y(a), len = math.sqrt(dx * dx + dy * dy);
    if (len == 0) return null;
    final ux = dx / len, uy = dy / len, ra = radii[a], rb = radii[b], lap = error / kStrokeOutlineError / scale;
    final ax = pts.x(a) - ux * lap, ay = pts.y(a) - uy * lap, bx = pts.x(b) + ux * lap, by = pts.y(b) + uy * lap;
    _polygon([
      ..._edge(ax + uy * ra, ay - ux * ra, bx + uy * rb, by - ux * rb),
      ..._edge(bx - uy * rb, by + ux * rb, ax - uy * ra, ay + ux * ra),
    ]);
    return math.atan2(-ux, uy);
  }

  /// Adds a sector around (x, y) that starts at [from] and turns by [sweep], where 2π is a full
  /// circle. Its winding is that of the quads.
  void _sector(double x, double y, double r, double from, double sweep) {
    // The sagitta r(1 − cos(π / n)) stays within [error].
    final full = r * scale <= error ? 12 : (math.pi / math.acos(1 - error / (r * scale))).ceil().clamp(12, 96);
    final n = math.max(1, (sweep / (2 * math.pi) * full).ceil());
    _polygon([
      at(x, y),
      for (var i = 0; i <= n; i++) at(x + r * math.cos(from + sweep * i / n), y + r * math.sin(from + sweep * i / n)),
    ]);
  }

  /// Points along a straight line in canonical space, which lens correction may bend on the canvas.
  /// The number of parts depends on the distance of the midpoint from the chord.
  List<Offset?> _edge(double ax, double ay, double bx, double by) {
    final a = at(ax, ay), b = at(bx, by), m = at((ax + bx) / 2, (ay + by) / 2);
    if (a == null || b == null || m == null) return [a, m, b];
    final n = math.sqrt((m - (a + b) / 2).distance / error).ceil().clamp(1, 32);
    return [a, for (var i = 1; i < n; i++) at(ax + (bx - ax) * i / n, ay + (by - ay) * i / n), b];
  }

  /// Skips points without an image.
  void _polygon(List<Offset?> points) {
    final seen = points.nonNulls.toList();
    if (seen.length > 2) path.addPolygon(seen, true);
  }
}
