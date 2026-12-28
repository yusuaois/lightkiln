import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/constants/raw_formats.dart';
import '../../core/document/document.dart';
import '../../core/models/sync_options.dart';
import '../../services/debug/file_facts.dart';
import '../../services/image/source_probe.dart';
import '../../core/models/tethered_shot.dart';
import '../../persistence/codec_v2/sidecar_v2.dart';
import '../../services/notifications/tether_notification_service.dart';
import '../../services/tether/tether_watcher.dart';
import '../providers.dart';
import '../stored_setting.dart';

// Tether session.
@immutable
class TetherSession {
  final TetherWatcher watcher;
  final String watchPath;
  final DateTime? lastShotAt;
  final bool suppressNotification;

  const TetherSession({
    required this.watcher,
    required this.watchPath,
    this.lastShotAt,
    this.suppressNotification = false,
  });

  TetherSession copyWith({DateTime? lastShotAt}) => TetherSession(
    watcher: watcher,
    watchPath: watchPath,
    lastShotAt: lastShotAt ?? this.lastShotAt,
    suppressNotification: suppressNotification,
  );
}

class TetherSessionNotifier extends Notifier<TetherSession?> {
  StreamSubscription<File>? _sub;

  /// Copy of the one in the state, which cannot be read in onDispose.
  TetherWatcher? _watcher;

  /// Starting, while [state] is still null. This takes seconds for a large folder; further starts
  /// are ignored, because only the last of two watchers could be stopped.
  bool _starting = false;

  @override
  TetherSession? build() {
    ref.onDispose(() async {
      final watcher = _watcher;
      _watcher = null;
      await _sub?.cancel();
      await watcher?.stop();
      watcher?.dispose();
    });
    return null;
  }

  Future<void> start(
    String watchPath, {
    bool suppressNotification = false,
  }) async {
    if (state != null || _starting) return;
    final watcher = TetherWatcher(watchPath);
    _starting = true;
    try {
      await watcher.start();
    } finally {
      _starting = false;
    }

    _sub = watcher.onShot.listen((file) {
      ref.read(shotsNotifierProvider.notifier).onNewShot(file);
      final cur = state;
      if (cur != null) state = cur.copyWith(lastShotAt: DateTime.now());
    });

    _watcher = watcher;
    state = TetherSession(
      watcher: watcher,
      watchPath: watchPath,
      suppressNotification: suppressNotification,
    );

    if (!suppressNotification) {
      TetherNotificationService.instance.showWatcherOngoing(
        watchPath: watchPath,
      );
    }
  }

  Future<void> stop() async {
    final session = state;
    if (session != null) debugPrint('[Tether] no longer watching the folder');
    await _sub?.cancel();
    _sub = null;
    _watcher = null;
    state = null;
    session?.watcher.dispose();

    if (session != null && !session.suppressNotification) {
      TetherNotificationService.instance.dismissWatcherOngoing();
    }
  }

  // For synchronous callers; Riverpod cleans up through ref.onDispose.
  void dispose() {
    _sub?.cancel();
    _sub = null;
  }
}

final tetherSessionNotifierProvider =
    NotifierProvider<TetherSessionNotifier, TetherSession?>(
      TetherSessionNotifier.new,
    );

/// How a document changed, which decides whether sync mode passes it on
/// ([ShotsNotifier.commitDocument]).
enum DocumentChange {
  /// A new edit.
  edit,

  /// A rewrite outside the history: the source of a spot heal is written back.
  amend,

  /// Undo, redo or a click in the history.
  history,
}

// The photos.
class ShotsNotifier extends Notifier<List<TetheredShot>> {
  bool _isDisposed = false;

  // Path → shot, updated with every change of the state.
  final Map<String, TetheredShot> _byPath = {};

  /// Paths being read and not in the list yet, shared by [addFiles] and [onNewShot]: each path is
  /// read and listed once.
  final _reading = <String>{};

  /// Photos whose document came from sync mode and was not edited since, so they follow further
  /// changes. In memory only.
  final _following = <String>{};

  /// Photos of unknown size that did not get the last change in sync mode yet, and the document for
  /// them: the current edits of the group.
  final _awaitingSource = <String>{};
  EditDocument? _syncing;

  /// The photo that [_syncing] came from. It may have edits of its own.
  String? _leader;

