import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/document/document.dart';
import '../../core/models/adjustment_params.dart';
import '../../core/models/v1_document_interop.dart';
import '../../persistence/codec_v2/sidecar_v2.dart';
import '../../persistence/migrations/v1_locals.dart';
import '../../services/image/source_probe.dart';
import '../../utils/debouncer.dart';
import '../../utils/monotonic.dart';
import '../providers.dart';

export 'edit_labels.dart';

/// A history entry. The undo stack and the history panel use the same list.
@immutable
class DocHistoryEntry {
  /// Unique within the run, key of the history thumbnail.
  final int id;
  final EditDocument doc;

  /// What changed, as translation keys ([describeChange]). Empty for the version at opening.
  final List<String> labelKeys;
  final DateTime time;

  const DocHistoryEntry({
    required this.id,
    required this.doc,
    required this.labelKeys,
    required this.time,
  });
}

/// Document, transaction and history of the current photo.
@immutable
class DocumentState {
  /// The current photo (`activeShotPathProvider`), null without one.
  final String? path;

  /// The current document, or its preview during a transaction. Null while the grid of the source
  /// is unknown: a photo without sidecar before it is decoded.
  final EditDocument? doc;

  /// Whether a transaction is open (slider pressed, handle dragged).
  final bool inTransaction;

  /// History. Entry 0 is the version at opening. Undo and redo move between entries without adding
  /// any.
  final List<DocHistoryEntry> history;
  final int index;

  /// The canonical size in the sidecar does not match this photo: view only, no edits, no sidecar
  /// writes.
  final bool readOnly;

  const DocumentState({
    this.path,
    this.doc,
    this.inTransaction = false,
    this.history = const [],
    this.index = 0,
    this.readOnly = false,
  });

  bool get canUndo => !readOnly && index > 0;
  bool get canRedo => !readOnly && index < history.length - 1;

  DocumentState copyWith({
    EditDocument? doc,
    bool? inTransaction,
    List<DocHistoryEntry>? history,
    int? index,
    bool? readOnly,
  }) => DocumentState(
    path: path,
    doc: doc ?? this.doc,
    inTransaction: inTransaction ?? this.inTransaction,
    history: history ?? this.history,
    index: index ?? this.index,
    readOnly: readOnly ?? this.readOnly,
  );
}

/// The document of the current photo with its transactions and history.
///
/// - Commits are explicit: [begin], [preview], [commit], [cancel]; [apply] for discrete changes.
///   Sliders use [edit], which previews while dragging (`isUserDraggingSliderProvider`) and commits
///   on release.
/// - A drag belongs to one photo and one transaction. When the document is replaced during a drag
///   (switching photos, undo, reloading), [edit] drops the rest. Controls with a transaction of
///   their own (curves) write through [previewIn] and [commitIn] with the id from [begin], which do
///   nothing once that transaction is gone.
/// - A commit raises the revision, adds a history entry, writes back to the photo
///   (`ShotsNotifier.commitDocument`, which also updates photos in sync mode) and schedules the
///   sidecar. Previews only render.
/// - History lives in memory. It survives switching photos when "Keep edit history" is on, and
///   always for photos changed by a batch sync ([recordSynced]).
class DocumentNotifier extends Notifier<DocumentState> {
  static const maxHistory = 100;

  EditDocument? _txBase;
  List<String>? _txLabels;

  /// Id of the last transaction.
  int _txId = 0;

  /// The document was replaced during a drag, so the rest of the drag is dropped. The next one
  /// starts fresh.
  bool _dragVoided = false;
  int _entryCounter = 0;
  final _saved = <String, (List<DocHistoryEntry>, int)>{};

  /// Photos changed by a batch sync. They keep their history even without "Keep edit history", or
  /// the sync could not be undone.
  final _keptAfterSync = <String>{};

  bool _keepsHistory(String path) => ref.read(preserveHistoryProvider) || _keptAfterSync.contains(path);

