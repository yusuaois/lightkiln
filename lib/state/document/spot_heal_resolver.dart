import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/geometry/vec.dart';
import '../../core/registry/spot_heal_edits.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../providers.dart';

/// Something to tell the user, shown like `SidecarService.notices`.
enum EditNoticeKind {
  /// No suitable source for a spot heal. The stroke was removed from the document and the history.
  spotHealNoSource,

  /// The search failed after retries. The stroke stays in the document undrawn and is searched
  /// again when the photo is next opened.
  spotHealFailed,

  /// A new tethered photo does not match the filter. It is in the filmstrip but not shown.
  newShotHidden,

  /// A batch was exported without a problem while the user was in the app: [EditNotice.count]
  /// photos. [EditNotice.name] is the file name if it is only one.
  exportDone,

  /// A batch ended with some photos not exported ([EditNotice.count]).
  exportFailed,

  /// After a batch: [EditNotice.count] photos were exported without their selection data.
  /// [EditNotice.name] is the file name if it is only one.
  exportSelectionMissing,
}

/// A notice. Each is a new object, so two equal ones in a row both arrive.
class EditNotice {
  final EditNoticeKind kind;
  final int count;
  final String? name;
  EditNotice(this.kind, {this.count = 0, this.name});
}

class EditNotices {
  static final _controller = StreamController<EditNotice>.broadcast();

  static Stream<EditNotice> get stream => _controller.stream;

  static void add(EditNoticeKind kind, {int count = 0, String? name}) =>
      _controller.add(EditNotice(kind, count: count, name: name));
}

final editNoticesProvider = StreamProvider<EditNotice>((ref) => EditNotices.stream);

/// State of [SpotHealResolver].
@immutable
class SpotHealResolveState {
  /// The stroke being searched.
  final NodeId? searching;

  /// Strokes with a result that cannot be written yet (open transaction, read-only).
  final int waiting;

  const SpotHealResolveState({this.searching, this.waiting = 0});

  bool get idle => searching == null && waiting == 0;
}

/// Finds the sources of spot heals and writes them back.
///
/// Rendering skips a spot heal without source (`SpotHealData.pending`), so each needs one, or has
/// to be removed. This works on the current document, whichever way the stroke got there: just
/// painted, loaded from a sidecar saved before the search ended, or migrated.
///
/// - Search: the first stroke in order without source or result
///   (`DocRenderExecutor.searchSpotHeal`: renders only around the stroke, uses the render cache,
///   yields at checkpoints, scores in an isolate). One at a time, because each search builds on the
///   results before it.
/// - Write back: results are kept here until the document can change, and are then written with
///   `DocumentNotifier.rewriteHistory` to the stroke with that id in the document and in every
///   history entry. A result whose stroke is gone (undone, deleted) is dropped; after a redo it is
///   searched again.
/// - No suitable source: notifies once ([EditNoticeKind.spotHealNoSource]) and removes the stroke
///   from the document and from every history entry.
/// - Error (shaders not ready, texture too large, failed render): up to 3 tries half a second
///   apart, then notifies once ([EditNoticeKind.spotHealFailed]). The stroke stays undrawn and is
///   not tried again during this run.
/// - Switching photos cancels the search and drops unwritten results.
/// - History snapshots (`doc.snapshots`): a stroke has one result everywhere, so writing back and
///   removing also cover every snapshot in every history entry ([SpotHealEdits]). A stroke only in
///   a snapshot is searched in the content of that snapshot; one with a source elsewhere takes
///   that.
///
/// Exports do not depend on this: `Exporter` resolves pending strokes itself.
class SpotHealResolver extends Notifier<SpotHealResolveState> {
  static const _retryDelay = Duration(milliseconds: 500);
  static const _maxTries = 3;

  String? _path;

  /// Results not written yet, in the order found: the offset, or [_Found.none].
  final _results = <NodeId, _Found>{};

  /// Strokes given up for this run after errors.
  final _gaveUp = <NodeId>{};
  final _tries = <NodeId, int>{};
  NodeId? _searching;

  /// Raised when switching photos and on dispose, so that a running search knows it is stale.
  int _gen = 0;
  bool _pumpQueued = false;
  bool _disposed = false;
  Timer? _retry;

