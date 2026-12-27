import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/registry/snapshot_closure.dart';
import '../../render/thumbnail_renderer.dart';
import '../providers.dart';

/// Snapshot image for `history_brush_layer`, which only tests use. The app keeps the source of the
/// history brush in the document ([HistoryPanelNotifier.brushSource]).
final historyBrushSnapshot = ValueNotifier<ui.Image?>(null);

/// Source of both history tools: a snapshot of a history entry with develop, retouching and local
/// adjustments, without geometry.
///
/// Compared by identity: after a rewrite ([HistoryPanelNotifier.followRewrite], same `snapshotId`)
/// it is another source, and the live session must be prepared again.
@immutable
class HistoryBrushSource {
  /// The history entry it comes from ([DocHistoryEntry.id]).
  final int entryId;

  /// Id under which the first stroke writes it to `doc.snapshots`.
  final NodeId snapshotId;
  final HistorySnapshot snapshot;

  /// All snapshots that [snapshot] refers to, directly or not (`snapshotClosure`). Written to the
  /// document with it, since the current document may be on a branch without them.
  final Map<NodeId, Snapshot> referenced;

  const HistoryBrushSource(this.entryId, this.snapshotId, this.snapshot, {this.referenced = const {}});

  /// Adds the snapshot and those it refers to, in the same edit as the first stroke that uses them
  /// or the change to this source.
  ///
  /// Keeps snapshots of [d] with the same id, which may be newer (with the source of a spot heal).
  /// Returns [d] itself when it has them all.
  EditDocument writeInto(EditDocument d) {
    final add = <NodeId, Snapshot>{
      for (final e in {snapshotId: snapshot, ...referenced}.entries)
        if (!d.snapshots.containsKey(e.key)) e.key: e.value,
    };
    return add.isEmpty ? d : d.copyWith(snapshots: {...d.snapshots, ...add});
  }
}

@immutable
class HistoryPanelState {
  final HistoryBrushSource? brushSource;
  const HistoryPanelState({this.brushSource});
}

/// Actions of the history panel. The entries are those of [DocumentState.history].
class HistoryPanelNotifier extends Notifier<HistoryPanelState> {
  @override
  HistoryPanelState build() {
    // The source belongs to the previous photo.
    ref.listen(documentProvider.select((s) => s.path), (prev, next) {
      if (prev != next) state = const HistoryPanelState();
    });
    return const HistoryPanelState();
  }

  /// Jumps to entry [index]. Later entries stay until the next edit.
  void revertTo(int index) =>
      ref.read(documentProvider.notifier).jumpTo(index);

  /// Makes entry [index] the source of both history tools: a snapshot without geometry, since
  /// rendering applies the current one.
  ///
  /// Deselects a history layer that uses another snapshot, so that the next stroke starts a new
  /// one. On the local adjustments page the selection stays.
  void selectBrushSource(int index) {
    final doc = ref.read(documentProvider);
    if (index < 0 || index >= doc.history.length) return;
    final entry = doc.history[index];
    final d = entry.doc;
    final existing = state.brushSource;
    if (existing != null && existing.entryId == entry.id) {
      _deselectOther(existing.snapshotId);
      return;
    }
    HistorySnapshot taken(DateTime at) => HistorySnapshot(
      label: entry.labelKeys.join(','),
      at: at,
      fromRevision: d.revision,
      develop: d.develop,
      retouch: d.retouch,
      locals: d.locals,
    );
    // Only references to earlier snapshots are valid, so make this one later than all it refers to.
    // They can lie in the future when the clock was set back or another device has a fast clock.
    var at = DateTime.now().toUtc();
    final referenced = d.snapshotClosure(taken(at));
    for (final s in referenced.values.whereType<HistorySnapshot>()) {
      final after = s.at.add(const Duration(milliseconds: 1));
      if (after.isAfter(at)) at = after;
    }
    final source = HistoryBrushSource(entry.id, NodeId.generate(NodeId.snapshot), taken(at), referenced: referenced);
    state = HistoryPanelState(brushSource: source);
    _deselectOther(source.snapshotId);
  }

  /// Follows a rewrite of the history with [f] (`DocumentNotifier.rewriteHistory`, which also gives
  /// [moved]).
  ///
  /// The source is a copy of an entry, so its content is rewritten too, and it points to the new id
  /// of the entry. `snapshotId` stays. Without any change the source is the same object.
  void followRewrite(EditDocument Function(EditDocument d) f, Map<int, int> moved) {
    final s = state.brushSource, doc = ref.read(documentProvider).doc;
    if (s == null || doc == null) return;
    final held = EditDocument(source: doc.source, snapshots: {s.snapshotId: s.snapshot, ...s.referenced});
    final next = f(held);
    final entryId = moved[s.entryId] ?? s.entryId;
    if (identical(next, held) && entryId == s.entryId) return;
    state = HistoryPanelState(
      brushSource: HistoryBrushSource(
        entryId,
        s.snapshotId,
        next.snapshots[s.snapshotId]! as HistorySnapshot,
        referenced: {for (final id in s.referenced.keys) id: next.snapshots[id]!},
      ),
    );
  }

  void _deselectOther(NodeId source) {
    if (ref.read(developToolProvider) == DevelopTool.local) return;
    final effect = ref.read(selectedLocalProvider)?.effect;
    if (effect is HistoryRestoreEffect && effect.snapshotId != source) {
      ref.read(selectedLocalIdProvider.notifier).set(null);
    }
  }

  void clearBrushSource() => state = const HistoryPanelState();

  /// Clears the history of the current photo, except for the current version, and the thumbnails.
  void clear() {
    ref.read(documentProvider.notifier).clearHistory();
    ref.read(thumbnailRendererProvider.notifier).removeNamespace('history');
    state = const HistoryPanelState();
  }
}

final historyPanelProvider =
    NotifierProvider<HistoryPanelNotifier, HistoryPanelState>(
      HistoryPanelNotifier.new,
    );
