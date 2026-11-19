import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/geometry/vec.dart';

/// tile 的边长（层的像素）。S2：512 合适
const int kTileEdge = 512;

/// 两条边都不超过它的层整层当作一个 tile（S2：适合窗口显示时少掉每个 tile 的 pass 固定开销）
const int kSingleTileMaxEdge = 2048;

/// tile 所在的空间：规范空间 C（修饰层、覆盖率）或输出空间 O（warp 及之后）
enum TileSpace { canonical, output }

/// 层的像素网格上的整数矩形：像素 `[left, right) × [top, bottom)`（像素 i 覆盖 [i, i+1)）。
/// 规范空间的层可以伸到源图之外，坐标可以是负的
@immutable
final class TileRect {
  final int left, top, right, bottom;

  const TileRect(this.left, this.top, this.right, this.bottom);
  const TileRect.fromLTWH(int left, int top, int width, int height)
    : this(left, top, left + width, top + height);

  /// 包住 [r] 的最小整像素矩形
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

  /// 包住两者的最小矩形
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

/// 一个 tile（§3.1.9）：空间、LOD、网格下标。网格锚在空间的原点：tile (ix, iy) 覆盖层的像素
/// `[ix·512, (ix+1)·512) × [iy·512, (iy+1)·512)`，与层的范围相交的部分才存在。单 tile 的层只有
/// (0, 0)，覆盖整层
@immutable
final class TileId {
  final TileSpace space;

  /// 输出空间：输出 LOD k；规范空间：规范层级 m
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

/// 一层的 tile 划分：层在自己的像素网格上占 [bounds]
@immutable
final class TileLayer {
  final TileSpace space;
  final int lod;
  final TileRect bounds;

  const TileLayer(this.space, this.lod, this.bounds);

  /// 输出空间 LOD [k] 的层：`ceil(L0 输出尺寸 / 2^k)` 个像素（与 `GeometryChainWarp.warpGeometry`
  /// 的输出尺寸相同）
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

  /// 测试用：代替 [kTileEdge] / [kSingleTileMaxEdge]（用小图也能测到多 tile 的层）。null = 用常量
  @visibleForTesting
  static int? debugTileEdge;
  @visibleForTesting
  static int? debugSingleTileMaxEdge;

  static int get _edge => debugTileEdge ?? kTileEdge;
  static int get _singleMax => debugSingleTileMaxEdge ?? kSingleTileMaxEdge;

  /// 整层一个 tile
  bool get isSingle => bounds.width <= _singleMax && bounds.height <= _singleMax;

  /// [id] 覆盖的像素（已裁到层内）
  TileRect rectOf(TileId id) {
    assert(id.space == space && id.lod == lod, '$id 不属于这一层');
    if (isSingle) {
      assert(id.ix == 0 && id.iy == 0);
      return bounds;
    }
    return TileRect.fromLTWH(id.ix * _edge, id.iy * _edge, _edge, _edge).intersect(bounds);
  }

  /// 与像素矩形 [r] 相交的 tile（按行、再按列）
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

  /// 这一层的全部 tile
  List<TileId> get tiles => tilesCovering(bounds);

  /// 把这一层均分成边长不超过 [maxEdge] 的块（按行、再按列；每个方向上块数最少、各块大小最多差 1 个像素）。
  /// 导出逐块渲染用：块不进缓存，不需要对齐 tile 网格，均分可以避免最后一列 / 一行只剩一条窄边
  /// （每一块的 pass 数是固定的）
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

  /// 向下取整的除法（坐标可以是负的；Dart 的 % 对正除数总是非负）
  static int _floorDiv(int v) => (v - v % _edge) ~/ _edge;

  @override
  bool operator ==(Object other) =>
      other is TileLayer && other.space == space && other.lod == lod && other.bounds == bounds;

  @override
  int get hashCode => Object.hash(space, lod, bounds);

  @override
  String toString() => 'TileLayer(${space.name}, lod $lod, $bounds)';
}
