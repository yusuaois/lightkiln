import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/document.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/vec.dart';
import 'stroke_index.dart';

/// 点中的一笔：在哪个画笔组件里、是哪一笔，这一点离它的边多远（C 像素；不大于 0 是盖住了）
@immutable
final class StrokeHit {
  final NodeId component;
  final Stroke stroke;
  final double gap;
  const StrokeHit(this.component, this.stroke, this.gap);

  bool get covers => gap <= 0;
}

/// [strokeGap] 一共算了几笔
@visibleForTesting
int debugStrokeGapsComputed = 0;

/// 笔画 [s] 的边离点 [at] 多远（C 像素）：到折线上最近那一处的距离减去那里的半径。半径逐点算（压力控制大小的
/// 一笔两头细），两点之间线性。负数是在笔里面；没有点时为 null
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

/// [local] 里开着的画笔组件的笔画中，C 里的点 [at] 点得中的那些（擦除的笔也算）：这一点离笔的边不超过
/// [tolerance]（C 像素）。盖住这一点的排在前面，后画的先、后面的组件先；只是靠近的排在后面，近的先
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
  // 稳定排序：一样近的保持「后画的先」
  mergeSort(near, compare: (a, b) => a.gap.compareTo(b.gap));
  return [...covering, ...near];
}

/// 这一下选 [hits] 里的哪一笔：点的还是上一次那个地方（[sameSpot]）、现在选中的 [selected] 也在表里时，是它的
/// 下一笔，到底了回到第一笔；不然是第一笔。表是空的时为 null
StrokeHit? cycleStrokeHit(List<StrokeHit> hits, {required NodeId? selected, required bool sameSpot}) {
  if (hits.isEmpty) return null;
  final i = sameSpot && selected != null ? hits.indexWhere((h) => h.stroke.id == selected) : -1;
  return hits[(i + 1) % hits.length];
}

/// 输出空间（L0 像素）里的点 [atOut] 点得中的笔画（[strokesAt]）。容差 [toleranceOut] 也是输出空间里的长度，按这一点
/// 那里的局部尺度换到 C。这一点没有原像时是空的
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