  /// Photos set back to no edits in sync mode (undo, reset, batch sync): they neither follow nor
  /// take on the edits of the group.
  final _undone = <String>{};

  /// The pending selection of a photo that arrived while the hand was on the screen.
  Object? _waitingSelect;

  /// The filter for which "new photo does not match" was last reported.
  (int, FlagFilter)? _toldHidden;

  /// Save delay for following photos, counted from the last change, so that continuous editing does
  /// not write hundreds of files on each release.
  static const followerSaveDelay = Duration(seconds: 3);

  /// The shot at [path], null when missing.
  TetheredShot? shotByPath(String path) => _byPath[path];

  /// Path → shot.
  Map<String, TetheredShot> get pathMap => Map.unmodifiable(_byPath);

  void _rebuildCache(List<TetheredShot> list) {
    _byPath.clear();
    for (final s in list) {
      _byPath[s.path] = s;
    }
  }

  @override
  List<TetheredShot> build() {
    _isDisposed = false;
    _byPath.clear();
    _reading.clear();
    _forgetGroup();
    ref.onDispose(() {
      _isDisposed = true;
      for (final s in _byPath.values) {
        try {
          s.disposeThumbnail();
        } catch (_) {}
      }
      _byPath.clear();
    });
    return const [];
  }

  void _setState(List<TetheredShot> next) {
    _rebuildCache(next);
    state = next;
  }

  List<TetheredShot> _replaceOne(List<TetheredShot> list, TetheredShot shot) {
    final result = List<TetheredShot>.of(list);
    for (int i = 0; i < result.length; i++) {
      if (result[i].path == shot.path) {
        result[i] = shot;
        break;
      }
    }
    return result;
  }

  /// Selects a photo of the list. Others cannot be selected: their saved edits are not read yet and
  /// would be overwritten by the next edit.
  void _select(String path) {
    ref.read(activeShotPathProvider.notifier).set(path);
    ref.read(activeFilePathProvider.notifier).set(path);
  }

  /// Switches to a new tethered photo that is in the list, and returns whether it did.
  ///
  /// Stays, without switching later, while the crop editor is open or when the photo does not pass
  /// the filter. Waits while the hand is on the screen.
  Future<bool> _showNewShot(String path) async {
    final active = ref.read(activeShotPathProvider);
    if (active == null || active == path) {
      _select(path);
      return true;
    }
    return _canShow(path) && await _selectWhenHandsOff(path, _canShow);
  }

  /// Whether the crop editor is closed and [path] is still in the list and passes the filter.
  /// Reports a photo hidden by the filter once per filter.
  bool _canShow(String path) {
    final shot = _byPath[path];
    if (shot == null || ref.read(cropEditModeProvider)) return false;
    final filter = ref.read(shotFilterProvider);
    if (filter.matches(shot)) return true;
    final told = (filter.minRating, filter.flag);
    if (_toldHidden != told) {
      _toldHidden = told;
      EditNotices.add(EditNoticeKind.newShotHidden);
    }
    return false;
  }

  /// After an import by the user: selects the first visible one of [paths], or clears the filter
  /// and selects the first when none is visible. Does nothing when none is in the list yet. Waits
  /// while the hand is on the screen.
  void _selectImported(List<String> paths) {
    final listed = paths.where(_byPath.containsKey);
    if (listed.isEmpty) return;
    final filter = ref.read(shotFilterProvider);
    final shown = listed.where((path) => filter.matches(_byPath[path]!)).firstOrNull;
    if (shown == null) ref.read(shotFilterProvider.notifier).reset();
    final path = shown ?? listed.first;
    if (ref.read(activeShotPathProvider) == null) {
      _select(path);
    } else {
      unawaited(_selectWhenHandsOff(path, _byPath.containsKey));
    }
  }

  /// Selects [path] now, or when the hand has been away for a while if [allowed] still holds then.
  /// Returns whether it did.
  ///
  /// Only one selection waits, and a later one replaces it. Dropped when the current photo changes
  /// meanwhile.
  Future<bool> _selectWhenHandsOff(String path, bool Function(String path) allowed) async {
    final active = ref.read(activeShotPathProvider.notifier);
    final mine = _waitingSelect = Object();
    final switches = active.switches;
    final handsOff = ref.read(renderSchedulerProvider).handsOff();
    if (handsOff != null) {
      await handsOff;
      if (_isDisposed || !identical(mine, _waitingSelect) || active.switches != switches || !allowed(path)) return false;
    }
    _select(path);
    return true;
  }

