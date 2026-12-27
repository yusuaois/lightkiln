import 'dart:ui' as ui;

import '../../core/document/stroke.dart';

/// 一组笔画（一个画笔组件）按外包建的空间索引：规范空间 C 的均匀网格，每格记下外包与它相交的笔画。
/// 按 tile 光栅化时用它取「与这个 tile 相交的笔画」，其余的不画（§3.1.9；阶段 6 子步骤 g 的 TileKey
/// 也用它取相交笔画的指纹）。
///
/// 外包 = [Stroke.bounds]（点的外包 ⊕ 半径；压力只会让半径变小）。查询时调用方再把矩形外扩抗锯齿边
/// 那么多。只要求保守：多给的笔画由光栅化器按自己的外包跳过，结果不变
final class StrokeIndex {
  /// 格子边长（C 像素）
  static const double cell = 1024;

  /// 一笔盖住的格子多过这个数就不进格子，每次查询都看它的外包：坏文件里的半径、坐标可以大到格子记不完。
  /// 6 万 × 4 万像素的照片整张是 2360 格
  static const int maxCells = 4096;

  final List<Stroke> strokes;
  final List<ui.Rect?> _bounds;
  final Map<(int, int), List<int>> _cells = {};
  final List<int> _outside = [];

  static final _memo = Expando<StrokeIndex>('strokeIndex');

  /// [owner]（不可变的画笔组件）的笔画 [strokes] 的索引：建一次记在 [owner] 上。每次渲染（预览、直方图、
  /// 缩略图、每一批 tile……）都要它，而一次编辑只换掉被改的那个组件——别的组件、撤销 / 重做回来的组件直接取用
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

  /// [r] 盖住的格子；多过 [maxCells] 或者离原点太远时为 null
  static ({int x0, int y0, int x1, int y1})? _cellsOn(ui.Rect r) {
    const far = cell * (1 << 20);
    if (!(r.left > -far && r.top > -far && r.right < far && r.bottom < far)) return null;
    final x0 = (r.left / cell).floor(), x1 = (r.right / cell).floor();
    final y0 = (r.top / cell).floor(), y1 = (r.bottom / cell).floor();
    return (x1 - x0 + 1) * (y1 - y0 + 1) > maxCells ? null : (x0: x0, y0: y0, x1: x1, y1: y1);
  }

  /// 外包与 [rect]（C 像素）相交的笔画的下标，升序（= 文档顺序）
  List<int> queryIndices(ui.Rect rect) {
    // 闭区间比较：贴着边的也算相交（保守）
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

  /// 外包与 [rect] 相交的笔画，按文档顺序
  List<Stroke> query(ui.Rect rect) => [for (final i in queryIndices(rect)) strokes[i]];
}
