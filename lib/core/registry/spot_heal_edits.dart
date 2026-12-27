import '../document/document_edits.dart';
import '../document/edit_document.dart';
import '../document/node_id.dart';
import '../document/retouch.dart';
import '../document/snapshot.dart';
import '../geometry/vec.dart';
import 'retouch_tools.dart';

bool _pending(RetouchStroke s) => s.data is SpotHealData && (s.data as SpotHealData).isPending;

/// Reads and writes the sources of spot-heal strokes in a document.
///
/// A spot heal enters the document without a source (`SpotHealData.pending`), which is found later.
/// A stroke id has one result everywhere: in the current retouch layers and in those of every
/// snapshot, which may have been taken before the source arrived. The search (`SpotHealResolver`)
/// and the resolution before an export (`DocRenderExecutor.resolvePendingSpotHeals`) both use this.
extension SpotHealEdits on EditDocument {
  /// Ids of spot heals without a source: first those in the current layers, then those only in
  /// snapshots.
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

  /// Whether the current layers or a snapshot hold [id] without a source.
  bool hasPendingSpotHeal(NodeId id) => _stacks.any((st) => st.readableStrokes.any((s) => s.id == id && _pending(s)));

  /// A source that [id] already has elsewhere: in the current layers, or else in a snapshot. Null
  /// when none.
  ///
  /// Happens when a snapshot was taken before the source arrived and entered the document
  /// afterwards.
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

  /// Sets [offset] wherever [id] has no source yet. Returns this when there is no such place.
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

  /// Removes [id] wherever it has no source, after the search found none.
  ///
  /// [layer] is the retouch layer that was added together with the stroke. It is removed too when
  /// it becomes empty, so the history entry then equals the one before it.
  EditDocument withoutPendingSpotHeal(NodeId id, {NodeId? layer}) => mapRetouchStacks((st) {
    final next = st.removeStrokesWhere((s) => s.id == id && _pending(s));
    if (identical(next, st) || layer == null) return next;
    if (!next.layers.any((l) => l.id == layer && !l.isPlaceholder && l.strokes.isEmpty)) return next;
    return RetouchStack(layers: [for (final l in next.layers) if (l.id != layer) l], extras: next.extras);
  });

  /// Document in which to search the source of [id].
  ///
  /// This document when the stroke is pending in the current layers, otherwise the sub-document of
  /// the first snapshot that holds it ([snapshotDocument]), with the content of that moment. Null
  /// when it is nowhere.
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
