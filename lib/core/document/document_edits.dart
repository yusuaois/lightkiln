import '../geometry/source_info.dart';
import 'document_geometry.dart';
import 'edit_document.dart';
import 'local_adjustment.dart';
import 'mask_component.dart';
import 'node_id.dart';
import 'retouch.dart';
import 'snapshot.dart';
import 'stroke.dart';

T _mark<T>(void Function() note, T value) {
  note();
  return value;
}

/// Common edits of a document, as pure functions that return a new one and share unchanged objects.
///
/// UI and state code change local adjustments and retouch layers only through these.
extension EditDocumentEdits on EditDocument {
  /// Whether the document holds any edit, apart from unknown data. Without edits it renders like
  /// [EditDocument.original].
  bool get hasEdits =>
      develop != EditDocument.original(source).develop ||
      geometry != EditDocument.original(source).geometry ||
      retouch.layers.isNotEmpty ||
      locals.isNotEmpty ||
      snapshots.isNotEmpty ||
      output != OutputParams.neutral;

  int indexOfLocal(NodeId id) => locals.indexWhere((l) => l.id == id);

  LocalAdjustment? localById(NodeId id) {
    final i = indexOfLocal(id);
    return i < 0 ? null : locals[i];
  }

  EditDocument addLocal(LocalAdjustment l) => copyWith(locals: [...locals, l]);

  /// Updates the item [id]. Returns this document when the item is missing or a placeholder.
  EditDocument updateLocal(
    NodeId id,
    LocalAdjustment Function(LocalAdjustment l) f,
  ) {
    final i = indexOfLocal(id);
    if (i < 0 || locals[i].isPlaceholder) return this;
    final next = f(locals[i]);
    if (identical(next, locals[i])) return this;
    return copyWith(locals: [...locals.sublist(0, i), next, ...locals.sublist(i + 1)]);
  }

  EditDocument removeLocal(NodeId id) =>
      copyWith(locals: [for (final l in locals) if (l.id != id) l]);

  /// Appends a stroke to the last editable retouch layer.
  ///
  /// Creates a layer when there is none. Its name is empty, which the UI shows as the default name.
  EditDocument appendRetouchStroke(RetouchStroke s, {NodeId? newLayerId}) {
    final layers = retouch.layers;
    for (var i = layers.length - 1; i >= 0; i--) {
      final l = layers[i];
      if (l.isPlaceholder) continue;
      final next = [...layers];
      next[i] = l.copyWith(strokes: [...l.strokes, s]);
      return copyWith(retouch: RetouchStack(layers: next, extras: retouch.extras));
    }
    final layer = RetouchLayer(
      id: newLayerId ?? NodeId.generate(NodeId.retouchLayer),
      strokes: [s],
    );
    return copyWith(
      retouch: RetouchStack(layers: [...layers, layer], extras: retouch.extras),
    );
  }

  /// Replaces the retouch stroke [id], for example to store the source found for a spot heal.
  EditDocument replaceRetouchStroke(NodeId id, RetouchItem replacement) {
    final next = retouch.replaceStroke(id, replacement);
    return identical(next, retouch) ? this : copyWith(retouch: next);
  }

  /// Removes the retouch strokes that match [test]. Unknown strokes and emptied layers stay.
  EditDocument removeRetouchStrokesWhere(bool Function(RetouchStroke s) test) {
    final next = retouch.removeStrokesWhere(test);
    return identical(next, retouch) ? this : copyWith(retouch: next);
  }

  /// All readable retouch strokes, in document order.
  Iterable<RetouchStroke> get retouchStrokes => retouch.readableStrokes;

  EditDocument withSnapshot(NodeId id, HistorySnapshot s) =>
      copyWith(snapshots: {...snapshots, id: s});

