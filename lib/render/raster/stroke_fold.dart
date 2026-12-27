import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import 'live_stroke_tracker.dart';
import 'stroke_rasterizer.dart';

/// 涂抹中的一笔里已经定下来的块（[LiveStrokeTracker.finalChunks]）折好的结果，逐帧留着：`StrokeRasterizer.rasterize`
/// 的 `fold`。每一帧从它接着折新的几块，不用从第一块重来；丢掉它结果不变，只是慢。
///
/// 按 [kCellEdge] 的格子（从 [frame] 的像素网格的原点排起）各留一张，只留碰到过的那一块。一格里，已经折进去的块在图的
/// 矩形之内的贡献都在图里、在它之外恰好是 0。一笔的覆盖率每块之后都量化到 8 位，定下来的块的点、半径、标志都不再变，
/// 所以在哪里断开都逐位相同。
///
/// 一份管一笔、一个 [frame]，带颜色门的一笔还有一个门（`StrokeRasterizer.rasterizeGated`）。笔的参数变了、折过的点变了
/// 时 [begin] 全部丢掉
final class StrokeFold {
  StrokeFold(this.frame, this.clip, {this.tracker})
    : assert(clip.left == clip.left.roundToDouble() && clip.top == clip.top.roundToDouble()),
      assert(clip.right == clip.right.roundToDouble() && clip.bottom == clip.bottom.roundToDouble());

  /// 格子的边长（画布像素）：一张图最大 1024² = 4 MB，也不超过一个区域能接力的边长（[kStrokeMaxChainRegion]）
  static const double kCellEdge = 1024;

  /// 留着的图一共最多多少字节（标称，8 位 RGBA）。超了丢最久没碰的一格（[trim]）
  static const int kBudgetBytes = 32 << 20;

  /// 测试用：代替 [kBudgetBytes]。结果不随它变化
  @visibleForTesting
  static int? debugBudgetBytes;

  /// 测试用：代替 [kCellEdge]。结果不随它变化
  @visibleForTesting
  static double? debugCellEdge;

  /// 测试用：进程里一共折过几次格子（开始折就算）
  static int debugFolds = 0;

  /// 一次 draw 最多 [perDraw] 块。有折好的图可以接着画时，余下的块到了这么多：这一帧没有折过就折一格，给下一帧用
  static int ahead(int perDraw) => math.max(1, perDraw - 2);

  /// 一格里攒了这么多定下来的块、都没有折：也折（不然慢慢画的一笔拐回来时，一帧要补好几个 pass）
  static int first(int perDraw) => 2 * perDraw;

  /// 覆盖率画布的 frame
  final RasterFrame frame;

  /// 只在这里面留（[frame] 的像素网格，整数）；伸到外面的区域不用这一份
  final ui.Rect clip;

  /// 同一笔、同一个 [frame] 的脏矩形由它给时，折线用它算好的那一份
  final LiveStrokeTracker? tracker;

  final _cells = <(int, int), StrokeFoldCell>{};
  Stroke? _stroke;
  StrokePolyline? _line;

  /// 前几块已经分给它们碰到的格子
  int _final = 0;
  int _clock = 0;

  /// 留着的图一共多少字节、有几张
  int get bytes => _cells.values.fold(0, (sum, c) => sum + c.bytes);
  int get debugImages => _cells.values.where((c) => c.image != null).length;

  /// [begin] 过的那一笔里定下来的块数
  int get finalChunks => _final;

  StrokePolyline _lineOf(Stroke s) {
    final have = _line;
    if (have != null && identical(s, _stroke)) return have;
    assert(tracker == null || tracker!.frame == frame);
    return tracker?.lineOf(s) ?? StrokePolyline.of(s, frame);
  }

  /// 这一笔现在是 [s]：返回它的折线，把新定下来的块分给它们碰到的格子。和上一次不是同一笔接着往后加了点时，留着的
  /// 全部丢掉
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

  /// 已经分给格子的那些块在 [b] 里也定下来了，点逐位相同。[b] 正好在它们的末点结束时不算：那个点成了整笔的终点，
  /// 最后一块的标志就变了
  bool _sameHead(StrokePolyline a, StrokePolyline b) {
    if (_final == 0) return true;
    final n = _final * (kStrokeChunkPoints - 1) + 1;
    if (b.length <= n) return false;
    for (var i = 0; i < n; i++) {
      if (a.x[i] != b.x[i] || a.y[i] != b.y[i] || a.r[i] != b.r[i] || a.logFlow[i] != b.logFlow[i]) return false;
    }
    return true;
  }

  /// [region]（在 [clip] 之内）碰到的格子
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

  /// 留着的图超过上限时丢最久没碰的几格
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

  /// 全部丢掉（下一次 [begin] 从头分）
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

/// [StrokeFold] 的一格
final class StrokeFoldCell {
  StrokeFoldCell._(this.bounds);

  /// 这一格的范围（裁到 [StrokeFold.clip]，整像素）
  final ui.Rect bounds;

  /// 碰到这一格的、定下来的块（在笔画里的序号，递增），前 [_folded] 块已经折进 [image]
  final _chunks = <int>[];
  int _folded = 0;
  int _usedAt = 0;

  ui.Image? _image;
  ui.Rect _rect = ui.Rect.zero;

  /// 折好的图（`dab_coverage.frag` 的模式 0 的输出：R = fMax，G = 累积）和它的矩形（[StrokeFold.frame] 的像素网格）
  ui.Image? get image => _image;
  ui.Rect get rect => _rect;

  int get bytes => _image == null ? 0 : _image!.width * _image!.height * 4;

  /// 定下来了、还没有折进去的块
  int get unfoldedCount => _chunks.length - _folded;
  Iterable<int> get unfolded => _chunks.skip(_folded);

  /// [unfolded] 都折好了：换成 [image]（归这里），它的矩形是 [rect]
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