  @override
  DocumentState build() {
    ref.listen<String?>(activeShotPathProvider, (prev, next) {
      if (prev != next) _switchTo(prev, next);
    });
    ref.listen<SourceInfo?>(activeSourceInfoProvider, (prev, next) {
      if (next != null) _onSourceKnown(next);
    });
    ref.listen<bool>(isUserDraggingSliderProvider, (prev, next) {
      final released = prev == true && !next;
      if (released) commit();
      _dragVoided = false;
      if (released) joinGroup();
    });
    // Sync mode has started. The tether session changes with every photo, so listen only to whether
    // there is one.
    ref.listen<bool>(tetherSessionNotifierProvider.select((s) => s != null), (_, _) => joinGroup());
    ref.listen<bool>(preserveParamsProvider, (_, _) => joinGroup());
    return _stateFor(ref.read(activeShotPathProvider), building: true);
  }

  // ---- Switching photos ----

  /// [building]: called from [build], where other providers must not change, so synced edits are
  /// not taken on.
  DocumentState _stateFor(String? path, {bool building = false}) {
    if (path == null) return const DocumentState();
    final doc = _docFor(path, building: building);
    final saved = _keepsHistory(path) ? _saved[path] : null;
    if (saved != null && doc != null && identical(saved.$1[saved.$2].doc, doc)) {
      return DocumentState(
        path: path,
        doc: doc,
        history: saved.$1,
        index: saved.$2,
        readOnly: _readOnlyFor(path, doc),
      );
    }
    return DocumentState(
      path: path,
      doc: doc,
      history: doc == null ? const [] : [_entry(doc, const [])],
      readOnly: doc != null && _readOnlyFor(path, doc),
    );
  }

  EditDocument? _docFor(String path, {required bool building}) {
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    final doc = shot?.document;
    if (doc != null) return doc;
    final src = ref.read(activeSourceInfoProvider);
    return src == null ? null : _firstDocFor(path, src, building: building);
  }

  /// First document of [path], once its grid is known: the edits that sync mode has for it
  /// ([ShotsNotifier.syncOnSourceKnown]), otherwise the untouched document.
  EditDocument _firstDocFor(String path, SourceInfo source, {bool building = false}) {
    SourceProbe.remember(path, source);
    final synced = building ? null : ref.read(shotsNotifierProvider.notifier).syncOnSourceKnown(path);
    return synced ?? EditDocument.original(source);
  }

  void _switchTo(String? prev, String? next) {
    _voidDrag();
    commit();
    if (prev != null && state.history.isNotEmpty) {
      if (_keepsHistory(prev)) {
        _saved[prev] = (state.history, state.index);
      } else {
        _saved.remove(prev);
      }
    }
    // activeSourceInfoProvider waits for the same notification and still has the grid of the
    // previous photo: recompute it first.
    ref.invalidate(activeSourceInfoProvider);
    if (next != null) ref.read(shotsNotifierProvider.notifier).joinGroup(next);
    state = _stateFor(next);
  }

  /// Sync mode: when the current photo has no edits and its group does
  /// ([ShotsNotifier.canJoinGroup]), takes them on and starts the history from there.
  ///
  /// Not during a drag: its next event would write the settings from before, and the release would
  /// pass them on to the group. Called again when the transaction or the drag ends.
  void joinGroup() {
    final path = state.path;
    if (path == null || state.inTransaction || ref.read(isUserDraggingSliderProvider)) return;
    if (ref.read(shotsNotifierProvider.notifier).joinGroup(path)) state = _stateFor(path);
  }

  /// The current photo is decoded: creates its document if there is none ([_firstDocFor]). Not an
  /// edit.
  void _onSourceKnown(SourceInfo source) {
    final path = state.path;
    // In the middle of a switch (notified by a recompute in [_switchTo]): the grid is that of the
    // new photo, which [_stateFor] handles.
    if (path == null || path != ref.read(activeShotPathProvider)) return;
    if (state.doc == null) {
      final doc = _firstDocFor(path, source);
      state = DocumentState(
        path: path,
        doc: doc,
        history: [_entry(doc, const [])],
      );
    } else {
      SourceProbe.remember(path, source);
      _refreshReadOnly();
    }
  }

  bool _readOnlyFor(String path, EditDocument doc) {
    final status = ref.read(sidecarSyncProvider.notifier).statusOf(path);
    if (status is SidecarLoaded && status.sourceMismatch) return true;
    final src = ref.read(activeSourceInfoProvider);
    return src != null && !doc.source.sameGrid(src);
  }