  /// Applies [f] to the current [retouch] stack and to the one in every [HistorySnapshot].
  ///
  /// A snapshot holds the full content of its moment, so a stroke with the same id is the same
  /// stroke in both. [f] returns the same object for "no change"; when nothing changes, so does
  /// this. Unknown snapshots are left alone.
  EditDocument mapRetouchStacks(RetouchStack Function(RetouchStack s) f) {
    final r = f(retouch);
    Map<NodeId, Snapshot>? snaps;
    for (final e in snapshots.entries) {
      final s = e.value;
      if (s is! HistorySnapshot) continue;
      final sr = f(s.retouch);
      if (identical(sr, s.retouch)) continue;
      (snaps ??= {...snapshots})[e.key] = s.withRetouch(sr);
    }
    if (identical(r, retouch) && snaps == null) return this;
    return copyWith(retouch: r, snapshots: snaps ?? snapshots);
  }

  /// Sub-document of snapshot [id]: source, current geometry, and the snapshot's develop and
  /// retouch layers.
  ///
  /// It also holds the earlier snapshots, the only ones its history brush strokes may use, but no
  /// local adjustments. Used to render snapshots and to search spot-heal sources on the content of
  /// that moment. Null when the snapshot is missing or unknown.
  EditDocument? snapshotDocument(NodeId id) {
    final snap = snapshots[id];
    if (snap is! HistorySnapshot) return null;
    final earlier = {
      for (final e in snapshots.entries)
        if (e.value is HistorySnapshot && (e.value as HistorySnapshot).at.isBefore(snap.at)) e.key: e.value,
    };
    return EditDocument(
      source: source,
      develop: snap.develop,
      geometry: geometry,
      retouch: snap.retouch,
      snapshots: earlier,
    );
  }

  /// Like [snapshotDocument], with the snapshot's local adjustments. This is what a history restore
  /// renders.
  ///
  /// Call it on the document that is rendered, after it was derived for its purpose, because the
  /// geometry comes from there. Memoized on the snapshot: the same geometry, source and snapshot
  /// map give the same object. Null when the snapshot is missing or unknown.
  EditDocument? snapshotDocumentWithLocals(NodeId id) {
    final snap = snapshots[id];
    if (snap is! HistorySnapshot) return null;
    return _SnapshotDocMemo.of(snap, this);
  }
}

/// Memo of [EditDocumentEdits.snapshotDocumentWithLocals], stored on the snapshot object.
///
/// Looked up by the geometry, source and snapshot map objects. Each snapshot keeps its latest few
/// entries, because documents in the history and different purposes share it.
final class _SnapshotDocMemo {
  static final _memo = Expando<_SnapshotDocMemo>('snapshotDocumentWithLocals');
  static const _kEach = 4;

  final _entries = <(DocumentGeometry, SourceInfo, Map<NodeId, Snapshot>, EditDocument)>[];

  static EditDocument of(HistorySnapshot snap, EditDocument doc) {
    final m = _memo[snap] ??= _SnapshotDocMemo();
    final entries = m._entries;
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (identical(e.$1, doc.geometry) && identical(e.$2, doc.source) && identical(e.$3, doc.snapshots)) {
        if (i != entries.length - 1) {
          entries
            ..removeAt(i)
            ..add(e);
        }
        return e.$4;
      }
    }
    final sub = EditDocument(
      source: doc.source,
      develop: snap.develop,
      geometry: doc.geometry,
      retouch: snap.retouch,
      locals: snap.locals,
      snapshots: {
        for (final e in doc.snapshots.entries)
          if (e.value case final HistorySnapshot h when h.at.isBefore(snap.at)) e.key: h,
      },
    );
    entries.add((doc.geometry, doc.source, doc.snapshots, sub));
    if (entries.length > _kEach) entries.removeAt(0);
    return sub;
  }
}

/// Common edits of retouch layers, shared by documents and snapshots. Return the same object when
/// nothing changes.
extension RetouchStackEdits on RetouchStack {
  /// Replaces the retouch stroke [id].
  RetouchStack replaceStroke(NodeId id, RetouchItem replacement) {
    var changed = false;
    final next = [
      for (final l in layers)
        if (l.isPlaceholder)
          l
        else
          l.copyWith(
            strokes: <RetouchItem>[
              for (final s in l.strokes)
                if (s.id == id) _mark(() => changed = true, replacement) else s,
            ],
          ),
    ];
    if (!changed) return this;
    return RetouchStack(layers: next, extras: extras);
  }