  /// Decodes the thumbnail and adds it to the current entry in the list, which has the edits and
  /// rating made meanwhile.
  ///
  /// Releases it when the photo is gone or already has one. Returns whether the photo is still in
  /// the list.
  Future<bool> _loadThumbnail(String path) async {
    final loaded = await TetheredShot.loadThumbnail(path);
    final entry = _isDisposed ? null : _byPath[path];
    if (entry == null || entry.thumbnail != null) {
      loaded.thumbnail?.dispose();
      return entry != null;
    }
    _setState(_replaceOne(state, entry.copyWith(thumbnail: loaded.thumbnail, error: loaded.error)));
    return true;
  }

  /// Adds a new tethered photo to the list, unless it is there already, and switches to it
  /// ([_showNewShot]).
  Future<void> onNewShot(File file) async {
    final mode = ref.read(importModeProvider);
    final path = file.path;

    // Import mode and duplicates.
    void leftOut(String why) => debugPrint('[Tether] left out ${logName(path)}: $why');
    if (mode == ImportMode.rawOnly && !RawFormats.isRaw(path)) return leftOut('only RAW files are wanted');
    if (!RawFormats.isSupported(path)) return leftOut('not a supported photo');
    if (_byPath.containsKey(path)) {
      await _showNewShot(path);
      return;
    }

    final rawFirst = mode == ImportMode.rawPriority;
    if (rawFirst && _hasRawTwin(path)) return leftOut('its RAW file is listed');

    if (!_reading.add(path)) return; // being read, the earlier call adds it
    final Future<bool> shown;
    try {
      var shot = await _read(path);
      if (_isDisposed) return;
      // Sync mode: a new photo without edits takes on those of the group, converted to its grid, or
      // those of the current photo when none follows yet. Fetched only when it is added to the
      // list, since they may change during the wait.
      final src = ref.read(preserveParamsProvider) && _follows(shot) ? await SourceProbe.of(path) : null;
      if (_isDisposed) return;
      if (rawFirst && _hasRawTwin(path)) return leftOut('its RAW file is listed');
      final activePath = ref.read(activeShotPathProvider);
      // Remove standard images replaced by a RAW only now, or the current photo would be missing in
      // the list for a while.
      final replaced = rawFirst ? _standardTwins(path) : const <String>{};
      final replacesActive = replaced.contains(activePath);
      if (replacesActive) ref.read(documentProvider.notifier).commit();
      final group = _groupDocument;
      final source = group ?? (activePath == null ? null : _byPath[activePath]?.document);
      final inherits = src != null && !SidecarV2.isDefaultDocument(source);
      if (inherits) shot = shot.copyWith(document: _retargetTo(source!, src));
      // The RAW has the edits of the photo it replaces, so do not save them for a photo outside the
      // list. If that one was edited on its own and the RAW took on those of another, let it be
      // saved.
      if (inherits &&
          replacesActive &&
          (group == null || activePath == _leader || _following.contains(activePath))) {
        ref.read(sidecarSyncProvider.notifier).cancelPending(activePath!);
      }
      for (final twin in replaced) {
        _byPath[twin]!.disposeThumbnail();
        _unfollow(twin);
      }
      final listed = _byPath.containsKey(path);
      _setState([
        for (final s in state)
          if (!replaced.contains(s.path)) s,
        if (!listed) shot,
      ]);
      if (replaced.isNotEmpty) _deselectHidden();
      if (inherits && !listed) {
        if (group == null) _leader = replacesActive ? path : activePath;
        _syncing = source;
        _markSynced([path]);
      }
      if (replacesActive) {
        // It replaced the current photo, which is no longer in the list: switch at once.
        _select(path);
        shown = Future.value(true);
      } else {
        shown = _showNewShot(path);
      }
    } finally {
      _reading.remove(path);
    }

    final listed = await _loadThumbnail(path);
    final error = _byPath[path]?.error;
    debugPrint('[Tether] new photo ${logName(path)}${error == null ? '' : ', cannot read its thumbnail: $error'}');
    if (await shown && listed && !_isDisposed) {
      ref.read(aiAutoNotifierProvider.notifier).onNewShotArrived(path);
    }
  }

