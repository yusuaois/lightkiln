import '../document/document_edits.dart';
import '../document/edit_document.dart';
import '../document/local_adjustment.dart';
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../document/snapshot.dart';
import 'retouch_tools.dart';

/// 快照之间的引用：修饰层里历史记录画笔的源、局部调整里恢复历史画面的快照
extension SnapshotClosure on EditDocument {
  /// 快照 [from] 传递地引用的快照，都从这份文档的 [snapshots] 里取：[from] 直接引用的（[snapshotRefsOf]），再加上
  /// 它们引用的，依此类推。这份文档里没有的跳过（引用照旧是缺失）；读不懂的原样带上、不往下找；每个快照只走一次
  /// （坏文件里可能有环）。按找到的先后排
  Map<NodeId, Snapshot> snapshotClosure(HistorySnapshot from) {
    final out = <NodeId, Snapshot>{};
    final ids = [...snapshotRefsOf(from)];
    for (var i = 0; i < ids.length; i++) {
      final id = ids[i];
      if (out.containsKey(id)) continue;
      final s = snapshots[id];
      if (s == null) continue;
      out[id] = s;
      if (s is HistorySnapshot) ids.addAll(snapshotRefsOf(s));
    }
    return out;
  }

  /// 这份文档直接引用、而且能用的快照（修饰层里历史记录画笔的源、局部调整里恢复历史画面的快照），按 [snapshots] 的次序
  Map<NodeId, HistorySnapshot> get referencedSnapshots {
    final ids = _refs(retouch, locals).toSet();
    return {
      for (final e in snapshots.entries)
        if (e.value case final HistorySnapshot s when ids.contains(e.key)) e.key: s,
    };
  }
}

/// 快照 [s] 直接引用的快照 id（按文档顺序，可能重复）：修饰层里历史记录画笔的源、局部调整里恢复历史画面的快照。
/// 读不懂的笔画、读不懂的局部调整不看
Iterable<NodeId> snapshotRefsOf(HistorySnapshot s) => _refs(s.retouch, s.locals);

Iterable<NodeId> _refs(RetouchStack retouch, List<LocalAdjustment> locals) sync* {
  for (final stroke in retouch.readableStrokes) {
    if (stroke.data case HistoryToolData(:final snapshotId?)) yield snapshotId;
  }
  for (final l in locals) {
    if (l.effect case HistoryRestoreEffect(:final snapshotId)) yield snapshotId;
  }
}
