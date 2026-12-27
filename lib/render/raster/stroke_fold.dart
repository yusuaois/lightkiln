import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import 'live_stroke_tracker.dart';
import 'stroke_rasterizer.dart';

/// Folded result of the final chunks ([LiveStrokeTracker.finalChunks]) of a stroke being painted,
/// kept between frames (`fold` of `StrokeRasterizer.rasterize`). Each frame continues from it
/// instead of folding from the first chunk. Dropping it changes only the speed.
///
/// Keeps one image per cell of [kCellEdge], counted from the origin of the grid of [frame], only
/// for touched cells. Folded chunks contribute exactly 0 to a cell outside the rectangle of its
/// image. Coverage is quantized to 8 bits after each chunk and final chunks no longer change, so
/// the result is bit-identical wherever the fold is split.
///
/// Serves one stroke, one [frame] and at most one color gate (`StrokeRasterizer.rasterizeGated`).
/// [begin] drops everything when the parameters or folded points change.
final class StrokeFold {
  StrokeFold(this.frame, this.clip, {this.tracker})
    : assert(clip.left == clip.left.roundToDouble() && clip.top == clip.top.roundToDouble()),
      assert(clip.right == clip.right.roundToDouble() && clip.bottom == clip.bottom.roundToDouble());

  /// Cell size in canvas pixels. An image has at most 1024² pixels (4 MB), within the size limit
  /// for chained regions ([kStrokeMaxChainRegion]).
  static const double kCellEdge = 1024;

  /// Limit for all kept images in bytes (nominal, 8-bit RGBA). Above it, [trim] drops the cells not
  /// touched for the longest time.
  static const int kBudgetBytes = 32 << 20;

  /// For tests: replaces [kBudgetBytes]. Does not affect the result.
  @visibleForTesting
  static int? debugBudgetBytes;

  /// For tests: replaces [kCellEdge]. Does not affect the result.
  @visibleForTesting
  static double? debugCellEdge;

  /// For tests: number of cell folds started in this process.
  static int debugFolds = 0;

  /// Returns the number of remaining chunks, with at most [perDraw] per draw, at which a cell that
  /// has a folded image is folded again for the next frame. At most one cell is folded per frame.
  static int ahead(int perDraw) => math.max(1, perDraw - 2);

  /// Returns the number of final chunks at which a cell without a folded image is folded. Otherwise
  /// a slow stroke that comes back would need several passes in one frame.
  static int first(int perDraw) => 2 * perDraw;

  /// Frame of the coverage canvas.
  final RasterFrame frame;

  /// Range that is kept, in whole pixels of the grid of [frame]. Regions that extend outside do not
  /// use the fold.
  final ui.Rect clip;

  /// Provides the dirty rectangles of the same stroke and [frame], if given, so that its polyline
  /// is reused.
  final LiveStrokeTracker? tracker;

  final _cells = <(int, int), StrokeFoldCell>{};
  Stroke? _stroke;
  StrokePolyline? _line;

  /// Number of leading chunks already assigned to the cells they touch.
  int _final = 0;
  int _clock = 0;

  /// Total size in bytes and number of the kept images.
  int get bytes => _cells.values.fold(0, (sum, c) => sum + c.bytes);
  int get debugImages => _cells.values.where((c) => c.image != null).length;

  /// Number of final chunks in the stroke passed to [begin].
  int get finalChunks => _final;

  StrokePolyline _lineOf(Stroke s) {
    final have = _line;
    if (have != null && identical(s, _stroke)) return have;
    assert(tracker == null || tracker!.frame == frame);
    return tracker?.lineOf(s) ?? StrokePolyline.of(s, frame);
  }

  /// Moves on to [s] and returns its polyline. Assigns newly final chunks to the cells they touch.
  /// Drops everything when [s] does not extend the previous stroke.
  StrokePolyline begin(Stroke s) {
    final prev = _stroke, prevLine = _line;
    final line = _lineOf(s);
    if (prev != null && prevLine != null && !identical(prev, s)) {
      if (!LiveStrokeTracker.sameParams(prev, s) || !_sameHead(prevLine, line)) clear();
    }
    _stroke = s;
    _line = line;
    for (final n = LiveStrokeTracker.finalChunks(line.length); _final < n; _final++) {
      final c = line.chunkAt(_final);
      final b = line.boundsOf(c.start, c.end, kStrokeAaPx).intersect(clip);
      if (b.width <= 0 || b.height <= 0) continue;
      for (final cell in _cellsOver(b)) {
        cell._chunks.add(_final);
      }
    }
    return line;
  }