  /// Whether [path] is a standard image and, with "Prefer RAW", a RAW of the same name is in the
  /// list or being read.
  bool _hasRawTwin(String path) =>
      RawFormats.isStandard(path) &&
      _byPath.keys
          .followedBy(_reading)
          .any((other) => RawFormats.isRaw(other) && RawFormats.baseKey(other) == RawFormats.baseKey(path));

  /// With "Prefer RAW": standard images in the list that the RAW [path] replaces.
  Set<String> _standardTwins(String path) => {
    if (RawFormats.isRaw(path))
      for (final other in _byPath.keys)
        if (RawFormats.isStandard(other) && RawFormats.baseKey(other) == RawFormats.baseKey(path)) other,
  };

  /// The entry of a new photo with its saved edits.
  Future<TetheredShot> _read(String path) async {
    final shot = TetheredShot(
      path: path,
      filename: p.basename(path),
      detectedAt: DateTime.now(),
    );
    final data = await ref.read(sidecarSyncProvider.notifier).load(path);
    if (data == null) return shot;
    return shot.copyWith(document: data.document, rating: data.rating, flag: data.flag);
  }

  /// Imports photos. Skips those in the list or being read.
  ///
  /// With nothing new, selects the first of the given ones that is in the list, or none: the
  /// earlier call selects its own. [anyMode] ignores the import mode, for merged photos. [develop]
  /// is the start for new photos without a sidecar, saved at once.
  Future<void> addFiles(List<String> paths, {bool anyMode = false, DevelopParams? develop}) async {
    final given = paths.length;
    if (!anyMode) paths = filterByImportMode(paths, ref.read(importModeProvider));
    final fresh = [
      for (final path in paths)
        if (!_byPath.containsKey(path) && _reading.add(path)) path,
    ];
    debugPrint(
      '[Import] $given files: ${fresh.length} new, ${paths.length - fresh.length} listed already, '
      '${given - paths.length} left out by ${ref.read(importModeProvider).name}',
    );
    if (paths.isEmpty) return;
    if (fresh.isEmpty) {
      _selectImported(paths);
      return;
    }

    try {
      final newShots = <TetheredShot>[];
      final developed = <String>[];
      for (final path in fresh) {
        var shot = await _read(path);
        if (_isDisposed) return;
        if (develop != null && shot.document == null && ref.read(sidecarSyncProvider.notifier).acceptsEdits(path)) {
          final source = await SourceProbe.of(path);
          if (_isDisposed) return;
          if (source != null) {
            shot = shot.copyWith(document: EditDocument(source: source, develop: develop));
            developed.add(path);
          }
        }
        newShots.add(shot);
      }
      _setState([
        ...state,
        for (final shot in newShots)
          if (!_byPath.containsKey(shot.path)) shot,
      ]);
      developed.forEach(ref.read(sidecarSyncProvider.notifier).saveNow);
      _selectImported(fresh);
    } finally {
      _reading.removeAll(fresh);
    }

    final watch = Stopwatch()..start();
    for (final path in fresh) {
      await _loadThumbnail(path);
      if (_isDisposed) return;
    }
    final failed = [
      for (final path in fresh)
        if (_byPath[path]?.error case final error?) '${logName(path)} $error',
    ];
    debugPrint(
      '[Import] thumbnails read, ${watch.elapsedMilliseconds} ms'
      '${failed.isEmpty ? '' : ', ${failed.length} failed: ${failed.take(3).join(', ')}'}',
    );
  }

