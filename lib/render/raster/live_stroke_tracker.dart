import 'dart:math' as math;
import 'dart:ui' as ui;

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import 'stroke_rasterizer.dart';

/// Tracks which part of the coverage canvas each frame must redraw while a stroke grows.
///
/// The coverage of a stroke is folded chunk by chunk ([kStrokeChunkPoints] points) and quantized to
/// 8 bits after each. A chunk whose bounds exclude a pixel does not change it. New points change at
/// most the last two points of the polyline, because `StrokePolyline.of` only merges at its end, so
/// chunks with enough points after them are **final** ([finalChunks]).
///
/// A frame redraws the bounds, including radius and antialiased edge, of the points that were not
/// final in the last frame, joined over both frames. It takes whole chunks and not only new
/// segments: a new point with another radius changes the algorithm for its whole chunk.
///
/// The caller redraws the whole stroke so far on this part, starting from the committed coverage
/// (`StrokeRasterizer.rasterize` with `base` and `region`). A stroke is one srcOver onto the
/// canvas, so it cannot be drawn on top of the last frame. Pixels outside stay bit-identical.
///
/// The whole stroke is redrawn when its parameters change (radius, hardness, flow, opacity, mode,
/// pressure mapping), and when pressure first brings the flow below 1, which switches the coverage
/// from fMax to min(fMax, accumulated) ([StrokePolyline.needsAccum]).
final class LiveStrokeTracker {
  LiveStrokeTracker(this.frame);

  /// Frame of the coverage canvas. Polyline points and returned rectangles are on its pixel grid.
  final RasterFrame frame;

  StrokePolyline? _prev;
  Stroke? _prevStroke;
  int _prevFinal = 0;

  /// Returns the number of final chunks for a polyline of [keptPoints] points. Chunk k holds the
  /// points `[31k, 31k + 32)` and is final when none of them is among the last two.
  static int finalChunks(int keptPoints) => keptPoints < 34 ? 0 : (keptPoints - 34) ~/ 31 + 1;

  static ui.Rect _aligned(ui.Rect r) => ui.Rect.fromLTRB(
    r.left.floorToDouble(),
    r.top.floorToDouble(),
    r.right.ceilToDouble(),
    r.bottom.ceilToDouble(),
  );

  static bool _draws(Stroke s) => !s.points.isEmpty && s.opacity > 0 && s.flow > 0;

  /// Whether two strokes agree in everything that affects pixels except their points.
  static bool sameParams(Stroke a, Stroke b) =>
      a.mode == b.mode &&
      a.radius == b.radius &&
      a.hardness == b.hardness &&
      a.flow == b.flow &&
      a.opacity == b.opacity &&
      a.pressure == b.pressure;

  /// Whether positions and pressures are equal point by point. Time offsets do not affect pixels.
  static bool _samePoints(StrokePoints a, StrokePoints b) {
    if (identical(a, b)) return true;
    final n = a.length;
    if (n != b.length) return false;
    final ax = a.xy, bx = b.xy;
    // Differences are usually in the last points, so compare from the end.
    for (var i = 2 * n - 1; i >= 0; i--) {
      if (ax[i] != bx[i]) return false;
    }
    final ap = a.pressure, bp = b.pressure;
    for (var i = n - 1; i >= 0; i--) {
      if (ap[i] != bp[i]) return false;
    }
    return true;
  }

  /// Bounds of the whole stroke of the last frame on [frame], in whole pixels and not clipped. Null
  /// when nothing has been drawn.
  ui.Rect? get bounds {
    final p = _prev;
    return p == null ? null : _aligned(p.boundsOf(0, p.length, kStrokeAaPx));
  }

  /// Returns the polyline on [frame] when [stroke] is the stroke of the last frame, otherwise null.
  StrokePolyline? lineOf(Stroke stroke) => identical(_prevStroke, stroke) ? _prev : null;

  /// Step computed by the last [peek], used by [advance]. Invalid once the state moves on.
  _Step? _asked;

  /// Returns the rectangle that [advance] would give for [stroke] without changing the state. An
  /// [advance] with the same [stroke] right after reuses it.
  ui.Rect? peek(Stroke stroke) => (_asked = _step(stroke, all: false)).rect;

  /// Advances to [stroke], which extends that of the last frame, and returns the rectangle to
  /// redraw: whole pixels on the grid of [frame], not clipped, or null when there is nothing to
  /// redraw.
  ///
  /// With [all], redraws the whole stroke (its bounds in both frames), for a caller whose canvas
  /// has changed.
  ui.Rect? advance(Stroke stroke, {bool all = false}) {
    final asked = _asked;
    _asked = null;
    final step = !all && asked != null && identical(asked.stroke, stroke) ? asked : _step(stroke, all: all);
    if (step.same) return null;
    final line = step.line;
    _prev = line;
    _prevStroke = line == null ? null : stroke;
    _prevFinal = line == null ? 0 : finalChunks(line.length);
    return step.rect;
  }

  _Step _step(Stroke stroke, {required bool all}) {
    final prev = _prev, prevStroke = _prevStroke;
    final line = _draws(stroke) ? StrokePolyline.of(stroke, frame) : null;
    final whole =
        all ||
        (prevStroke != null && !sameParams(prevStroke, stroke)) ||
        (prev != null && line != null && prev.needsAccum != line.needsAccum);
    ui.Rect? d;
    if (whole || line == null || prev == null) {
      if (prev != null) d = prev.boundsOf(0, prev.length, kStrokeAaPx);
      if (line != null) {
        final b = line.boundsOf(0, line.length, kStrokeAaPx);
        d = d == null ? b : d.expandToInclude(b);
      }
    } else {
      // Same points (no new events, or the copy made for the commit): nothing to redraw.
      if (prevStroke != null && _samePoints(prevStroke.points, stroke.points)) {
        return (stroke: stroke, line: line, rect: null, same: true);
      }
      final from = (kStrokeChunkPoints - 1) * _prevFinal;
      d = line.boundsOf(math.min(from, line.length - 1), line.length, kStrokeAaPx);
      d = d.expandToInclude(prev.boundsOf(math.min(from, prev.length - 1), prev.length, kStrokeAaPx));
    }
    return (stroke: stroke, line: line, rect: d == null ? null : _aligned(d), same: false);
  }
}

/// Result of a step of [LiveStrokeTracker]: the polyline of [stroke] (null when it draws nothing)
/// and the rectangle to redraw. `same` means that the points and the state have not changed.
typedef _Step = ({Stroke stroke, StrokePolyline? line, ui.Rect? rect, bool same});
