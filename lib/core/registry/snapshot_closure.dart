import '../document/document_edits.dart';
import '../document/edit_document.dart';
import '../document/local_adjustment.dart';
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../document/snapshot.dart';
import 'retouch_tools.dart';

/// References between snapshots, from history brush strokes and history restores.
extension SnapshotClosure on EditDocument {
  /// All snapshots of this document that [from] refers to, directly or through others.
  ///
  /// Missing ones are skipped. Unknown ones are included but not followed. Each is visited once,
  /// since a damaged file may contain cycles. Ordered as found.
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

  /// Usable snapshots this document refers to directly, in the order of [snapshots].
  Map<NodeId, HistorySnapshot> get referencedSnapshots {
    final ids = _refs(retouch, locals).toSet();
    return {
      for (final e in snapshots.entries)
        if (e.value case final HistorySnapshot s when ids.contains(e.key)) e.key: s,
    };
  }
}

/// Ids of the snapshots that [s] refers to directly, in document order, possibly repeated. Unknown
/// strokes and local adjustments are ignored.
Iterable<NodeId> snapshotRefsOf(HistorySnapshot s) => _refs(s.retouch, s.locals);

Iterable<NodeId> _refs(RetouchStack retouch, List<LocalAdjustment> locals) sync* {
  for (final stroke in retouch.readableStrokes) {
    if (stroke.data case HistoryToolData(:final snapshotId?)) yield snapshotId;
  }
  for (final l in locals) {
    if (l.effect case HistoryRestoreEffect(:final snapshotId)) yield snapshotId;
  }
}
