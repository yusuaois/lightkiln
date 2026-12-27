import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/geometry/vec.dart';

/// Tile size in layer pixels.
const int kTileEdge = 512;

/// Layers whose edges are both within this size form a single tile, which saves the fixed cost per
/// tile at fit.
const int kSingleTileMaxEdge = 2048;

/// Space of a tile: canonical space C (retouch, coverage) or output space O (from the warp on).
enum TileSpace { canonical, output }

/// Integer rectangle on the pixel grid of a layer: pixels `[left, right) × [top, bottom)`, where
/// pixel i covers [i, i+1). Coordinates can be negative, because canonical layers can extend
/// outside the source.
@immutable
final class TileRect {
  final int left, top, right, bottom;

  const TileRect(this.left, this.top, this.right, this.bottom);
  const TileRect.fromLTWH(int left, int top, int width, int height)
    : this(left, top, left + width, top + height);

  /// The smallest whole-pixel rectangle that contains [r].
  factory TileRect.enclosing(ui.Rect r) =>
      TileRect(r.left.floor(), r.top.floor(), r.right.ceil(), r.bottom.ceil());

  int get width => right - left;
  int get height => bottom - top;
  int get area => isEmpty ? 0 : width * height;
  bool get isEmpty => right <= left || bottom <= top;

  TileRect intersect(TileRect o) => TileRect(
    math.max(left, o.left),
    math.max(top, o.top),
    math.min(right, o.right),
    math.min(bottom, o.bottom),
  );

  bool overlaps(TileRect o) => !intersect(o).isEmpty;

  bool contains(TileRect o) =>
      o.left >= left && o.top >= top && o.right <= right && o.bottom <= bottom;

  /// Returns the smallest rectangle that contains both.
  TileRect expandToInclude(TileRect o) => TileRect(
    math.min(left, o.left),
    math.min(top, o.top),
    math.max(right, o.right),
    math.max(bottom, o.bottom),
  );

  TileRect inflate(int d) => TileRect(left - d, top - d, right + d, bottom + d);

  TileRect shift(int dx, int dy) => TileRect(left + dx, top + dy, right + dx, bottom + dy);

  ui.Rect toRect() =>
      ui.Rect.fromLTRB(left.toDouble(), top.toDouble(), right.toDouble(), bottom.toDouble());

  @override
  bool operator ==(Object other) =>
      other is TileRect &&
      other.left == left &&
      other.top == top &&
      other.right == right &&
      other.bottom == bottom;

  @override
  int get hashCode => Object.hash(left, top, right, bottom);

  @override
  String toString() => 'TileRect($left, $top, $right, $bottom)';
}

/// A tile: space, LOD and grid index.
///
/// The grid is anchored at the origin of the space. Tile (ix, iy) covers the pixels `[ix·512,
/// (ix+1)·512) × [iy·512, (iy+1)·512)`, clipped to the layer. A layer with a single tile has only
/// (0, 0), which covers all of it.
@immutable
final class TileId {
  final TileSpace space;

  /// Output LOD k in output space, canonical level m in canonical space.
  final int lod;
  final int ix, iy;

  const TileId(this.space, this.lod, this.ix, this.iy);

  @override
  bool operator ==(Object other) =>
      other is TileId && other.space == space && other.lod == lod && other.ix == ix && other.iy == iy;

  @override
  int get hashCode => Object.hash(space, lod, ix, iy);

  @override
  String toString() => '${space == TileSpace.canonical ? 'C' : 'O'}$lod($ix, $iy)';
}

/// Division of a layer into tiles. The layer occupies [bounds] on its own pixel grid.
@immutable
final class TileLayer {
  final TileSpace space;
  final int lod;
  final TileRect bounds;

  const TileLayer(this.space, this.lod, this.bounds);

  /// The output layer at LOD [k], with `ceil(L0 output size / 2^k)` pixels. Matches the output size
  /// of `GeometryChainWarp.warpGeometry`.
  factory TileLayer.output(Size2i l0Size, int k) {
    final s = 1 << k;
    return TileLayer(
      TileSpace.output,
      k,
      TileRect(
        0,
        0,
        math.max(1, (l0Size.width + s - 1) ~/ s),
        math.max(1, (l0Size.height + s - 1) ~/ s),
      ),
    );
  }

  /// For tests: replaces [kTileEdge] and [kSingleTileMaxEdge], so that small images can have
  /// several tiles. Null uses the constants.
  @visibleForTesting
  static int? debugTileEdge;
  @visibleForTesting
  static int? debugSingleTileMaxEdge;

  static int get _edge => debugTileEdge ?? kTileEdge;
  static int get _singleMax => debugSingleTileMaxEdge ?? kSingleTileMaxEdge;

  /// Whether the whole layer is a single tile.
  bool get isSingle => bounds.width <= _singleMax && bounds.height <= _singleMax;

  /// Returns the pixels of [id], clipped to the layer.
  TileRect rectOf(TileId id) {
    assert(id.space == space && id.lod == lod, '$id does not belong to this layer');
    if (isSingle) {
      assert(id.ix == 0 && id.iy == 0);
      return bounds;
    }
    return TileRect.fromLTWH(id.ix * _edge, id.iy * _edge, _edge, _edge).intersect(bounds);
  }

  /// Returns the tiles that touch the pixel rectangle [r], by row, then by column.
  List<TileId> tilesCovering(TileRect r) {
    final c = r.intersect(bounds);
    if (c.isEmpty) return const [];
    if (isSingle) return [TileId(space, lod, 0, 0)];
    final x0 = _floorDiv(c.left), x1 = _floorDiv(c.right - 1);
    final y0 = _floorDiv(c.top), y1 = _floorDiv(c.bottom - 1);
    return [
      for (var iy = y0; iy <= y1; iy++)
        for (var ix = x0; ix <= x1; ix++) TileId(space, lod, ix, iy),
    ];
  }

  /// All tiles of the layer.
  List<TileId> get tiles => tilesCovering(bounds);

  /// Splits the layer evenly into blocks with edges of at most [maxEdge], by row, then by column.
  /// Uses as few blocks as possible in each direction, and their sizes differ by at most 1 pixel.
  ///
  /// For exporting block by block. These blocks are not cached and need no tile grid, and even
  /// sizes avoid a narrow last row or column, since the number of passes per block is fixed.
  List<TileRect> blocks(int maxEdge) {
    assert(maxEdge > 0);
    final nx = (bounds.width + maxEdge - 1) ~/ maxEdge, ny = (bounds.height + maxEdge - 1) ~/ maxEdge;
    int x(int i) => bounds.left + bounds.width * i ~/ nx;
    int y(int j) => bounds.top + bounds.height * j ~/ ny;
    return [
      for (var j = 0; j < ny; j++)
        for (var i = 0; i < nx; i++) TileRect(x(i), y(j), x(i + 1), y(j + 1)),
    ];
  }

  /// Divides and rounds down, for coordinates that can be negative (% is never negative in Dart for
  /// a positive divisor).
  static int _floorDiv(int v) => (v - v % _edge) ~/ _edge;

  @override
  bool operator ==(Object other) =>
      other is TileLayer && other.space == space && other.lod == lod && other.bounds == bounds;

  @override
  int get hashCode => Object.hash(space, lod, bounds);

  @override
  String toString() => 'TileLayer(${space.name}, lod $lod, $bounds)';
}
