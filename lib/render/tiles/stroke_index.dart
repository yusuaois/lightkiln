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

  final List<Stroke> strokes;
  final List<ui.Rect?> _bounds;
  final Map<(int, int), List<int>> _cells = {};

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
      final x0 = (b.left / cell).floor(), x1 = (b.right / cell).floor();
      final y0 = (b.top / cell).floor(), y1 = (b.bottom / cell).floor();
      for (var y = y0; y <= y1; y++) {
        for (var x = x0; x <= x1; x++) {
          (_cells[(x, y)] ??= []).add(i);
        }
      }
    }
  }

  /// 外包与 [rect]（C 像素）相交的笔画的下标，升序（= 文档顺序）
  List<int> queryIndices(ui.Rect rect) {
    final x0 = (rect.left / cell).floor(), x1 = (rect.right / cell).floor();
    final y0 = (rect.top / cell).floor(), y1 = (rect.bottom / cell).floor();
    final hit = <int>{};
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        for (final i in _cells[(x, y)] ?? const <int>[]) {
          // 闭区间比较：贴着边的也算相交（保守）
          final b = _bounds[i]!;
          if (b.left <= rect.right &&
              b.right >= rect.left &&
              b.top <= rect.bottom &&
              b.bottom >= rect.top) {
            hit.add(i);
          }
        }
      }
    }
    return hit.toList()..sort();
  }

  /// 外包与 [rect] 相交的笔画，按文档顺序
  List<Stroke> query(ui.Rect rect) => [for (final i in queryIndices(rect)) strokes[i]];
}
