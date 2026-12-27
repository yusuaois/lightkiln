import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/constants/app_info.dart';
import '../../core/document/document.dart';
import '../../core/models/tethered_shot.dart';
import '../../persistence/codec_v2/sidecar_v2.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../persistence/sidecar_envelope.dart';
import '../../services/debug/document_facts.dart';
import '../../services/debug/error_log.dart';
import '../../services/debug/file_facts.dart';
import '../../services/debug/save_log.dart';
import '../../services/image/source_probe.dart';
import '../../utils/debouncer.dart';
import '../../services/export/sidecar_service.dart';
import '../providers.dart';

/// Content of one write: document, rating and flag at the time of the request.
class SidecarWriteRequest {
  /// Null for a photo without a document (never opened or edited). Writing then creates an
  /// untouched one on the probed grid.
  final EditDocument? document;
  final int rating;
  final ShotFlag flag;
  const SidecarWriteRequest(this.document, this.rating, this.flag);
  SidecarWriteRequest.of(TetheredShot shot)
    : this(shot.document, shot.rating, shot.flag);
}

/// Content read from a sidecar, migrated in memory when it is v1.
class LoadedSidecar {
  final EditDocument document;
  final int rating;
  final ShotFlag flag;

  /// The canonical size in the sidecar does not match the photo: opens read-only and offers "Remap
  /// proportionally".
  final bool sourceMismatch;
  const LoadedSidecar(
    this.document,
    this.rating,
    this.flag, {
    this.sourceMismatch = false,
  });
}

/// Schedules sidecar writes: debounces changes, writes up to [maxConcurrent] photos at a time and
/// queues the rest with only the latest request per photo.
///
/// Two writes of one photo never overlap: both would pass the fingerprint check, and the older one
/// could reach the disk last. [_write] does the work ([SidecarSyncNotifier] checks the state and
/// passes the fingerprint). Its errors go to [onError], and the queue goes on.
class SidecarWriter {
  SidecarWriter(this._write, {this.first, this.onError, this.onIdle});

  static const maxConcurrent = 4;

  final Future<void> Function(String rawPath, SidecarWriteRequest request) _write;

  /// The photo to write first when a slot gets free, if it is queued.
  final String? Function()? first;
  final void Function(String rawPath, Object error)? onError;

  /// Called when nothing is being written or queued.
  final void Function()? onIdle;

  final _debouncer = KeyedDebouncer<String>(const Duration(milliseconds: 500));

  /// Photos waiting for a slot or for their own previous write, first come first.
  final _queue = <String, SidecarWriteRequest>{};
  final _writing = <String>{};

  /// Waiting for a write to finish or a queued one to be cancelled.
  final _waiters = <Completer<void>>[];

  /// Whether [rawPath] has an unfinished write: debounced, queued or running.
  bool isWaiting(String rawPath) =>
      _debouncer.contains(rawPath) || _queue.containsKey(rawPath) || _writing.contains(rawPath);

  /// Writes debounced, after [delay] or else 500 ms.
  ///
  /// A later request for the same photo replaces the earlier one whatever their delays: the content
  /// is captured at the request, so the older one could be written last.
  void schedule(String rawPath, SidecarWriteRequest request, {Duration? delay}) =>
      _debouncer.schedule(rawPath, () => _enqueue(rawPath, request), delay: delay);

  /// Writes without a delay, for ratings and flags.
  void writeNow(String rawPath, SidecarWriteRequest request) =>
      _debouncer.runNow(rawPath, () => _enqueue(rawPath, request));

  /// Drops writes of [rawPath] that have not started, debounced or queued.
  void cancel(String rawPath) {
    _debouncer.cancel(rawPath);
    if (_queue.remove(rawPath) != null) _notifyChanged();
  }

  /// Waits for the running write of [rawPath] and a queued one after it. With [runPending] a
  /// debounced write starts at once.
  Future<void> flush(String rawPath, {bool runPending = false}) async {
    if (runPending) _debouncer.runPending(rawPath);
    while (_queue.containsKey(rawPath) || _writing.contains(rawPath)) {
      await _nextChange();
    }
  }