  DocRenderExecutor? _executor;
  ShaderRegistry? _executorShaders;

  /// Test hook: called after a search, before writing back.
  @visibleForTesting
  void Function(NodeId stroke, Vec2? offset)? debugOnSearched;

  /// Test hook: awaited before a search starts, to control when the result arrives.
  @visibleForTesting
  Future<void> Function(NodeId stroke)? debugBeforeSearch;

  @override
  SpotHealResolveState build() {
    ref.listen(documentProvider, (_, _) => _queuePump());
    ref.listen(previewSourceProvider, (_, _) => _queuePump());
    ref.listen(shaderRegistryProvider, (_, _) => _queuePump());
    ref.onDispose(() {
      _disposed = true;
      _gen++;
      _retry?.cancel();
    });
    _queuePump();
    return const SpotHealResolveState();
  }

  /// Document, source or shaders changed: look again in a microtask, since a listener must not
  /// change the document.
  void _queuePump() {
    if (_pumpQueued || _disposed) return;
    _pumpQueued = true;
    scheduleMicrotask(() {
      _pumpQueued = false;
      if (!_disposed) _pump();
    });
  }

  void _publish() {
    final next = SpotHealResolveState(searching: _searching, waiting: _results.length);
    if (next.searching != state.searching || next.waiting != state.waiting) state = next;
  }

  void _pump() {
    final st = ref.read(documentProvider);
    if (st.path != _path) {
      // Another photo: cancel the search and drop unwritten results. In that document the strokes
      // are still pending.
      _path = st.path;
      _gen++;
      _searching = null;
      _results.clear();
      _gaveUp.clear();
      _tries.clear();
      _retry?.cancel();
    }
    final current = st.doc;
    if (current == null) {
      _publish();
      return;
    }
    // The stroke has a source elsewhere (current retouch layer or another snapshot), which is its
    // result. Happens when a snapshot was taken before the source arrived, and in documents of
    // older versions.
    for (final id in current.pendingSpotHeals) {
      if (_results.containsKey(id)) continue;
      final known = current.spotHealOffsetOf(id);
      if (known != null) _results[id] = _Found(known);
    }
    if (_results.isNotEmpty && !st.readOnly && !st.inTransaction) _flush();
    _publish();
    if (_searching != null) return;
    // No search when read-only (grid mismatch): the result could not be written, and the document
    // is not on the grid of this photo.
    final now = ref.read(documentProvider);
    final doc = now.doc;
    if (doc == null || now.readOnly) return;
    final next = _firstUnresolved(doc);
    if (next == null) return;
    final source = ref.read(previewSourceProvider);
    final shaders = ref.read(shaderRegistryProvider).value;
    if (source == null || shaders == null) return;
    // When switching photos the document changes first and the image follows. Searching the old
    // image would write a wrong source. previewSourceProvider changes when the image arrives.
    if (ref.read(activeSourceInfoProvider) == null) return;
    if (!identical(_executorShaders, shaders)) {
      _executorShaders = shaders;
      _executor = DocRenderExecutor(shaders, cache: ref.read(renderCacheProvider));
    }
    unawaited(_search(next, _withKnown(doc), source, _gen));
  }

  /// The first stroke of [doc] with neither source nor result: first in the current retouch layer,
  /// then in snapshots ([SpotHealEdits.pendingSpotHeals]).
  NodeId? _firstUnresolved(EditDocument doc) {
    for (final id in doc.pendingSpotHeals) {
      if (_results.containsKey(id) || _gaveUp.contains(id)) continue;
      return id;
    }
    return null;
  }

  /// [doc] with all unwritten results filled in, in the layer and in snapshots: the next search
  /// builds on them.
  EditDocument _withKnown(EditDocument doc) {
    var out = doc;
    for (final e in _results.entries) {
      final o = e.value.offset;
      if (o != null) out = out.withSpotHealOffset(e.key, o);
    }
    return out;
  }

