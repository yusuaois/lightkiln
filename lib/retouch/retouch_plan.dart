import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/registry/retouch_tools.dart';
import '../persistence/codec_v2/codec_v2.dart';
import '../render/graph/v2/doc_graph.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// 一笔的覆盖率矩形超过这么多像素时（能切的工具）按 [kRetouchPieceEdge] 的网格切成几块，每块一个补丁
/// （阶段 6 子步骤 d：一笔跨大半幅图的长仿制在 L0 上是 20 MP、80 MB 的补丁）
const int kRetouchPatchMaxPixels = 2048 * 2048;

/// 切块的网格边长（层的像素，网格锚在层的原点）
const int kRetouchPieceEdge = 1024;

/// 测试用：代替 [kRetouchPatchMaxPixels] / [kRetouchPieceEdge]（小图上也能测到切块）。null = 用常量
@visibleForTesting
int? debugRetouchPatchMaxPixels;
@visibleForTesting
int? debugRetouchPieceEdge;

/// 切块的两个门槛现在的取值：门槛不同，同一份修饰层的计划不同
(int, int) get retouchPieceLimits =>
    (debugRetouchPatchMaxPixels ?? kRetouchPatchMaxPixels, debugRetouchPieceEdge ?? kRetouchPieceEdge);

/// 修饰层在一个规范 frame 上的计划里的一个单元：一笔（或一笔的一块）的「补丁」，或者层不透明度 < 1 时这一层
/// 末尾的一块混合补丁。
///
/// 补丁 = 它的矩形 [rect] 上「到这个单元为止」的完整合成结果。所以任何一块区域的修饰结果 = 底图 + 与它相交的
/// 补丁按下标顺序画上去（后面的盖住前面的）。
@immutable
final class RetouchUnit {
  /// 在 [RetouchPlan.units] 里的下标（= 合成顺序）
  final int index;

  /// 依赖分段的段号（跨层统一编号；层的混合自成一段）。一笔从「段输入」读：只有段号更小的单元
  final int stage;

  /// 所在的修饰层
  final NodeId layer;

  /// 笔画单元：这一笔；混合单元为 null
  final RetouchStroke? stroke;

  /// 写的矩形（规范层的像素）
  final TileRect rect;

  /// 这一笔是整笔（覆盖率矩形）还是切出来的一块
  final bool piece;

  /// 从段输入读的矩形；null = 不读（历史画笔、混合单元）
  final TileRect? read;

  /// 混合单元：这一层的不透明度
  final double? mixOpacity;

  /// 画这个单元之前画布上的内容：下标更小、矩形与 [rect] 相交的单元（按下标升序）。
  /// 混合单元：层之前的单元（「层输入」）
  final List<int> dst;

  /// 读的段输入：段号更小、矩形与 [read] 相交的单元（升序）。混合单元：到层末尾为止的单元（「层结果」）
  final List<int> src;

  /// 补丁的键：单元自己的内容（笔画指纹、矩形、frame、底图）+ [dst]、[src] 的键 + 快照的键（Merkle 式：
  /// 只有与它传递相交的单元变了它才变）。64 位（[retouchKey]）：缓存里条目多，`Object.hash` 的 29 位撞上
  /// 就是静默显示错的内容
  final int key;

  /// 修复的膜的键（膜只读段输入：笔画、覆盖率矩形、frame、底图、[src] 的键）；不是修复时为 null
  final int? membraneKey;

  const RetouchUnit({
    required this.index,
    required this.stage,
    required this.layer,
    required this.stroke,
    required this.rect,
    required this.piece,
    required this.read,
    required this.mixOpacity,
    required this.dst,
    required this.src,
    required this.key,
    required this.membraneKey,
  });

  bool get isMix => stroke == null;

  @override
  String toString() =>
      'RetouchUnit($index, stage $stage, ${isMix ? 'mix ${mixOpacity!}' : stroke!.toolId}, $rect'
      '${read == null ? '' : ', read $read'}, dst $dst, src $src)';
}