  /// Starts all debounced writes and waits for everything, also for writes requested meanwhile.
  /// Does not throw when a write fails.
  Future<void> flushAll() async {
    for (;;) {
      _debouncer.runAllPending();
      if (_queue.isEmpty && _writing.isEmpty) return;
      await _nextChange();
    }
  }

  void _enqueue(String rawPath, SidecarWriteRequest request) {
    _queue[rawPath] = request;
    _startNext();
  }

  void _startNext() {
    while (_writing.length < maxConcurrent) {
      bool ready(String path) => _queue.containsKey(path) && !_writing.contains(path);
      final preferred = first?.call();
      final path = preferred != null && ready(preferred) ? preferred : _queue.keys.where(ready).firstOrNull;
      if (path == null) return;
      _writing.add(path);
      unawaited(_run(path, _queue.remove(path)!));
    }
  }

  Future<void> _run(String rawPath, SidecarWriteRequest request) async {
    try {
      await _write(rawPath, request);
    } catch (e) {
      onError?.call(rawPath, e);
    }
    _writing.remove(rawPath);
    _startNext();
    try {
      if (_queue.isEmpty && _writing.isEmpty) onIdle?.call();
    } finally {
      _notifyChanged();
    }
  }

  Future<void> _nextChange() {
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  void _notifyChanged() {
    final waiters = _waiters.toList();
    _waiters.clear();
    for (final waiter in waiters) {
      waiter.complete();
    }
  }

  void dispose() {
    _debouncer.dispose();
    _queue.clear();
    _notifyChanged();
  }
}

/// Sidecar state of a photo. Only [SidecarLoaded] and [SidecarAbsent] allow writing.
sealed class SidecarStatus {
  const SidecarStatus();

  /// Fingerprint the file must have before a write, null when writing is not allowed.
  SidecarFingerprint? get expected => null;

  /// Whether edits are not saved until the user reloads.
  bool get blocked => false;
}

/// Not read: imported while sidecars were off. Read when they are turned on.
final class SidecarNotLoaded extends SidecarStatus {
  const SidecarNotLoaded();
}

/// Known not to exist.
final class SidecarAbsent extends SidecarStatus {
  const SidecarAbsent();
  @override
  SidecarFingerprint get expected => SidecarFingerprint.absent;
}

/// Read.
final class SidecarLoaded extends SidecarStatus {
  final SidecarFingerprint fingerprint;

  /// The canonical size in the sidecar does not match the photo: read-only until the user chooses
  /// "Remap proportionally".
  final bool sourceMismatch;
  const SidecarLoaded(this.fingerprint, {this.sourceMismatch = false});
  @override
  SidecarFingerprint? get expected => sourceMismatch ? null : fingerprint;
}

/// Reading failed. Does not count as neutral settings: neither writes nor deletes until the user
/// reloads.
final class SidecarLoadFailed extends SidecarStatus {
  final SidecarReadFailure failure;

  /// Fingerprint of the corrupt file, null when it could not be read at all.
  final SidecarFingerprint? fingerprint;
  const SidecarLoadFailed(this.failure, {this.fingerprint});
  @override
  bool get blocked => true;

  /// Whether the content is corrupt, so that the user may discard it and start over
  /// ([SidecarSyncNotifier.discardCorrupt]).
  bool get canDiscard => failure.canDiscard && fingerprint != null;
}

/// The file on disk does not match this photo: it appeared, changed or was deleted after reading,
/// or both sides were edited while sidecars were off. Neither overwrites nor deletes until the user
/// reloads.
final class SidecarConflict extends SidecarStatus {
  final SidecarConflictKind kind;
  const SidecarConflict(this.kind);
  @override
  bool get blocked => true;
}

/// Sidecar state of each photo (path → state), and the only entry point for reading, writing and
/// reloading.
///
/// A file of version 2.x has another name. It is migrated in memory and stays as it is, and the
/// first write creates a new file. The fingerprint is checked before every write, and an unreadable
/// file is never overwritten or deleted. Only changes by the user write (commits, ratings, flags,
/// sync), never switching photos. A sidecar is deleted only after it was read and the user set
/// everything back to the defaults.
class SidecarSyncNotifier extends Notifier<Map<String, SidecarStatus>> {
  late final _writer = SidecarWriter(
    _write,
    first: () => ref.mounted ? ref.read(activeShotPathProvider) : null,
    onError: (path, e) => SidecarService.reportWrite(path, SidecarWriteFailed('$e')),
    onIdle: () {
      _saveLog.report();
      _retryLater();
    },
  );
  final _saveLog = SaveLog();