  /// Whether the chunks already assigned to cells are also final in [b], with bit-identical points.
  /// False when [b] ends exactly at their last point: it would become the end of the stroke and
  /// change the flags of the last chunk.
  bool _sameHead(StrokePolyline a, StrokePolyline b) {
    if (_final == 0) return true;
    final n = _final * (kStrokeChunkPoints - 1) + 1;
    if (b.length <= n) return false;
    for (var i = 0; i < n; i++) {
      if (a.x[i] != b.x[i] || a.y[i] != b.y[i] || a.r[i] != b.r[i] || a.logFlow[i] != b.logFlow[i]) return false;
    }
    return true;
  }

  /// Returns the cells that [region], inside [clip], touches.
  List<StrokeFoldCell> cellsIn(ui.Rect region) {
    _clock++;
    return [for (final c in _cellsOver(region)) c.._usedAt = _clock];
  }

  Iterable<StrokeFoldCell> _cellsOver(ui.Rect r) sync* {
    final edge = debugCellEdge ?? kCellEdge;
    final x1 = (r.right / edge).ceil(), y1 = (r.bottom / edge).ceil();
    for (var j = (r.top / edge).floor(); j < y1; j++) {
      for (var i = (r.left / edge).floor(); i < x1; i++) {
        yield _cells[(i, j)] ??= StrokeFoldCell._(ui.Rect.fromLTWH(i * edge, j * edge, edge, edge).intersect(clip));
      }
    }
  }

  /// Drops the cells not touched for the longest time while the images exceed the limit.
  void trim() {
    final budget = debugBudgetBytes ?? kBudgetBytes;
    var total = bytes;
    if (total <= budget) return;
    final byAge = [for (final c in _cells.values) if (c.image != null) c]
      ..sort((a, b) => a._usedAt.compareTo(b._usedAt));
    for (final c in byAge) {
      if (total <= budget) return;
      total -= c.bytes;
      c._drop();
    }
  }

  /// Drops everything. The next [begin] assigns chunks from the start.
  void clear() {
    for (final c in _cells.values) {
      c._drop();
    }
    _cells.clear();
    _final = 0;
  }

  void dispose() {
    clear();
    _stroke = null;
    _line = null;
  }
}

/// A cell of [StrokeFold].
final class StrokeFoldCell {
  StrokeFoldCell._(this.bounds);

  /// Range of the cell, clipped to [StrokeFold.clip], in whole pixels.
  final ui.Rect bounds;

  /// Final chunks that touch the cell, by increasing index in the stroke. The first [_folded] are
  /// already in [image].
  final _chunks = <int>[];
  int _folded = 0;
  int _usedAt = 0;

  ui.Image? _image;
  ui.Rect _rect = ui.Rect.zero;

  /// The folded image, as output by mode 0 of `dab_coverage.frag` (R = fMax, G = accumulated), and
  /// its rectangle on the pixel grid of [StrokeFold.frame].
  ui.Image? get image => _image;
  ui.Rect get rect => _rect;

  int get bytes => _image == null ? 0 : _image!.width * _image!.height * 4;

  /// Final chunks that are not folded yet.
  int get unfoldedCount => _chunks.length - _folded;
  Iterable<int> get unfolded => _chunks.skip(_folded);

  /// Replaces the image after all [unfolded] chunks are folded. Takes ownership of [image], which
  /// covers [rect].
  void put(ui.Image image, ui.Rect rect) {
    _image?.dispose();
    _image = image;
    _rect = rect;
    _folded = _chunks.length;
  }

  void _drop() {
    _image?.dispose();
    _image = null;
    _rect = ui.Rect.zero;
    _folded = 0;
  }
}
