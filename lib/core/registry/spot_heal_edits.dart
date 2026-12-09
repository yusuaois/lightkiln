import '../document/document_edits.dart';
import '../document/edit_document.dart';
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../document/snapshot.dart';
import '../geometry/vec.dart';
import 'retouch_tools.dart';

bool _pending(RetouchStroke s) => s.data is SpotHealData && (s.data as SpotHealData).isPending;

/// 污点修复的源点在文档里的读写（阶段 7c）。一笔污点修复先以没有源点（`SpotHealData.pending`）的样子进文档，
/// 源点之后才搜到。**同一笔（同一个 id）到处只有一个结果**：当前的修饰层，和每个历史快照（`doc.snapshots`，历史
/// 画笔和「恢复历史画面」共用）里的修饰层——快照记的是那一刻的文档，那一刻这一笔已经画下了，只是源点还没回来。
/// 搜索、写回（`SpotHealResolver`）和导出前的解析（`DocRenderExecutor.resolvePendingSpotHeals`）都经过这里
extension SpotHealEdits on EditDocument {
  /// 还没有源点的污点修复的 id（去重）：先是当前修饰层里的（文档顺序），再是只在快照里的（快照的顺序）
  List<NodeId> get pendingSpotHeals {
    final out = <NodeId>[];
    final seen = <NodeId>{};
    void add(Iterable<RetouchStroke> strokes) {
      for (final s in strokes) {
        if (_pending(s) && seen.add(s.id)) out.add(s.id);
      }
    }

    add(retouchStrokes);
    for (final snap in snapshots.values) {
      if (snap is HistorySnapshot) add(snap.retouch.readableStrokes);
    }
    return out;
  }

  /// 当前修饰层或某个快照里有没有还没有源点的 [id]
  bool hasPendingSpotHeal(NodeId id) => _stacks.any((st) => st.readableStrokes.any((s) => s.id == id && _pending(s)));

  /// [id] 在别处已经有的源点（先看当前修饰层，再按快照的顺序）：快照在源点回来之前拍下、回来之后才进文档的，
  /// 或者更早的版本只写回了当前修饰层的。没有时为 null
  Vec2? spotHealOffsetOf(NodeId id) {
    for (final st in _stacks) {
      for (final s in st.readableStrokes) {
        if (s.id != id) continue;
        final d = s.data;
        if (d is SpotHealData && d.offset != null) return d.offset;
      }
    }
    return null;
  }

  /// 每一处还没有源点的 [id] 都填上 [offset]（当前修饰层和每个快照）；哪里都没有时返回 this
  EditDocument withSpotHealOffset(NodeId id, Vec2 offset) => mapRetouchStacks((st) {
    for (final s in st.readableStrokes) {
      if (s.id != id) continue;
      if (!_pending(s)) return st;
      return st.replaceStroke(
        id,
        RetouchStroke(stroke: s.stroke, toolId: s.toolId, toolVersion: s.toolVersion, data: SpotHealData(offset: offset)),
      );
    }
    return st;
  });

  /// 每一处还没有源点的 [id] 都去掉（搜不到合适的源点）。[layer]：这一笔是连同这个修饰层一起加进文档的——去掉它
  /// 之后这一层空了的话层也去掉（加它的那一条历史正好回到前一条的内容）
  EditDocument withoutPendingSpotHeal(NodeId id, {NodeId? layer}) => mapRetouchStacks((st) {
    final next = st.removeStrokesWhere((s) => s.id == id && _pending(s));
    if (identical(next, st) || layer == null) return next;
    if (!next.layers.any((l) => l.id == layer && !l.isPlaceholder && l.strokes.isEmpty)) return next;
    return RetouchStack(layers: [for (final l in next.layers) if (l.id != layer) l], extras: next.extras);
  });

  /// 搜 [id] 的源点时用的文档：这一笔在当前修饰层里还没有源点时就是这份文档；只在快照里时是第一个带着它的快照的
  /// 子文档（[snapshotDocument]：在那一刻的内容上搜，这一笔下面是快照里它之前的修饰笔画）。哪里都没有时为 null
  EditDocument? spotHealSearchDocument(NodeId id) {
    if (retouchStrokes.any((s) => s.id == id && _pending(s))) return this;
    for (final e in snapshots.entries) {
      final snap = e.value;
      if (snap is! HistorySnapshot) continue;
      if (snap.retouch.readableStrokes.any((s) => s.id == id && _pending(s))) return snapshotDocument(e.key);
    }
    return null;
  }

  Iterable<RetouchStack> get _stacks sync* {
    yield retouch;
    for (final snap in snapshots.values) {
      if (snap is HistorySnapshot) yield snap.retouch;
    }
  }
}