  /// Syncs settings to the selected photos and saves them at once.
  ///
  /// Global settings merge by group, and local adjustments are converted to the grid of each photo.
  /// A photo without document is probed first. Those that cannot be probed or saved
  /// ([SidecarSyncNotifier.acceptsEdits]) are skipped and named in the result. All can be undone
  /// ([DocumentNotifier.recordSynced]).
  ///
  /// A photo that would not change is left alone but counted. The source is often among them, and
  /// counting it as edited would stop its followers in sync mode.
  Future<SyncReport> syncToPaths(
    Set<String> paths,
    EditDocument src,
    Set<SyncItem> items,
  ) async {
    final probed = <String, SourceInfo?>{};
    for (final path in paths) {
      final shot = _byPath[path];
      if (shot != null && shot.document == null) probed[path] = await SourceProbe.of(path);
    }
    if (_isDisposed) return const SyncReport();

    // Read the documents only when all sizes are known, and do not wait after that, since they may
    // change.
    final docs = ref.read(documentProvider.notifier);
    final active = ref.read(activeShotPathProvider);
    if (paths.contains(active)) docs.commit();
    final sidecar = ref.read(sidecarSyncProvider.notifier);
    final before = <String, EditDocument>{}, merged = <String, EditDocument>{};
    final skipped = <String>[];
    var aspectDiffers = 0, unchanged = 0;
    for (final path in paths) {
      final shot = _byPath[path];
      if (shot == null) continue;
      final info = probed[path];
      // For the current photo use the document on screen: after a reload its revision differs from
      // the one in the list.
      final target =
          (path == active ? ref.read(documentProvider).doc : null) ??
          shot.document ??
          (info == null ? null : EditDocument.original(info));
      if (target == null || !sidecar.acceptsEdits(path)) {
        skipped.add(path);
        continue;
      }
      if (items.contains(SyncItem.locals) &&
          !_sameAspect(src.source, target.source)) {
        aspectDiffers++;
      }
      final next = mergeDocument(target, src, items);
      if (target.sameContent(next)) {
        unchanged++;
        continue;
      }
      before[path] = target;
      merged[path] = next.copyWith(revision: target.revision + 1);
    }
    final updated = [
      for (final s in state)
        if (merged.containsKey(s.path)) s.copyWith(document: merged[s.path]) else s,
    ];
    _setState(updated);
    for (final MapEntry(key: path, value: doc) in merged.entries) {
      _unfollow(path);
      // Otherwise it would take on the edits of the group when opened again, and undo could not get
      // back to before the sync.
      if (_syncModeOn && SidecarV2.isDefaultDocument(doc)) _undone.add(path);
    }
    for (final MapEntry(key: path, value: doc) in merged.entries) {
      sidecar.saveNow(path);
      docs.recordSynced(path, before[path]!, doc);
    }
    return SyncReport(synced: merged.length + unchanged, skipped: skipped, aspectDiffers: aspectDiffers);
  }

  static bool _sameAspect(SourceInfo a, SourceInfo b) =>
      (a.width * b.height - b.width * a.height).abs() <=
      (a.width * b.height) * 1e-3;

  static EditDocument _retargetTo(EditDocument doc, SourceInfo src) =>
      doc.source == src ? doc : doc.retarget(src);