  Future<void> _search(NodeId id, EditDocument doc, ui.Image image, int gen) async {
    _searching = id;
    _publish();
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.preview);
    try {
      final before = debugBeforeSearch;
      if (before != null) await before(id);
      await ticket.turn();
      if (gen != _gen) return;
      // Search in the document for a stroke of the current retouch layer, otherwise in the content
      // of the snapshot that has it.
      final target = doc.spotHealSearchDocument(id) ?? doc;
      final offset = await _executor!.searchSpotHeal(
        target,
        id,
        CanonicalSource(image, doc.source),
        isCancelled: () => gen != _gen,
        pause: ticket.pause,
      );
      if (gen != _gen) return;
      debugOnSearched?.call(id, offset);
      _results[id] = _Found(offset);
    } on DocRenderCancelled {
      if (gen != _gen) return;
      // Still this photo, but its wide-range image has released its pixels (switched away and back
      // at once). Search when the new image arrives.
      _searching = null;
      _publish();
      if (!identical(ref.read(previewSourceProvider), image)) _queuePump();
      return;
    } catch (e, st) {
      if (gen != _gen) return;
      final n = (_tries[id] ?? 0) + 1;
      _tries[id] = n;
      debugPrint('[SpotHealResolver] search failed ($n/$_maxTries): $e\n$st');
      if (n >= _maxTries) {
        _gaveUp.add(id);
        EditNotices.add(EditNoticeKind.spotHealFailed);
        // The stroke will not be drawn, so remove its trace.
        ref.read(viewportRenderProvider.notifier).dropKeptTrace(id);
      } else {
        _retry?.cancel();
        _retry = Timer(_retryDelay, _queuePump);
        // Do not search others before the retry: later strokes build on this result.
        _searching = null;
        _publish();
        return;
      }
    } finally {
      ticket.end();
    }
    if (gen != _gen) return;
    _searching = null;
    _publish();
    _queuePump();
  }

  /// Rewrites the current document, all history entries and their snapshots with [f], and updates
  /// the source set in the history panel. Does nothing and returns false when editing is not
  /// possible.
  bool _rewrite(EditDocument Function(EditDocument d) f) {
    final moved = <int, int>{};
    if (!ref.read(documentProvider.notifier).rewriteHistory(f, moved: moved)) return false;
    ref.read(historyPanelProvider.notifier).followRewrite(f, moved);
    return true;
  }

  /// Writes results to the document in the order found. Stops at the first that cannot be written.
  void _flush() {
    for (final id in [..._results.keys]) {
      final found = _results[id]!;
      final st = ref.read(documentProvider);
      final doc = st.doc;
      if (doc == null) return;
      if (!doc.hasPendingSpotHeal(id)) {
        // The stroke is gone (undone, deleted, in no snapshot either) or already has a source: drop
        // the result.
        _results.remove(id);
        continue;
      }
      // One result everywhere: prefer a source the stroke got elsewhere meanwhile.
      final offset = doc.spotHealOffsetOf(id) ?? found.offset;
      final bool ok;
      if (offset != null) {
        ok = _rewrite((d) => d.withSpotHealOffset(id, offset));
      } else {
        final layer = _layerAddedWith(st.history, id);
        ok = _rewrite((d) => d.withoutPendingSpotHeal(id, layer: layer));
        if (ok) EditNotices.add(EditNoticeKind.spotHealNoSource);
      }
      if (!ok) return;
      _results.remove(id);
    }
  }

  /// The retouch layer that was added together with stroke [id], null when the layer existed
  /// before.
  ///
  /// Compares the first history entry containing the stroke with the one before it.
  static NodeId? _layerAddedWith(List<DocHistoryEntry> history, NodeId id) {
    NodeId? layerOf(EditDocument d) {
      for (final l in d.retouch.layers) {
        if (!l.isPlaceholder && l.strokes.any((s) => s.id == id)) return l.id;
      }
      return null;
    }

    for (var i = 0; i < history.length; i++) {
      final layer = layerOf(history[i].doc);
      if (layer == null) continue;
      if (i == 0) return null;
      final before = history[i - 1].doc;
      return before.retouch.layers.any((l) => l.id == layer) ? null : layer;
    }
    return null;
  }
}

class _Found {
  /// The offset, null when there is no suitable source.
  final Vec2? offset;
  const _Found(this.offset);
}

final spotHealResolverProvider = NotifierProvider<SpotHealResolver, SpotHealResolveState>(SpotHealResolver.new);
