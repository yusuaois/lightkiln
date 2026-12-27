import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import 'stroke_index.dart';

/// A stroke hit by a click: its brush component, the stroke, and the distance from the point to its
/// edge in C pixels, 0 or less when the stroke covers the point.
@immutable
final class StrokeHit {
  final NodeId component;
  final Stroke stroke;
  final double gap;
  const StrokeHit(this.component, this.stroke, this.gap);

  bool get covers => gap <= 0;
}

/// For tests: number of strokes that [strokeGap] has computed.
@visibleForTesting
int debugStrokeGapsComputed = 0;

/// Returns the distance in C pixels from [at] to the edge of stroke [s]: the distance to the
/// nearest point of its polyline minus the radius there, which is interpolated between points.
/// Negative inside the stroke, null without points.
double? strokeGap(Stroke s, Vec2 at) {
  final pts = s.points, n = pts.length;
  if (n == 0) return null;
  debugStrokeGapsComputed++;
  double radiusAt(int i) => s.radius * s.pressure.sizeScale(pts.pressureAt(i));
  var best = math.sqrt(_sq(at.x - pts.x(0)) + _sq(at.y - pts.y(0))) - radiusAt(0);
  for (var i = 1; i < n; i++) {
    final ax = pts.x(i - 1), ay = pts.y(i - 1);
    final dx = pts.x(i) - ax, dy = pts.y(i) - ay;
    final len2 = dx * dx + dy * dy;
    final t = len2 == 0 ? 1.0 : (((at.x - ax) * dx + (at.y - ay) * dy) / len2).clamp(0.0, 1.0);
    final d = math.sqrt(_sq(at.x - ax - dx * t) + _sq(at.y - ay - dy * t));
    final r0 = radiusAt(i - 1);
    best = math.min(best, d - (r0 + (radiusAt(i) - r0) * t));
  }
  return best;
}

double _sq(double v) => v * v;

/// Returns the strokes of the enabled brush components of [local] that a click at the C point [at]
/// hits, erasing ones included: those whose edge is at most [tolerance] C pixels away. Strokes that
/// cover the point come first, from top to bottom, then the others by distance.
List<StrokeHit> strokesAt(LocalAdjustment local, Vec2 at, {required double tolerance}) {
  final covering = <StrokeHit>[], near = <StrokeHit>[];
  final probe = ui.Rect.fromCircle(center: ui.Offset(at.x, at.y), radius: tolerance);
  for (final c in local.components.reversed) {
    if (c is! BrushComponent || !c.enabled) continue;
    for (final i in StrokeIndex.of(c, c.strokes).queryIndices(probe).reversed) {
      final gap = strokeGap(c.strokes[i], at);
      if (gap == null || gap > tolerance) continue;
      (gap <= 0 ? covering : near).add(StrokeHit(c.id, c.strokes[i], gap));
    }
  }
  // Stable sort: equal distances keep the order from top to bottom.
  mergeSort(near, compare: (a, b) => a.gap.compareTo(b.gap));
  return [...covering, ...near];
}

/// Returns the stroke of [hits] that this click selects: the one after [selected], wrapping around,
/// when the click is on the same spot as the last ([sameSpot]) and [selected] is in the list;
/// otherwise the first. Null for an empty list.
StrokeHit? cycleStrokeHit(List<StrokeHit> hits, {required NodeId? selected, required bool sameSpot}) {
  if (hits.isEmpty) return null;
  final i = sameSpot && selected != null ? hits.indexWhere((h) => h.stroke.id == selected) : -1;
  return hits[(i + 1) % hits.length];
}

/// Returns the strokes hit at [atOut] in output space (L0 pixels), see [strokesAt]. The tolerance
/// [toleranceOut] is also in output space and converted to C by the local scale at that point.
/// Empty when the point has no preimage.
List<StrokeHit> strokesAtOutput(
  GeometryChain chain,
  LocalAdjustment local,
  Vec2 atOut, {
  required double toleranceOut,
}) {
  final at = chain.toCanonical(atOut);
  if (at == null) return const [];
  final scale = math.max(chain.similarityAt(at)?.scale ?? 1.0, 1e-9);
  return strokesAt(local, at, tolerance: toleranceOut / scale);
}