  /// Replaces the content by that of the sidecar on reload, without writing back. [document] is
  /// null when there is no file.
  void applySidecar(
    String shotPath,
    EditDocument? document,
    int rating,
    ShotFlag flag,
  ) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    _unfollow(shotPath);
    _undone.remove(shotPath);
    _setState(
      _replaceOne(
        state,
        entry.copyWith(
          document: document,
          clearDocument: document == null,
          rating: rating,
          flag: flag,
        ),
      ),
    );
    _deselectHidden();
  }

  /// Called by [DocumentNotifier] after a commit; it also saves [shotPath] itself.
  ///
  /// In sync mode of a tether session the photos that follow ([_follows]) get the document too,
  /// converted to their grids, and are saved. Photos of unknown size are probed first. A commit is
  /// passed on, and makes [shotPath] the leader ([_leader]), in these cases:
  /// - A photo that follows passes on edits and rewrites.
  /// - A new edit of a photo with its own edits starts over from there: previous followers keep
  ///   what they have and count as edited on their own, because replacing all their edits could not
  ///   be undone. Photos without edits follow it. It never follows others itself.
  /// - The leader passes on every change, so that undo reaches the others.
  ///
  /// Everything else changes only the photo itself: a reset or rewrite of a photo with its own
  /// edits, and undo and redo when it is not the leader. The same for photos that cannot be saved
  /// ([SidecarSyncNotifier.acceptsEdits]): unreadable edits look like none, and passing them on
  /// would erase those of the others.
  void commitDocument(String shotPath, EditDocument doc, {DocumentChange change = DocumentChange.edit}) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    final follows = _follows(entry);
    final syncs = _syncModeOn && ref.read(sidecarSyncProvider.notifier).acceptsEdits(shotPath);
    final cleared = SidecarV2.isDefaultDocument(doc);
    final leads =
        syncs &&
        (shotPath == _leader ||
            switch (change) {
              DocumentChange.edit => follows || !cleared,
              DocumentChange.amend => follows,
              DocumentChange.history => false,
            });
    if (!leads) {
      _unfollow(shotPath);
      if (syncs && cleared) _undone.add(shotPath);
      _setState(_replaceOne(state, entry.copyWith(document: doc)));
      return;
    }
    if (!follows && shotPath != _leader) _following.clear();
    _leader = shotPath;
    _undone.remove(shotPath);
    if (follows) _following.add(shotPath);
    // This change replaces one that some photos were still waiting for.
    _awaitingSource.clear();
    _syncing = doc;
    final synced = <String>[];
    final updated = [
      for (final s in state)
        if (s.path == shotPath) s.copyWith(document: doc) else _synced(s, doc, synced),
    ];
    _setState(updated);
    _markSynced(synced);
    if (_awaitingSource.isNotEmpty) _syncWhenProbed(doc);
  }

  /// Whether sync mode is on in a tether session.
  bool get _syncModeOn => ref.read(tetherSessionNotifierProvider) != null && ref.read(preserveParamsProvider);

  /// Current edits of the group in sync mode. Null when it has neither leader nor followers, where
  /// [_syncing] may be outdated, or no edits.
  EditDocument? get _groupDocument =>
      _leader == null && _following.isEmpty || SidecarV2.isDefaultDocument(_syncing) ? null : _syncing;

  /// Whether [path] should take on the edits of the group and has not yet.
  ///
  /// A photo without edits shows them in sync mode. Otherwise the next edit would pass "no edits
  /// plus this one" to the group. Not for photos of unknown size or that cannot be saved.
  bool canJoinGroup(String path) {
    final entry = _byPath[path];
    return entry != null &&
        _syncModeOn &&
        _groupDocument != null &&
        SidecarV2.isDefaultDocument(entry.document) &&
        _follows(entry) &&
        (entry.document?.source ?? SourceProbe.peek(path)) != null;
  }

  /// Takes on the edits of the group when [canJoinGroup], and follows from then on. Returns whether
  /// it did. Changes only the list; [DocumentNotifier] updates the screen.
  bool joinGroup(String path) {
    if (!canJoinGroup(path)) return false;
    final synced = <String>[];
    _awaitingSource.remove(path);
    _setState(_replaceOne(state, _synced(_byPath[path]!, _syncing!, synced)));
    _markSynced(synced);
    return true;
  }

  /// Whether a photo follows in sync mode: it has no edits (except [_undone]), or its document came
  /// from a sync. Not when it cannot be saved (read failure, mismatch).
  bool _follows(TetheredShot shot) =>
      (_following.contains(shot.path) ||
          SidecarV2.isDefaultDocument(shot.document) && !_undone.contains(shot.path)) &&
      ref.read(sidecarSyncProvider.notifier).acceptsEdits(shot.path);

  /// [path] has its own document now (edited, batch synced, reloaded) or left the list: it no
  /// longer waits for a sync and no longer leads.
  void _unfollow(String path) {
    if (path == _leader) _leader = null;
    _following.remove(path);
    _awaitingSource.remove(path);
  }

  void _forgetGroup() {
    _leader = null;
    _following.clear();
    _awaitingSource.clear();
    _undone.clear();
  }

  /// Gives a following photo [doc] and adds it to [synced], or to [_awaitingSource] while its size
  /// is unknown.
  TetheredShot _synced(TetheredShot shot, EditDocument doc, List<String> synced) {
    if (!_follows(shot)) return shot;
    final src = shot.document?.source ?? SourceProbe.peek(shot.path);
    if (src == null) {
      _awaitingSource.add(shot.path);
      return shot;
    }
    synced.add(shot.path);
    return shot.copyWith(document: _retargetTo(doc, src));
  }

  /// [paths] got a document from a sync: they keep following and are saved.
  void _markSynced(Iterable<String> paths) {
    _following.addAll(paths);
    final sidecar = ref.read(sidecarSyncProvider.notifier);
    for (final path in paths) {
      sidecar.schedule(path, delay: followerSaveDelay);
    }
  }

  /// Probes photos of unknown size one by one and gives them [doc]. Stops when another change
  /// comes, which starts over.
  ///
  /// Those that cannot be probed get it when they are opened and decoded ([syncOnSourceKnown]).
  Future<void> _syncWhenProbed(EditDocument doc) async {
    for (final path in _awaitingSource.toList()) {
      await SourceProbe.of(path);
      if (_isDisposed || !identical(_syncing, doc)) return;
      // Switched to this photo before it was decoded: there was no document on screen, now there
      // is.
      if (_syncAwaited(path) && ref.read(activeShotPathProvider) == path) {
        ref.read(documentProvider.notifier).applyLoaded(_byPath[path]!.document);
      }
    }
  }

  /// [path] is decoded and its size known: applies a sync it waited for or the edits of the group
  /// ([joinGroup]). Returns its document, null without one.
  ///
  /// Otherwise it would look unedited, and the next edit would lose the earlier ones.
  EditDocument? syncOnSourceKnown(String path) {
    if (!_syncAwaited(path)) joinGroup(path);
    return _byPath[path]?.document;
  }

  /// Gives [path] the synced document it waited for. Returns whether it did: not when it no longer
  /// follows or its size is still unknown.
  bool _syncAwaited(String path) {
    final entry = _byPath[path];
    final doc = _syncing;
    if (entry == null || doc == null || !_awaitingSource.contains(path)) return false;
    final synced = <String>[];
    final next = _synced(entry, doc, synced);
    if (synced.isEmpty) return false;
    _awaitingSource.remove(path);
    _setState(_replaceOne(state, next));
    _markSynced(synced);
    return true;
  }

  /// Changes the rating and saves at once.
  void updateRating(String shotPath, int rating) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    _mark(entry, entry.copyWith(rating: rating.clamp(0, 5)));
  }

  /// Changes the flag and saves at once.
  void updateFlag(String shotPath, ShotFlag flag) {
    final entry = _byPath[shotPath];
    if (entry == null) return;
    _mark(entry, entry.copyWith(flag: flag));
  }

  void _mark(TetheredShot was, TetheredShot now) {
    final shown = ref.read(shotFilterProvider).matches(was);
    _setState(_replaceOne(state, now));
    ref.read(sidecarSyncProvider.notifier).saveNow(now.path);
    _deselectHidden();
    if (shown && now.path == ref.read(activeShotPathProvider)) leaveHidden();
  }

  /// Leaves hidden photos after the filter changed or the current one stopped matching it: drops
  /// them from the selection and moves from a hidden current photo to a visible one nearby, if any.
  ///
  /// Called at the change and not from a listener of [filteredShotsProvider], which runs while
  /// other providers are still being recomputed.
  void leaveHidden() {
    _deselectHidden();
    final filter = ref.read(shotFilterProvider);
    final shot = _byPath[ref.read(activeShotPathProvider)];
    if (shot == null || filter.matches(shot)) return;
    final next = nearestVisible(state, state.where(filter.matches).toList(), shot.path);
    if (next != null) _select(next);
  }

  /// Keeps only listed and visible photos in the selection.
  void _deselectHidden() {
    final filter = ref.read(shotFilterProvider);
    ref.read(exportSelectionNotifierProvider.notifier).retain((path) {
      final shot = _byPath[path];
      return shot != null && filter.matches(shot);
    });
  }

  void clear() {
    for (final s in _byPath.values) {
      s.disposeThumbnail();
    }
    _forgetGroup();
    _setState(const []);
  }

  /// Takes a photo off the list. Its files stay.
  void remove(String path) {
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(activeShotPathProvider.notifier).set(null);
      ref.read(activeFilePathProvider.notifier).set(null);
    }
    _byPath[path]?.disposeThumbnail();
    _unfollow(path);
    _setState([
      for (final s in state)
        if (s.path != path) s,
    ]);
    _deselectHidden();
  }
}

