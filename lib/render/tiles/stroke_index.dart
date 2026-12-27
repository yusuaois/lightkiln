import 'dart:ui' as ui;

import '../../core/document/stroke.dart';

/// Spatial index of the strokes of a brush component: a uniform grid in canonical space C whose
/// cells list the strokes with bounds in them. Tiled rasterization and tile keys use it to find the
/// strokes that touch a tile.
///
/// The bounds are [Stroke.bounds], the points expanded by the radius, which pressure can only
/// reduce. Callers expand the query by the antialiased edge. Results only need to be conservative,
/// because the rasterizer skips extra strokes by their own bounds.
final class StrokeIndex {
  /// Cell size in C pixels.
  static const double cell = 1024;

  /// A stroke that covers more cells than this is kept out of the grid and tested on every query.
  /// Damaged files can hold huge radii and coordinates. A photo of 60000 × 40000 pixels has 2360
  /// cells.
  static const int maxCells = 4096;

  final List<Stroke> strokes;
  final List<ui.Rect?> _bounds;
  final Map<(int, int), List<int>> _cells = {};
  final List<int> _outside = [];

  static final _memo = Expando<StrokeIndex>('strokeIndex');

  /// Returns the index of [strokes], memoized on [owner], the immutable brush component. Every
  /// render needs it, and an edit replaces only the edited component.
  static StrokeIndex of(Object owner, List<Stroke> strokes) {
    final hit = _memo[owner];
    if (hit != null && identical(hit.strokes, strokes)) return hit;
    return _memo[owner] = StrokeIndex(strokes);
  }

  StrokeIndex(this.strokes) : _bounds = [for (final s in strokes) s.bounds] {
    for (var i = 0; i < strokes.length; i++) {
      final b = _bounds[i];
      if (b == null) continue;
      final on = _cellsOn(b);
      if (on == null) {
        _outside.add(i);
        continue;
      }
      for (var y = on.y0; y <= on.y1; y++) {
        for (var x = on.x0; x <= on.x1; x++) {
          (_cells[(x, y)] ??= []).add(i);
        }
      }
    }
  }

  /// Returns the cells that [r] covers, or null when there are more than [maxCells] or it is too
  /// far from the origin.
  static ({int x0, int y0, int x1, int y1})? _cellsOn(ui.Rect r) {
    const far = cell * (1 << 20);
    if (!(r.left > -far && r.top > -far && r.right < far && r.bottom < far)) return null;
    final x0 = (r.left / cell).floor(), x1 = (r.right / cell).floor();
    final y0 = (r.top / cell).floor(), y1 = (r.bottom / cell).floor();
    return (x1 - x0 + 1) * (y1 - y0 + 1) > maxCells ? null : (x0: x0, y0: y0, x1: x1, y1: y1);
  }

  /// Returns the indices of the strokes whose bounds touch [rect] in C pixels, in ascending
  /// (document) order.
  List<int> queryIndices(ui.Rect rect) {
    // Closed intervals: touching edges count, which is conservative.
    bool hits(int i) {
      final b = _bounds[i];
      return b != null &&
          b.left <= rect.right &&
          b.right >= rect.left &&
          b.top <= rect.bottom &&
          b.bottom >= rect.top;
    }

    final on = _cellsOn(rect);
    if (on == null) return [for (var i = 0; i < strokes.length; i++) if (hits(i)) i];
    final hit = {..._outside.where(hits)};
    for (var y = on.y0; y <= on.y1; y++) {
      for (var x = on.x0; x <= on.x1; x++) {
        hit.addAll((_cells[(x, y)] ?? const <int>[]).where(hits));
      }
    }
    return hit.toList()..sort();
  }

  /// Returns the strokes whose bounds touch [rect], in document order.
  List<Stroke> query(ui.Rect rect) => [for (final i in queryIndices(rect)) strokes[i]];
}