  /// Reading the missing sidecars after auto save was turned on, null when done. Never throws.
  Future<void>? _catchUp;

  /// The files as last read or written, with unknown top-level keys, asset entries and the writer.
  /// A write takes this and replaces document, rating and flag, and comparing with it tells whether
  /// a photo is saved. Photos without sidecar are missing here.
  final _files = <String, SidecarV2>{};

  /// Photos being reloaded or read late. What is in memory must not be written before the file
  /// content replaces it.
  final _loading = <String>{};

  /// Number of mismatches found when writing or reading late.
  int _conflicts = 0;

  /// Delays before unsaved photos are tried again. The last one repeats.
  @visibleForTesting
  static List<Duration> retryDelays = const [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];
  Timer? _retryTimer;
  int _retries = 0;

  @override
  Map<String, SidecarStatus> build() {
    ref.onDispose(() {
      _stopRetrying();
      _writer.dispose();
    });
    ref.listen(activeShotPathProvider, (_, path) {
      _saveLog.report(now: true);
      if (path != null) debugPrint('[Sidecar] ${logName(path)}: ${_describe(path)}');
    });
    ref.listen<bool>(sidecarEnabledProvider, (prev, next) {
      debugPrint('[Sidecar] saving edits is ${next ? 'on' : 'off'}');
      if (!next) {
        _stopRetrying();
      } else if (prev == false) {
        _startCatchUp();
      }
    });
    return const {};
  }

  /// Runs after the previous pass, not alongside it: edits just taken from disk would look like
  /// edits made while sidecars were off.
  void _startCatchUp() {
    final previous = _catchUp;
    late final Future<void> run;
    run = () async {
      await previous;
      try {
        if (ref.mounted) await _loadNotLoaded();
      } catch (e, stack) {
        debugPrint('[Sidecar] reading missing sidecars failed: ${describeError(e, stack)}');
      }
      if (identical(_catchUp, run)) _catchUp = null;
    }();
    _catchUp = run;
  }

  // ---- Unsaved photos ----

  /// Whether writing is allowed but document, rating or flag differ from what was last read or
  /// written.
  ///
  /// Documents are compared by identity, since every change creates a new object; no edits on both
  /// sides count as equal. Not meaningful while auto save is off or for photos outside the list.
  bool _isUnsaved(TetheredShot shot) {
    if (_loading.contains(shot.path) || statusOf(shot.path).expected == null) return false;
    final file = _files[shot.path];
    return shot.rating != (file?.rating ?? 0) ||
        shot.flag != (file?.flag ?? ShotFlag.none) ||
        !identical(shot.document, file?.document) &&
            !(SidecarV2.isDefaultDocument(shot.document) && SidecarV2.isDefaultDocument(file?.document));
  }

  List<String> _unsavedPaths() => [
    if (ref.read(sidecarEnabledProvider))
      for (final shot in ref.read(shotsNotifierProvider))
        if (_isUnsaved(shot)) shot.path,
  ];

  /// Requests writes for unsaved photos that have none pending, and returns whether there are any.
  /// Pending ones stay alone, because a new request would only delay them.
  bool _requestUnsaved() {
    final paths = _unsavedPaths().where((path) => !_writer.isWaiting(path)).toList();
    paths.forEach(saveNow);
    return paths.isNotEmpty;
  }

  /// Called after a round of writes: tries unsaved photos again after a growing delay. Stops when
  /// all are saved, and the next failure starts from the first delay.
  void _retryLater() {
    if (!ref.mounted) return;
    final unsaved = _unsavedPaths();
    if (unsaved.isEmpty) return _stopRetrying();
    if (_retryTimer != null || unsaved.every(_writer.isWaiting)) return;
    _retryTimer = Timer(retryDelays[math.min(_retries, retryDelays.length - 1)], () {
      _retryTimer = null;
      _retries++;
      if (!_requestUnsaved()) _retryLater();
    });
  }

