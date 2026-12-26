import 'dart:math' as math;
import 'dart:ui' as ui;

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';
import 'stroke_rasterizer.dart';

/// 涂抹中的一笔逐帧变长时，每一帧要重画覆盖率画布的哪一块（阶段 7b；依据 `docs/plan/spikes/S11.md`，
/// 能力回归 `test/render/v2/live_accum_capability_test.dart`）。
///
/// 一笔的覆盖率是按块（[kStrokeChunkPoints] 个点）依次折叠出来的，每块之后量化到 8 位；外包不含某个像素的块对它是
/// 恒等的。折线的点里，除最后两个之外都不会因为后面又来了点而改变（`StrokePolyline.of` 合并相邻点的规则只动最后
/// 保留的那个点和终点），所以点数够了的块就**定下来了**（[finalChunks]），之后再画多少都不变；没定下来的只有最后
/// 一两块。每帧要重画的 = 「上一帧还没定下来的那些点」在上一帧和这一帧里的外包（含半径和抗锯齿边）之并。按块取、
/// 不按新增的线段取：最后一块加进一个半径不同的点时「半径处处相同」的标志会翻，整块换一条算法路径。
///
/// 重画的办法由调用方定（实时会话：在这一块上从已提交的覆盖率出发把到目前为止的整笔画一遍，
/// `StrokeRasterizer.rasterize` 的 `base` + `region`——一笔对画布是一次 srcOver，不能在上一帧的结果上再叠）。
/// 这一块之外的像素与上一帧逐位相同。
///
/// 笔的参数（半径、硬度、流量、不透明度、模式、压力映射）中途变了时整笔都要重画（上一帧和这一帧的整笔外包之并）。
/// 压力控制流量的一笔，第一次有流量小于 1 的点时也是：整笔的覆盖率从 fMax 换成 min(fMax, 累积)
/// （[StrokePolyline.needsAccum]），定下来的块也跟着变
final class LiveStrokeTracker {
  LiveStrokeTracker(this.frame);

  /// 覆盖率画布的 frame（折线的点、返回的矩形都在它的像素网格上）
  final RasterFrame frame;

  StrokePolyline? _prev;
  Stroke? _prevStroke;
  int _prevFinal = 0;

  /// 折线有 [keptPoints] 个点时已经定下来的块数：第 k 块是点 `[31k, 31k + 32)`，它的点都不在最后两个里才算定下来
  static int finalChunks(int keptPoints) => keptPoints < 34 ? 0 : (keptPoints - 34) ~/ 31 + 1;

  static ui.Rect _aligned(ui.Rect r) => ui.Rect.fromLTRB(
    r.left.floorToDouble(),
    r.top.floorToDouble(),
    r.right.ceilToDouble(),
    r.bottom.ceilToDouble(),
  );

  static bool _draws(Stroke s) => !s.points.isEmpty && s.opacity > 0 && s.flow > 0;

  /// 两笔除了点之外（决定像素的参数）都相同
  static bool sameParams(Stroke a, Stroke b) =>
      a.mode == b.mode &&
      a.radius == b.radius &&
      a.hardness == b.hardness &&
      a.flow == b.flow &&
      a.opacity == b.opacity &&
      a.pressure == b.pressure;

  /// 两份点列的位置和压力逐个相同（时间差不影响像素）
  static bool _samePoints(StrokePoints a, StrokePoints b) {
    if (identical(a, b)) return true;
    final n = a.length;
    if (n != b.length) return false;
    final ax = a.xy, bx = b.xy;
    // 多半是最后几个点不同：从后往前比
    for (var i = 2 * n - 1; i >= 0; i--) {
      if (ax[i] != bx[i]) return false;
    }
    final ap = a.pressure, bp = b.pressure;
    for (var i = n - 1; i >= 0; i--) {
      if (ap[i] != bp[i]) return false;
    }
    return true;
  }

  /// 上一帧的整笔在 [frame] 上的外包（整像素，没有裁到任何范围）；还没有画出过东西时为 null
  ui.Rect? get bounds {
    final p = _prev;
    return p == null ? null : _aligned(p.boundsOf(0, p.length, kStrokeAaPx));
  }

  /// [stroke] 正好是上一帧的那一笔时，它在 [frame] 上的折线
  StrokePolyline? lineOf(Stroke stroke) => identical(_prevStroke, stroke) ? _prev : null;

  /// 最近一次 [peek] 算好的一步；[advance] 用掉它，状态往前走之后作废
  _Step? _asked;

  /// 这一笔现在是 [stroke] 的话，[advance] 会给出哪个矩形。只问，状态不动；紧接着对同一个 [stroke] 调 [advance] 时
  /// 直接用这一次算好的
  ui.Rect? peek(Stroke stroke) => (_asked = _step(stroke, all: false)).rect;

  /// 这一笔现在是 [stroke]（上一帧的那一笔接着往后加了点）：返回这一帧要重画的矩形——[frame] 的像素网格上的整像素
  /// 矩形，没有裁到任何范围；与上一帧相比没有可重画的（没有新的点）时为 null。
  /// [all]：重画整笔（上一帧和这一帧的整笔外包之并）——调用方的画布换了（视口变了）时用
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
      // 点没有变（没有新的事件；提交时那一笔是同样的点另拷的一份）：这一帧没有可重画的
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

/// [LiveStrokeTracker] 往前走一步的结果：[stroke] 的折线（画不出东西时为 null）、要重画的矩形；`same` = 点没有变，状态
/// 不动
typedef _Step = ({Stroke stroke, StrokePolyline? line, ui.Rect? rect, bool same});