final shotsNotifierProvider =
    NotifierProvider<ShotsNotifier, List<TetheredShot>>(ShotsNotifier.new);

// Active shot
class ActiveShotPathNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  int _switches = 0;

  /// Number of switches, to tell whether the photo changed during a wait.
  int get switches => _switches;

  void set(String? path) {
    if (path != state) _switches++;
    state = path;
  }
}

final activeShotPathProvider =
    NotifierProvider<ActiveShotPathNotifier, String?>(
      ActiveShotPathNotifier.new,
    );

/// The current photo.
///
/// `==` of [TetheredShot] compares only the path, and Riverpod does not notify for equal values, so
/// widgets that watch this are not rebuilt when rating, flag or edits change. Watch
/// [activeShotMarksProvider] for rating and flag.
final activeShotProvider = Provider<TetheredShot?>((ref) {
  final path = ref.watch(activeShotPathProvider);
  if (path == null) return null;
  ref.watch(shotsNotifierProvider);
  return ref.read(shotsNotifierProvider.notifier).shotByPath(path);
});

/// Rating and flag of the current photo, from the same list as the filmstrip. Records compare by
/// value, so this notifies only when one of them changes.
final activeShotMarksProvider =
    Provider<({String path, int rating, ShotFlag flag})?>((ref) {
      final path = ref.watch(activeShotPathProvider);
      if (path == null) return null;
      ref.watch(shotsNotifierProvider);
      final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
      if (shot == null) return null;
      return (path: path, rating: shot.rating, flag: shot.flag);
    });