/// 修饰层在一个规范 frame 上的计划（阶段 6 子步骤 d）：每个单元写哪里、读哪里、依赖谁、键是什么。
/// 纯 Dart，不碰 GPU；整层渲染（每段一个整层 pass）和按区域渲染（补丁）共用它的键（膜缓存、补丁缓存）。
///
/// 依赖一律按 frame 上的**像素矩形**判断（覆盖率矩形含 ±2 px 和抗锯齿边，读取矩形含双线性的一圈），
/// 不用 C 里的 `retouchTargetBounds`：粗 LOD 上像素的取整和抗锯齿边比 C 里的余量大。语义与依赖分段相同：
/// 一笔读段输入（段号更小的单元），写在紧邻的前一状态上（下标更小的单元，含同段更早的笔画）。
final class RetouchPlan {
  final RasterFrame frame;

  /// 底图的键：源图身份、frame、降噪
  final int baseKey;
  final List<RetouchUnit> units;

  /// 修复笔画（按对象身份）→ 它的膜的键（整层渲染查膜缓存用；修复不切块，一笔只有一个单元）
  final Map<RetouchStroke, int> membraneKeys;

  RetouchPlan._(this.frame, this.baseKey, this.units, this.membraneKeys);

  /// [segments]：渲染图里的修饰段（按顺序）。[baseKey]：底图的键（[retouchKey]）。[snapshotKey]：历史画笔
  /// 引用的快照的内容键
  factory RetouchPlan.build({
    required List<RetouchSegmentNode> segments,
    required RasterFrame frame,
    required int baseKey,
    required int Function(NodeId id) snapshotKey,
  }) {
    final units = <RetouchUnit>[];
    final membraneKeys = Map<RetouchStroke, int>.identity();
    final e = frame.extent;
    final frameKey = [frame.width, frame.height, e.left, e.top, e.width, e.height];
    List<int> rectKey(TileRect r) => [r.left, r.top, r.right, r.bottom];
    var stage = 0;
    var layerFirst = 0;

    List<int> overlapping(TileRect r, {int end = -1, int maxStage = 1 << 30}) => [
      for (final u in units)
        if ((end < 0 || u.index < end) && u.stage < maxStage && u.rect.overlaps(r)) u.index,
    ];
    List<int> keysOf(List<int> idx) => [for (final i in idx) units[i].key];

    for (final seg in segments) {
      if (seg.firstOfLayer) layerFirst = units.length;
      for (final s in seg.strokes) {
        final rt = retouchRuntimeFor(s.toolId);
        if (rt == null) continue;
        final cov = retouchCoverageRect(s.stroke, frame, halo: rt.coverageHalo(s.stroke));
        if (cov == null) continue;
        final pieces = rt.splittable && cov.area > (debugRetouchPatchMaxPixels ?? kRetouchPatchMaxPixels)
            ? _pieces(s.stroke, cov, frame)
            : [cov];
        final strokeFp = s.fp;
        final snap = switch (s.data) {
          HistoryToolData(:final snapshotId?) => snapshotKey(snapshotId),
          _ => 0,
        };
        for (final rect in pieces) {
          final read = rt.readPixels(s, rect, frame);
          final dst = overlapping(rect);
          final src = read == null ? const <int>[] : overlapping(read, maxStage: stage);
          final srcKey = keysOf(src);
          final membraneKey = rt.hasMembranes
              ? retouchKey(['membrane', s.toolId, strokeFp, rectKey(cov), frameKey, baseKey, srcKey])
              : null;
          if (membraneKey != null) membraneKeys[s] = membraneKey;
          units.add(
            RetouchUnit(
              index: units.length,
              stage: stage,
              layer: seg.layer.id,
              stroke: s,
              rect: rect,
              piece: pieces.length > 1,
              read: read,
              mixOpacity: null,
              dst: dst,
              src: src,
              key: retouchKey([
                'unit', s.toolId, strokeFp, rectKey(rect), frameKey, baseKey, keysOf(dst), srcKey, snap, //
              ]),
              membraneKey: membraneKey,
            ),
          );
        }
      }
      stage++;
      if (seg.lastOfLayer && seg.layer.opacity < 1) {
        // 层不透明度：mix(层输入, 层结果, opacity)。层里每个单元的矩形一块混合补丁；它们都在这一层的
        // 单元之后，所以盖住层结果
        final end = units.length;
        final op = seg.layer.opacity.clamp(0.0, 1.0);
        for (var i = layerFirst; i < end; i++) {
          final rect = units[i].rect;
          final before = overlapping(rect, end: layerFirst);
          final after = overlapping(rect, end: end);
          units.add(
            RetouchUnit(
              index: units.length,
              stage: stage,
              layer: seg.layer.id,
              stroke: null,
              rect: rect,
              piece: false,
              read: null,
              mixOpacity: op,
              dst: before,
              src: after,
              key: retouchKey(['mix', op, rectKey(rect), frameKey, baseKey, keysOf(before), keysOf(after)]),
              membraneKey: null,
            ),
          );
        }
        stage++;
      }
    }
    return RetouchPlan._(frame, baseKey, List.unmodifiable(units), membraneKeys);
  }