  /// Whether another try is scheduled.
  @visibleForTesting
  bool get debugRetryScheduled => _retryTimer != null;

  void _stopRetrying() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _retries = 0;
  }

  SidecarStatus statusOf(String path) =>
      state[path] ?? const SidecarNotLoaded();

  /// Where the edits of a photo come from, whether they can be saved, and what they are, for the log.
  String _describe(String path) {
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    return [
      switch (statusOf(path)) {
        SidecarAbsent() => 'nothing saved before',
        SidecarLoaded(sourceMismatch: false) => switch (_files[path]?.writer?.value) {
          null => 'first saved in this run',
          {'app': final String app} => 'edits read from a file of version $app',
          _ => 'edits read from a file of an old version',
        },
        final status => _whyNotSaved(status),
      },
      describeEdits(shot?.document),
    ].join(', ');
  }

  static String _whyNotSaved(SidecarStatus status) => switch (status) {
    SidecarNotLoaded() => 'saved edits were not read',
    SidecarLoadFailed(:final failure) => 'saved edits are unreadable (${failure.name})',
    SidecarConflict(:final kind) => 'not saved any more (${kind.name})',
    SidecarLoaded() || SidecarAbsent() => 'saved edits are for another size of the photo',
  };

  void _set(String path, SidecarStatus status) {
    state = {...state, path: status};
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(documentProvider.notifier).refreshReadOnly();
    }
  }

  /// Reads the sidecar of a photo on import and records its state. Null when it does not exist,
  /// cannot be read (then edits are not written back) or sidecars are off (state "not read").
  ///
  /// Migrating a v1 file needs the grid of the source, so the photo is probed ([SourceProbe]), but
  /// only when a sidecar exists, a new or an old one.
  Future<LoadedSidecar?> load(String path) async {
    // The setting loads asynchronously and is on until then.
    await ref.read(sidecarEnabledProvider.notifier).loaded;
    if (!ref.mounted) return null;
    if (!ref.read(sidecarEnabledProvider)) {
      _set(path, const SidecarNotLoaded());
      return null;
    }
    // A write for this path may be unfinished, for example when a removed photo is imported again.
    await _writer.flush(path, runPending: true);
    // A missing folder (drive disconnected) does not count as absent and becomes a read failure
    // below. The drive may have just come back, so check the file again when the folder exists.
    final absent =
        !await SidecarV2Io.exists(path) && await File(path).parent.exists() && !await SidecarV2Io.exists(path);
    if (!ref.mounted) return null;
    if (absent) {
      _files.remove(path);
      _set(path, const SidecarAbsent());
      return null;
    }
    final source = await SourceProbe.of(path);
    if (!ref.mounted) return null;
    final r = source == null
        ? const SidecarV2Failed(SidecarReadFailure.unreadable, 'cannot read the size of the photo')
        : await SidecarV2Io.read(path, source: source);
    if (!ref.mounted) return null;
    switch (r) {
      case SidecarV2Absent():
        _files.remove(path);
        _set(path, const SidecarAbsent());
        return null;
      case SidecarV2Failed(:final failure, :final detail, :final fingerprint):
        SidecarService.reportReadFailure(
          path,
          failure,
          detail,
          fingerprint: fingerprint,
        );
        _files.remove(path);
        _set(path, SidecarLoadFailed(failure, fingerprint: fingerprint));
        return null;
      case SidecarV2Loaded(:final file, :final fingerprint):
        if (r.unknowns.isNotEmpty) {
          debugPrint('[Sidecar] ${logName(path)}: unknown entries kept verbatim ${r.unknowns}');
        }
        if (r.sourceMismatch) {
          debugPrint(
            '[Sidecar] ${logName(path)}: recorded source ${file.document.source} does not match $source, read-only',
          );
        }
        _files[path] = file;
        _set(
          path,
          SidecarLoaded(fingerprint, sourceMismatch: r.sourceMismatch),
        );
        return LoadedSidecar(
          file.document,
          file.rating,
          file.flag,
          sourceMismatch: r.sourceMismatch,
        );
    }
  }

  /// Whether the document of this photo may be replaced by that of another. Not after a read
  /// failure or a mismatch, since it could not be saved. Allowed for a photo that was not read, in
  /// memory only.
  bool acceptsEdits(String path) {
    final status = statusOf(path);
    return status is SidecarNotLoaded || status.expected != null;
  }

  /// The edits changed: writes after [delay] or else 500 ms.
  void schedule(String path, {Duration? delay}) => _request(path, now: false, delay: delay);

  /// Rating, flag or synced settings changed: writes at once.
  void saveNow(String path) => _request(path, now: true);

  /// Drops a write of [path] that has not started: another photo now saves its edits.
  void cancelPending(String path) => _writer.cancel(path);

  void _request(String path, {required bool now, Duration? delay}) {
    if (!ref.read(sidecarEnabledProvider)) return;
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    if (shot == null) return;
    final request = SidecarWriteRequest.of(shot);
    if (now) {
      _writer.writeNow(path, request);
    } else {
      _writer.schedule(path, request, delay: delay);
    }
  }

  Future<void> _write(String path, SidecarWriteRequest r) async {
    final status = statusOf(path);
    final expected = status.expected;
    if (expected == null) {
      debugPrint('[Sidecar] cannot save ${logName(path)}: ${_whyNotSaved(status)}');
      return;
    }
    var doc = r.document;
    if (doc == null) {
      final source = await SourceProbe.of(path);
      if (source == null) {
        SidecarService.reportWrite(
          path,
          const SidecarWriteFailed('cannot read the size of the photo, not written'),
        );
        return;
      }
      doc = EditDocument.original(source);
    }
    final base = _files[path];
    final file =
        base?.copyWith(document: doc, rating: r.rating, flag: r.flag) ??
        SidecarV2(document: doc, rating: r.rating, flag: r.flag);
    final result = await SidecarV2Io.write(
      path,
      file,
      expected: expected,
      writer: sidecarWriter(app: await AppInfo.version()),
    );
    SidecarService.reportWrite(path, result);
    if (!ref.mounted) return;
    switch (result) {
      case SidecarWritten(:final fingerprint):
        _saveLog.add(path, doc);
        _files[path] = file;
        _set(path, SidecarLoaded(fingerprint));
      case SidecarDeleted():
        if (base != null) _saveLog.add(path, null);
        _files.remove(path);
        _set(path, const SidecarAbsent());
      case SidecarWriteConflict(:final found):
        _conflicts++;
        _writer.cancel(path);
        _set(
          path,
          SidecarConflict(
            found.isAbsent
                ? SidecarConflictKind.removedOnDisk
                : SidecarConflictKind.changedOnDisk,
          ),
        );
      case SidecarWriteFailed() || SidecarWriteSkipped() || SidecarDiscarded():
        break;
    }
  }

  /// "Remap proportionally": scales the spatial data of the document to the grid of this photo
  /// ([EditDocument.retarget]), backs up the current file as `.v2.bak`, and writes. An old file needs no
  /// backup, because it stays.
  ///
  /// Returns the new document, null when writing is refused or fails.
  Future<EditDocument?> remapToSource(String path, SourceInfo actual) async {
    final status = statusOf(path);
    if (status is! SidecarLoaded || !status.sourceMismatch) return null;
    final shot = ref.read(shotsNotifierProvider.notifier).shotByPath(path);
    final doc = shot?.document;
    if (shot == null || doc == null) return null;
    final remapped = doc.retarget(actual);
    final base = _files[path];
    final file =
        base?.copyWith(document: remapped, rating: shot.rating, flag: shot.flag) ??
        SidecarV2(document: remapped, rating: shot.rating, flag: shot.flag);
    try {
      if (!status.fingerprint.isAbsent) {
        await SidecarEnvelope.backupOnce(SidecarV2Io.sidecarPath(path), kSidecarV2Version);
      }
    } catch (e) {
      SidecarService.reportWrite(path, SidecarWriteFailed('backup failed: $e'));
      return null;
    }
    final result = await SidecarV2Io.write(
      path,
      file,
      expected: status.fingerprint,
      writer: sidecarWriter(app: await AppInfo.version()),
    );
    SidecarService.reportWrite(path, result);
    if (!ref.mounted) return null;
    switch (result) {
      case SidecarWritten(:final fingerprint):
        _files[path] = file;
        _set(path, SidecarLoaded(fingerprint));
        ref
            .read(shotsNotifierProvider.notifier)
            .applySidecar(path, remapped, shot.rating, shot.flag);
        if (ref.read(activeShotPathProvider) == path) {
          ref.read(documentProvider.notifier).applyLoaded(remapped);
        }
        return remapped;
      case SidecarWriteConflict(:final found):
        _set(
          path,
          SidecarConflict(
            found.isAbsent
                ? SidecarConflictKind.removedOnDisk
                : SidecarConflictKind.changedOnDisk,
          ),
        );
        return null;
      default:
        return null;
    }
  }

  /// Discards a corrupt sidecar: renames it to `.corrupt-<timestamp>`, then treats the photo as
  /// having none and writes the edits in memory at once.
  ///
  /// When the file changed since the failed read, for example because it was repaired, leaves it
  /// alone and records a mismatch.
  Future<void> discardCorrupt(String path) async {
    if (!ref.read(sidecarEnabledProvider)) return;
    final status = statusOf(path);
    if (status is! SidecarLoadFailed || !status.canDiscard) return;
    _writer.cancel(path);
    await _writer.flush(path);
    final result = await SidecarV2Io.discardUnreadable(
      path,
      expected: status.fingerprint!,
    );
    SidecarService.reportWrite(path, result);
    if (!ref.mounted) return;
    switch (result) {
      case SidecarDiscarded():
        _files.remove(path);
        _set(path, const SidecarAbsent());
        // Can be saved again: in sync mode an unedited photo takes on the edits of its group.
        if (ref.read(activeShotPathProvider) == path) ref.read(documentProvider.notifier).joinGroup();
        saveNow(path);
      case SidecarWriteConflict(:final found):
        _set(
          path,
          SidecarConflict(
            found.isAbsent
                ? SidecarConflictKind.removedOnDisk
                : SidecarConflictKind.changedOnDisk,
          ),
        );
      default:
        break;
    }
  }

  /// Reloads on request of the user after a failure or mismatch: drops unwritten edits and takes
  /// the file. Changes nothing when it is still unreadable.
  Future<void> reload(String path) async {
    if (!ref.read(sidecarEnabledProvider)) return;
    _writer.cancel(path);
    _loading.add(path);
    try {
      await _writer.flush(path);
      final data = await load(path);
      if (!ref.mounted) return;
      switch (statusOf(path)) {
        case SidecarLoaded():
          _apply(path, data!);
        case SidecarAbsent():
          _applyAbsent(path);
        default:
          break;
      }
    } finally {
      _loading.remove(path);
    }
  }

  /// Reads the sidecars skipped on import, after sidecars are turned on, and then writes the edits
  /// made while they were off.
  ///
  /// For an unedited photo the file wins. When both sides have edits, neither is overwritten, and
  /// it is recorded and reported as a mismatch. An edited photo whose folder is missing (drive
  /// disconnected) counts as having no sidecar: as a read failure its edits would never be written,
  /// nor would exiting ask. Writing is then retried, and a file found once the drive is back
  /// becomes a mismatch.
  Future<void> _loadNotLoaded() async {
    final shots = ref.read(shotsNotifierProvider.notifier);
    final paths = [
      for (final e in state.entries)
        if (e.value is SidecarNotLoaded && shots.shotByPath(e.key) != null)
          e.key,
    ];
    for (final path in paths) {
      // Mark photo by photo: others may be reloading, and their marks must stay.
      _loading.add(path);
      try {
        if (_isTouched(shots.shotByPath(path)) && !await File(path).parent.exists()) {
          if (!ref.mounted) return;
          _files.remove(path);
          _set(path, const SidecarAbsent());
          continue;
        }
        final data = await load(path);
        if (!ref.mounted) return;
        final shot = shots.shotByPath(path);
        if (shot != null && statusOf(path) is SidecarLoaded) {
          if (!_isTouched(shot)) {
            _apply(path, data!);
          } else {
            _conflicts++;
            _set(path, const SidecarConflict(SidecarConflictKind.editedWhileOff));
            SidecarService.reportConflict(path, SidecarConflictKind.editedWhileOff);
          }
        }
      } finally {
        _loading.remove(path);
      }
    }
    _requestUnsaved();
  }

  /// Whether it has edits, a rating or a flag.
  static bool _isTouched(TetheredShot? shot) =>
      shot != null && (shot.hasEdits || shot.rating != 0 || shot.flag != ShotFlag.none);

  /// Takes on the content from disk. A pending write has the old content and is dropped, also in
  /// [_applyAbsent].
  void _apply(String path, LoadedSidecar data) {
    _writer.cancel(path);
    ref
        .read(shotsNotifierProvider.notifier)
        .applySidecar(path, data.document, data.rating, data.flag);
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(documentProvider.notifier).applyLoaded(data.document);
    }
  }

  void _applyAbsent(String path) {
    _writer.cancel(path);
    ref
        .read(shotsNotifierProvider.notifier)
        .applySidecar(path, null, 0, ShotFlag.none);
    if (ref.read(activeShotPathProvider) == path) {
      ref.read(documentProvider.notifier).applyLoaded(null);
    }
  }

  /// Writes everything pending at once and waits for it. For going to the background and exiting
  /// (`AppExitGuard`), after which the process may be frozen or killed.
  ///
  /// Also retries failed writes and waits for sidecars still being read after auto save was turned
  /// on. Returns whether everything is now saved without a new mismatch. Photos that cannot be
  /// written anyway (read failure, known mismatch, read-only) do not count. Failures are reported
  /// as usual ([SidecarService.notices]): once per photo and reason, again with [remind].
  Future<bool> flushAll({bool remind = false}) async {
    final before = _conflicts;
    if (remind) SidecarService.forgetWriteFailures(_unsavedPaths());
    _requestUnsaved();
    await _writer.flushAll();
    while (_catchUp != null) {
      await _catchUp;
      if (!ref.mounted) return true;
      _requestUnsaved();
      await _writer.flushAll();
    }
    if (!ref.mounted) return true;
    _saveLog.report(now: true);
    final unsaved = _unsavedPaths();
    if (unsaved.isNotEmpty) {
      debugPrint('[Sidecar] failed to save ${unsaved.length} photos: ${unsaved.take(3).map(logName).join(', ')}');
    }
    return _conflicts == before && unsaved.isEmpty;
  }

  /// Waits for late reads and all writes, starting debounced ones at once.
  @visibleForTesting
  Future<void> settle() async {
    await _catchUp;
    await _writer.flushAll();
  }
}