final shotByPathProvider = Provider.family<TetheredShot?, String>((ref, path) {
  ref.watch(shotsNotifierProvider);
  return ref.read(shotsNotifierProvider.notifier).shotByPath(path);
});

// Updates activeShotPath and activeFilePath.
final selectShotProvider = Provider<void Function(TetheredShot)>((ref) {
  return (shot) {
    ref.read(activeShotPathProvider.notifier).set(shot.path);
    ref.read(activeFilePathProvider.notifier).set(shot.path);
  };
});

/// Sync mode for tethering: an edit changes all photos without edits of their own too, see
/// [ShotsNotifier.commitDocument].
class PreserveParamsNotifier extends Notifier<bool> {
  @override
  bool build() => false; // off by default

  void set(bool v) => state = v;
  void toggle() => state = !state;
}

final preserveParamsProvider = NotifierProvider<PreserveParamsNotifier, bool>(
  PreserveParamsNotifier.new,
);

// ---- Import mode ----

enum ImportMode { rawPriority, rawOnly, all }

final importModeProvider = NotifierProvider<StoredSetting<ImportMode>, ImportMode>(
  () => StoredSetting.ofEnum('import_mode', ImportMode.values, ImportMode.rawPriority),
);

/// Files left after applying the import mode and removing duplicates.
List<String> filterByImportMode(List<String> paths, ImportMode mode) {
  switch (mode) {
    case ImportMode.rawOnly:
      return paths.where(RawFormats.isRaw).toList();
    case ImportMode.all:
      return paths.where(RawFormats.isSupported).toList();
    case ImportMode.rawPriority:
      // Only in the same folder: photos of several folders can be picked at once.
      String withoutExtension(String path) => path.substring(0, path.lastIndexOf('.')).toLowerCase();
      final raws = {
        for (final path in paths)
          if (RawFormats.isRaw(path)) withoutExtension(path),
      };
      return [
        for (final path in paths)
          if (RawFormats.isRaw(path) || RawFormats.isStandard(path) && !raws.contains(withoutExtension(path))) path,
      ];
  }
}

/// Why a picked file was not imported: a RAW of the same name in the same folder was picked too, the import
/// mode excludes it, or the format is unsupported.
enum ImportSkip { rawTwin, notRaw, unsupported }

/// Why [filterByImportMode] drops a file.
ImportSkip importSkip(String path, ImportMode mode) => !RawFormats.isSupported(path)
    ? ImportSkip.unsupported
    : (mode == ImportMode.rawOnly ? ImportSkip.notRaw : ImportSkip.rawTwin);

/// Number of [paths] dropped by [filterByImportMode] for each reason. Ignores files already in the
/// list ([listed]) and sidecars, which are picked along when selecting a whole folder.
Map<ImportSkip, int> importSkips(List<String> paths, ImportMode mode, {Set<String> listed = const {}}) {
  final kept = filterByImportMode(paths, mode).toSet();
  final editFile = RegExp(r'\.(lightkiln|e4pix)\.json|\.xmp$', caseSensitive: false);
  final counts = <ImportSkip, int>{};
  for (final path in paths) {
    if (kept.contains(path) || listed.contains(path) || editFile.hasMatch(p.basename(path))) continue;
    final why = importSkip(path, mode);
    counts[why] = (counts[why] ?? 0) + 1;
  }
  return counts;
}