  /// 长笔画切块：覆盖率矩形与 [kRetouchPieceEdge] 网格的交，只留笔画经过的格子（折线每一段的外包 ⊕ 半径 ⊕
  /// 抗锯齿边与格子相交）。没有经过的格子里覆盖率处处为 0，这一笔不改那里的像素
  static List<TileRect> _pieces(Stroke s, TileRect cov, RasterFrame frame) {
    final edge = debugRetouchPieceEdge ?? kRetouchPieceEdge;
    final sx = frame.width / frame.extent.width, sy = frame.height / frame.extent.height;
    final pts = s.points.xy;
    final n = s.points.length;
    final pad = s.radius * math.max(sx, sy) + 4;
    final segs = <TileRect>[];
    for (var i = 0; i < math.max(1, n - 1); i++) {
      final j = math.min(i + 1, n - 1);
      final x0 = frame.toPixelX(pts[2 * i].toDouble()), y0 = frame.toPixelY(pts[2 * i + 1].toDouble());
      final x1 = frame.toPixelX(pts[2 * j].toDouble()), y1 = frame.toPixelY(pts[2 * j + 1].toDouble());
      segs.add(
        TileRect(
          (math.min(x0, x1) - pad).floor(),
          (math.min(y0, y1) - pad).floor(),
          (math.max(x0, x1) + pad).ceil(),
          (math.max(y0, y1) + pad).ceil(),
        ),
      );
    }
    final out = <TileRect>[];
    final gx0 = (cov.left / edge).floor(), gx1 = ((cov.right - 1) / edge).floor();
    final gy0 = (cov.top / edge).floor(), gy1 = ((cov.bottom - 1) / edge).floor();
    for (var gy = gy0; gy <= gy1; gy++) {
      for (var gx = gx0; gx <= gx1; gx++) {
        final cell = TileRect(gx * edge, gy * edge, (gx + 1) * edge, (gy + 1) * edge).intersect(cov);
        if (cell.isEmpty) continue;
        if (segs.any((r) => r.overlaps(cell))) out.add(cell);
      }
    }
    return out;
  }

  /// 要画出 [consumers]（规范层的像素矩形）上的修饰结果，需要哪些单元的补丁：与它们相交的单元，加上这些单元
  /// 传递依赖的单元（[RetouchUnit.dst]、[RetouchUnit.src]）。[have] 返回 true 的单元（缓存里已有）不再展开
  /// 它的依赖。返回升序的下标。[where]：只从它选中的单元出发（它们的依赖照常展开）——只拼一部分单元时用
  /// （实时会话的检查点：这一笔之前的内容不含它所在的层末尾的混合补丁）
  List<int> needed(
    Iterable<TileRect> consumers, {
    bool Function(RetouchUnit u)? have,
    bool Function(RetouchUnit u)? where,
  }) {
    final mark = List.filled(units.length, false);
    final work = <int>[];
    for (final u in units) {
      if ((where == null || where(u)) && consumers.any((c) => c.overlaps(u.rect))) {
        mark[u.index] = true;
        work.add(u.index);
      }
    }
    while (work.isNotEmpty) {
      final u = units[work.removeLast()];
      if (have?.call(u) ?? false) continue;
      for (final d in [...u.dst, ...u.src]) {
        if (!mark[d]) {
          mark[d] = true;
          work.add(d);
        }
      }
    }
    return [
      for (var i = 0; i < units.length; i++)
        if (mark[i]) i,
    ];
  }

  /// 与 [r] 相交的单元（升序）：画 [r] 上的合成结果要画的补丁
  List<int> overlapping(TileRect r) => [
    for (final u in units)
      if (u.rect.overlaps(r)) u.index,
  ];
}

/// 修饰层缓存的键：64 位 FNV-1a（[TreeHasher]）。[parts] 只能是基本类型和它们的 List
int retouchKey(List<Object?> parts) => (TreeHasher()..add(parts)).value;