final sidecarSyncProvider =
    NotifierProvider<SidecarSyncNotifier, Map<String, SidecarStatus>>(
      SidecarSyncNotifier.new,
    );

/// Sidecar problems to show the user: unreadable, write failed, file renamed, mismatch.
final sidecarNoticesProvider = StreamProvider<SidecarNotice>(
  (ref) => mergeWriteFailures(SidecarService.notices),
);

/// Merges write failures of many photos into one notice: after the first, those of other photos
/// within [window] count towards it ([SidecarWriteFailedNotice.more]). Other notices pass through
/// at once.
Stream<SidecarNotice> mergeWriteFailures(
  Stream<SidecarNotice> source, {
  Duration window = const Duration(milliseconds: 300),
}) {
  final held = <String, SidecarWriteFailedNotice>{};
  Timer? timer;
  StreamSubscription<SidecarNotice>? subscription;
  late final StreamController<SidecarNotice> out;
  void release() {
    timer?.cancel();
    timer = null;
    if (held.isEmpty) return;
    final first = held.values.first;
    out.add(SidecarWriteFailedNotice(first.rawPath, first.result, more: held.length - 1));
    held.clear();
  }

  out = StreamController(
    onListen: () => subscription = source.listen(
      (notice) {
        if (notice is! SidecarWriteFailedNotice) return out.add(notice);
        held.putIfAbsent(notice.rawPath, () => notice);
        timer ??= Timer(window, release);
      },
      onError: out.addError,
      onDone: () {
        release();
        out.close();
      },
    ),
    onCancel: () {
      timer?.cancel();
      return subscription?.cancel();
    },
  );
  return out.stream;
}