  /// Called by `SidecarSyncNotifier` when the state of a sidecar changes. It reads this provider,
  /// so this one cannot listen to it.
  void refreshReadOnly() => _refreshReadOnly();

  void _refreshReadOnly() {
    final path = state.path, doc = state.doc;
    if (path == null || doc == null) return;
    final ro = _readOnlyFor(path, doc);
    if (ro != state.readOnly) state = state.copyWith(readOnly: ro);
  }

  // ---- Editing ----

  /// Whether there is a document and it is not read-only.
  bool get canEdit => state.doc != null && !state.readOnly;

  /// Starts a transaction (slider or pointer down, start of a drag) after committing an open one.
  /// Returns its id, or null when editing is not possible.
  int? begin({List<String>? labelKeys}) {
    if (!canEdit) return null;
    if (state.inTransaction) commit();
    _txBase = state.doc;
    _txLabels = labelKeys;
    state = state.copyWith(inTransaction: true);
    return ++_txId;
  }

  bool _isOpen(int id) => state.inTransaction && _txId == id;

  /// [preview] within transaction [id]. Returns whether that transaction is still open, not whether
  /// anything changed. When it is not, does nothing.
  bool previewIn(int id, EditDocument Function(EditDocument doc) f) {
    if (!_isOpen(id)) return false;
    preview(f);
    return true;
  }

  /// Commits transaction [id], does nothing when another or none is open.
  void commitIn(int id) {
    if (_isOpen(id)) commit();
  }

  /// The document is about to be replaced: drop the rest of a running drag.
  void _voidDrag() {
    if (ref.read(isUserDraggingSliderProvider)) _dragVoided = true;
  }

  /// Intermediate state of a transaction: rendered, but neither in the history nor saved. Does
  /// nothing without one.
  void preview(EditDocument Function(EditDocument doc) f) {
    final base = _txBase;
    final cur = state.doc;
    if (!state.inTransaction || base == null || cur == null) return;
    final next = f(cur);
    if (identical(next, cur)) return;
    // Previews already carry the revision of the commit: the committed document is the same object
    // as the last preview and is not rendered again.
    state = state.copyWith(doc: next.copyWith(revision: base.revision + 1));
  }

  /// Ends the transaction. When something changed, raises the revision, adds a history entry,
  /// writes back and schedules saving.
  ///
  /// If sync mode started meanwhile and this photo should take on the edits of its group, the
  /// change is dropped: it was made on an unedited document and would spread to the group.
  void commit() {
    if (!state.inTransaction) return;
    final path = state.path;
    if (path != null && ref.read(shotsNotifierProvider.notifier).canJoinGroup(path)) return cancel();
    final base = _txBase;
    final labels = _txLabels;
    _txBase = null;
    _txLabels = null;
    final cur = state.doc;
    // Dragged back to the original value.
    if (base == null || cur == null || base.sameContent(cur)) {
      state = state.copyWith(doc: base, inTransaction: false);
      return;
    }
    _record(cur, labels ?? describeChange(base, cur), save: true);
  }

  /// Commits transaction [id] of a control unmounted during a drag. Without this, nobody would call
  /// [commitIn], and the change would reach neither the history nor the sidecar.
  ///
  /// Call it from dispose with a notifier fetched before, because `ref.read` is not allowed there.
  /// The commit runs in a microtask: providers must not change while the widget tree is locked.
  void commitAfterUnmount(int id) => scheduleMicrotask(() {
    if (ref.mounted) commitIn(id);
  });

  /// Returns to the state before the transaction (Esc).
  void cancel() {
    if (!state.inTransaction) return;
    _dropTransaction();
    joinGroup();
  }

  void _dropTransaction() {
    if (!state.inTransaction) return;
    final base = _txBase;
    _txBase = null;
    _txLabels = null;
    state = state.copyWith(doc: base, inTransaction: false);
  }

  /// A discrete change: begin, preview and commit in one.
  void apply(
    EditDocument Function(EditDocument doc) f, {
    List<String>? labelKeys,
  }) {
    if (!canEdit) return;
    begin(labelKeys: labelKeys);
    preview(f);
    commit();
  }