  /// Removes the retouch strokes that match [test]. Unknown strokes and emptied layers stay.
  RetouchStack removeStrokesWhere(bool Function(RetouchStroke s) test) {
    var changed = false;
    final next = [
      for (final l in layers)
        if (l.isPlaceholder)
          l
        else
          (() {
            final kept = <RetouchItem>[
              for (final s in l.strokes)
                if (s is! RetouchStroke || !test(s)) s,
            ];
            if (kept.length == l.strokes.length) return l;
            changed = true;
            return l.copyWith(strokes: kept);
          })(),
    ];
    if (!changed) return this;
    return RetouchStack(layers: next, extras: extras);
  }

  /// All readable retouch strokes in order. Placeholder layers are skipped.
  Iterable<RetouchStroke> get readableStrokes sync* {
    for (final l in layers) {
      if (l.isPlaceholder) continue;
      for (final s in l.strokes) {
        if (s is RetouchStroke) yield s;
      }
    }
  }
}

extension LocalAdjustmentEdits on LocalAdjustment {
  int indexOfComponent(NodeId id) => components.indexWhere((c) => c.id == id);

  MaskComponent? componentById(NodeId id) {
    final i = indexOfComponent(id);
    return i < 0 ? null : components[i];
  }

  LocalAdjustment addComponent(MaskComponent c) =>
      copyWith(components: [...components, c]);

  /// Updates the component [id]. Returns this object when it is missing or unknown.
  LocalAdjustment updateComponent(
    NodeId id,
    MaskComponent Function(MaskComponent c) f,
  ) {
    final i = indexOfComponent(id);
    if (i < 0 || components[i] is UnknownComponent) return this;
    final next = f(components[i]);
    if (identical(next, components[i])) return this;
    return copyWith(
      components: [...components.sublist(0, i), next, ...components.sublist(i + 1)],
    );
  }

  LocalAdjustment removeComponent(NodeId id) =>
      copyWith(components: [for (final c in components) if (c.id != id) c]);

  /// Values of a parameter effect, null for other effects.
  LocalParamValues? get paramValues => switch (effect) {
    ParamsEffect(:final params) => params,
    _ => null,
  };

  /// Sets one local parameter of a parameter effect. A neutral value is removed from the sparse
  /// map.
  LocalAdjustment withParam(String key, double value, {double neutral = 0}) {
    final e = effect;
    if (e is! ParamsEffect) return this;
    final values = {...e.params.values};
    if (value == neutral) {
      values.remove(key);
    } else {
      values[key] = value;
    }
    return copyWith(
      effect: ParamsEffect(
        LocalParamValues(values, extras: e.params.extras),
        extras: e.extras,
      ),
    );
  }
}

/// Edits of single strokes in a brush component. Return the same object when nothing changes.
extension BrushComponentEdits on BrushComponent {
  Stroke? strokeById(NodeId id) {
    for (final s in strokes) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Replaces the stroke [id]. The other strokes stay the same objects.
  BrushComponent replaceStroke(NodeId id, Stroke replacement) {
    final i = strokes.indexWhere((s) => s.id == id);
    if (i < 0 || identical(strokes[i], replacement)) return this;
    return copyWith(strokes: [...strokes.sublist(0, i), replacement, ...strokes.sublist(i + 1)]);
  }

  /// Removes the stroke [id]. The component stays even without strokes.
  BrushComponent removeStroke(NodeId id) {
    final i = strokes.indexWhere((s) => s.id == id);
    if (i < 0) return this;
    return copyWith(strokes: [...strokes.sublist(0, i), ...strokes.sublist(i + 1)]);
  }
}

/// Changes the mode, switch and opacity of any component type. Unknown components are returned
/// unchanged.
extension MaskComponentHeader on MaskComponent {
  MaskComponent withHeader({MaskOp? op, bool? enabled, double? opacity}) =>
      switch (this) {
        final BrushComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final LinearGradientComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final RadialGradientComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final RasterComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final LuminanceRangeComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final ColorRangeComponent c => c.copyWith(op: op, enabled: enabled, opacity: opacity),
        final UnknownComponent c => c,
      };
}