  /// [apply] after a wait (dialog, file picker, loading a LUT). [path] is the photo from before the
  /// wait; when it is no longer current, writes nothing and returns false.
  bool applyTo(
    String? path,
    EditDocument Function(EditDocument doc) f, {
    List<String>? labelKeys,
  }) {
    if (state.path != path) return false;
    apply(f, labelKeys: labelKeys);
    return true;
  }

  /// A change by a slider: previewed while dragging (`isUserDraggingSliderProvider`) and committed
  /// on release, the same as [apply] otherwise. Drops the rest of a drag when the document was
  /// replaced meanwhile.
  void edit(
    EditDocument Function(EditDocument doc) f, {
    List<String>? labelKeys,
  }) {
    if (!canEdit) return;
    if (state.inTransaction) {
      preview(f);
    } else if (ref.read(isUserDraggingSliderProvider)) {
      if (_dragVoided) return;
      begin(labelKeys: labelKeys);
      preview(f);
    } else {
      apply(f, labelKeys: labelKeys);
    }
  }

  /// For sources that still produce v1 global parameters: presets, XMP import, AI suggestions.
  ///
  /// Runs [f] on the v1 view of the document and writes the global part back, leaving local
  /// adjustments and retouching alone. New v1 local adjustments from [f] (normalized output
  /// coordinates) are converted to canonical space and appended.
  void applyV1Global(
    AdjustmentParams Function(AdjustmentParams g) f, {
    List<String>? labelKeys,
  }) {
    apply((d) {
      final g = f(d.v1Global);
      final next = d.withV1Global(g);
      if (g.locals.isEmpty) return next;
      return next.copyWith(
        locals: [...next.locals, ...convertV1Locals(d, g.locals)],
      );
    }, labelKeys: labelKeys);
  }

  /// Takes on a reloaded sidecar as an undoable edit. [doc] is null when there is no file, which
  /// means the untouched photo.
  ///
  /// Does not write back, since the caller has already updated the photo. An open transaction is
  /// dropped, because committing it would restore the old document.
  ///
  /// When the loaded document has no edits and the group in sync mode does, takes on those
  /// ([ShotsNotifier.joinGroup]). If there were none before either, this adds no history entry:
  /// undoing it would spread "no edits" to the group.
  void applyLoaded(EditDocument? doc, {List<String> labelKeys = const ['sidecarReload']}) {
    _voidDrag();
    _dropTransaction();
    final path = state.path;
    if (path == null) return;
    final shots = ref.read(shotsNotifierProvider.notifier);
    if (SidecarV2.isDefaultDocument(doc) && shots.joinGroup(path)) {
      if (SidecarV2.isDefaultDocument(state.doc)) {
        state = _stateFor(path);
        return;
      }
      doc = shots.shotByPath(path)!.document;
    }
    final next = doc ?? _originalFor(path);
    if (next == null) {
      state = _stateFor(path);
      return;
    }
    final readOnly = _readOnlyFor(path, next);
    if (state.doc == null) {
      state = DocumentState(
        path: path,
        doc: next,
        history: [_entry(next, const [])],
        readOnly: readOnly,
      );
      return;
    }
    _record(next, labelKeys, save: false, writeShot: false);
    if (readOnly != state.readOnly) state = state.copyWith(readOnly: readOnly);
  }

  /// Records that a batch sync replaced [before] of [path] by [after], as an undoable edit even
  /// without "Keep edit history".
  ///
  /// The revision of [after] is one higher, and the caller has put the same object into the list.
  /// Continues the kept history when it stands at [before], otherwise starts one with these two
  /// entries.
  void recordSynced(String path, EditDocument before, EditDocument after) {
    const labels = ['sync'];
    _keptAfterSync.add(path);
    if (path == state.path && state.doc != null) {
      applyLoaded(after, labelKeys: labels);
      return;
    }
    final saved = _saved[path];
    final history = _appended(
      saved != null && identical(saved.$1[saved.$2].doc, before)
          ? saved.$1.take(saved.$2 + 1)
          : [_entry(before, const [])],
      _entry(after, labels),
    );
    _saved[path] = (history, history.length - 1);
    // Switched to this photo before it was decoded: there was no document on screen, now there is.
    if (path == state.path) state = _stateFor(path);
  }

  /// Rewrites the document outside the history: writes back the source of a spot heal, or removes a
  /// stroke for which none was found. Both belong to the edit that added the stroke.
  ///
  /// Applies [f] to the current document and to every history entry. [f] must return the same
  /// object when nothing changes.
  /// - Changed entries get a new id, because thumbnails are keyed by it. Labels, times and
  ///   revisions stay.
  /// - An entry that now equals the one before it is removed: [f] has undone all it did. Later
  ///   entries stay, and when it was the current one, the entry before it becomes current.
  /// - When the current document changes, it is written back and saved.
  ///
  /// Changes nothing and returns false during a transaction, when read-only or without a document.
  /// The caller must then keep its result and retry when this state changes. Otherwise returns
  /// true, even if nothing changed. [moved] receives old id → new id of changed entries; a removed
  /// one maps to the entry before it.
  bool rewriteHistory(EditDocument Function(EditDocument doc) f, {Map<int, int>? moved}) {
    final path = state.path, cur = state.doc;
    if (path == null || cur == null || state.readOnly || state.inTransaction) return false;
    final old = state.history;
    final next = <DocHistoryEntry>[];
    var index = state.index;
    var changed = false;
    for (var i = 0; i < old.length; i++) {
      final e = old[i];
      final d = f(e.doc);
      if (identical(d, e.doc)) {
        next.add(e);
      } else {
        changed = true;
        // All this entry did is undone: remove it, and move to the previous one when it was
        // current.
        if (next.isEmpty || !next.last.doc.sameContent(d)) {
          next.add(DocHistoryEntry(id: _entryCounter++, doc: d, labelKeys: e.labelKeys, time: e.time));
        }
        moved?[e.id] = next.last.id;
      }
      if (i == state.index) index = next.length - 1;
    }
    if (!changed) return true;
    final doc = next[index].doc;
    state = state.copyWith(doc: doc, history: next, index: index);
    if (!identical(doc, cur)) _writeBack(path, doc, save: true, change: DocumentChange.amend);
    return true;
  }

  EditDocument? _originalFor(String path) {
    final src = ref.read(activeSourceInfoProvider) ?? SourceProbe.peek(path);
    return src == null ? null : EditDocument.original(src);
  }

  // ---- Undo and redo ----

  /// Commits an open transaction first, so that only this change is undone.
  void undo() {
    commit();
    jumpTo(state.index - 1);
  }

  void redo() {
    commit();
    jumpTo(state.index + 1);
  }

  /// Jumps to history entry [i]. Later entries stay until the next edit.
  void jumpTo(int i) {
    commit();
    final path = state.path;
    if (path == null || state.readOnly) return;
    if (i < 0 || i >= state.history.length || i == state.index) return;
    _voidDrag();
    final doc = state.history[i].doc;
    state = state.copyWith(doc: doc, index: i);
    _writeBack(path, doc, save: true, change: DocumentChange.history);
  }

  /// Clears the history except for the current version.
  void clearHistory() {
    commit();
    final doc = state.doc;
    if (doc == null) return;
    final path = state.path;
    if (path != null) {
      _saved.remove(path);
      _keptAfterSync.remove(path);
    }
    state = state.copyWith(history: [_entry(doc, const [])], index: 0);
  }

  // ---- Internal ----

  DocHistoryEntry _entry(EditDocument doc, List<String> labels) =>
      DocHistoryEntry(
        id: _entryCounter++,
        doc: doc,
        labelKeys: labels,
        time: DateTime.now(),
      );

  void _record(
    EditDocument doc,
    List<String> labels, {
    required bool save,
    bool writeShot = true,
  }) {
    final path = state.path;
    if (path == null) return;
    final prevRevision = state.history.isEmpty
        ? 0
        : state.history[state.index].doc.revision;
    final next = doc.revision == prevRevision + 1
        ? doc
        : doc.copyWith(revision: prevRevision + 1);
    final history = _appended(state.history.take(state.index + 1), _entry(next, labels));
    state = state.copyWith(
      doc: next,
      inTransaction: false,
      history: history,
      index: history.length - 1,
    );
    if (writeShot) _writeBack(path, next, save: save);
  }

  /// At most [maxHistory] entries: drops the oldest.
  static List<DocHistoryEntry> _appended(Iterable<DocHistoryEntry> history, DocHistoryEntry entry) {
    final next = [...history, entry];
    final drop = next.length - maxHistory;
    if (drop > 0) next.removeRange(0, drop);
    return next;
  }

  void _writeBack(
    String path,
    EditDocument doc, {
    required bool save,
    DocumentChange change = DocumentChange.edit,
  }) {
    ref.read(shotsNotifierProvider.notifier).commitDocument(path, doc, change: change);
    if (save) ref.read(sidecarSyncProvider.notifier).schedule(path);
  }
}

final documentProvider = NotifierProvider<DocumentNotifier, DocumentState>(
  DocumentNotifier.new,
);

/// Grid of the decoded current photo (canonical space). For RAW the canonical size and LibRaw flip
/// from the metadata, for standard images the decoded size.
///
/// Null when the image belongs to another photo or is not decoded yet. [DocumentNotifier] learns
/// only from here that the photo is decoded; tests override this instead of decoding.
final activeSourceInfoProvider = Provider<SourceInfo?>((ref) {
  final st = ref.watch(imageNotifierProvider).value;
  final path = ref.watch(activeShotPathProvider);
  if (st == null || st.path != path) return null;
  return decodedSourceInfo(st);
});

/// The source of a decoded photo. Records AHD, the decoder of exports, which has the same grid as
/// PPG in the preview.
SourceInfo decodedSourceInfo(DecodedImageState st) {
  final m = st.metadata;
  final info = RawFormats.isStandard(st.path)
      ? m?.standardSourceInfo()
      : m?.rawSourceInfo(
          librawVersion: SourceProbe.librawVersion(),
          demosaic: Demosaic.ahd,
        );
  return info ?? SourceInfo(st.width, st.height);
}

// ---- Compare with the original ----

class CompareBypassNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final compareBypassProvider = NotifierProvider<CompareBypassNotifier, bool>(
  CompareBypassNotifier.new,
);

/// The document the preview renders.
///
/// The untouched photo while comparing. For a geometry mismatch (read-only) the document scaled to
/// the decoded grid, which is saved only after "Remap proportionally".
final renderDocumentProvider = Provider<EditDocument?>((ref) {
  final doc = ref.watch(documentProvider.select((s) => s.doc));
  if (doc == null) return null;
  final src = ref.watch(activeSourceInfoProvider);
  final shown = src != null && !doc.source.sameGrid(src) ? doc.retarget(src) : doc;
  if (ref.watch(compareBypassProvider) ||
      ref.watch(compareViewModeProvider) == CompareViewMode.hold) {
    return EditDocument.original(shown.source);
  }
  return shown;
});

/// Throttled [renderDocumentProvider] for the render widgets: at most every 33 ms while a slider is
/// dragged, and the final value at once on release.
class _DebouncedDocumentNotifier extends Notifier<EditDocument?> {
  final _debouncer = Debouncer();

  /// Time of the last update during a drag, from the monotonic clock ([monotonicNow]); null =
  /// update at once.
  ///
  /// System time would not do: after it is set back, every update would be delayed by that amount.
  Duration? _lastEmit;
  bool _isDragging = false;

  static const _interval = Duration(milliseconds: 33);

  @override
  EditDocument? build() {
    ref.onDispose(_debouncer.dispose);
    ref.listen<bool>(isUserDraggingSliderProvider, (prev, next) {
      _isDragging = next;
      if (prev == true && !next) {
        _debouncer.cancel();
        _lastEmit = null;
        state = ref.read(renderDocumentProvider);
      }
    });
    ref.listen<EditDocument?>(renderDocumentProvider, (prev, next) {
      if (identical(prev, next)) return;
      if (!_isDragging) {
        _lastEmit = null;
        state = next;
        return;
      }
      final last = _lastEmit;
      final elapsed = last == null ? _interval : monotonicNow() - last;
      if (elapsed >= _interval) {
        _lastEmit = monotonicNow();
        state = next;
        return;
      }
      _debouncer.run(_interval - elapsed, () {
        _lastEmit = monotonicNow();
        state = ref.read(renderDocumentProvider);
      });
    });
    return ref.read(renderDocumentProvider);
  }
}

final debouncedDocumentProvider =
    NotifierProvider<_DebouncedDocumentNotifier, EditDocument?>(
      _DebouncedDocumentNotifier.new,
    );
