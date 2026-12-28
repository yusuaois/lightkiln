import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/models/export_errors.dart';
import '../../core/models/export_job.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../render/export/exporter.dart';
import '../../render/graph/v2/doc_graph.dart';
import '../../services/app/app_settings.dart';
import '../../services/app/keep_awake.dart';
import '../../services/app/user_error.dart';
import '../../services/debug/document_facts.dart';
import '../../services/debug/error_log.dart';
import '../../services/debug/file_facts.dart';
import '../../services/debug/task_log.dart';
import '../../services/image/source_probe.dart';
import '../../services/notifications/export_notification_service.dart';
import '../../services/photos/photo_saver.dart';
import '../providers.dart';

/// Export queue: jobs run in the background, one after the other.
///
/// A cancelled job that waits is marked at once; a running one stops at the next checkpoint of the
/// exporter. LUTs and curves are resolved from the document of each photo.
class ExportQueueNotifier extends Notifier<List<ExportJob>> {
  bool _running = false;
  final Set<String> _cancelled = {};

  /// Ended jobs of each batch (jobs that share a config). They count in the final notice even when
  /// cleared from the queue.
  final _ended = Expando<List<ExportJob>>();

  @override
  List<ExportJob> build() => const [];

  /// Adds jobs and starts the queue when it is idle.
  void enqueue(List<ExportJob> jobs) {
    if (jobs.isEmpty) return;
    debugPrint('[Export] ${jobs.length} photos queued');
    state = [...state, ...jobs];
    _pump();
  }

  /// Cancels a job.
  void cancel(String id) {
    _cancelled.add(id);
    final job = _find(id);
    if (job == null) return;
    if (job.status == ExportJobStatus.queued) {
      _patch(id, status: ExportJobStatus.cancelled); // waiting: cancel at once
    } else if (job.status == ExportJobStatus.running) {
      _patch(id, status: ExportJobStatus.cancelling); // running: wait for its next checkpoint
    }
  }

  /// Cancels all unfinished jobs.
  void cancelAll() {
    for (final j in state) {
      if (!j.isFinished) _cancelled.add(j.id);
    }
    state = [
      for (final j in state)
        if (j.status == ExportJobStatus.queued)
          j.copyWith(status: ExportJobStatus.cancelled)
        else if (j.status == ExportJobStatus.running)
          j.copyWith(status: ExportJobStatus.cancelling)
        else
          j,
    ];
  }

  /// Removes ended jobs (done, failed, cancelled).
  void clearFinished() {
    state = state.where((j) => !j.isFinished).toList();
    // Drop cancel marks of jobs that are gone.
    _cancelled.removeWhere((id) => _find(id) == null);
  }

  // ---- Internal ----

  ExportJob? _find(String id) {
    for (final j in state) {
      if (j.id == id) return j;
    }
    return null;
  }

  void _patch(
    String id, {
    ExportJobStatus? status,
    double? progress,
    String? stage,
    String? error,
    String? outputPath,
    bool? selectionMissing,
  }) {
    state = [
      for (final j in state)
        if (j.id == id)
          j.copyWith(
            status: status,
            progress: progress,
            stage: stage,
            error: error,
            outputPath: outputPath,
            selectionMissing: selectionMissing,
          )
        else
          j,
    ];
  }

  /// Takes the next waiting job and marks it as running at once, so that no other worker takes it.
  ExportJob? _claimNext() {
    for (final j in state) {
      if (j.status == ExportJobStatus.queued) {
        _patch(j.id, status: ExportJobStatus.running, progress: 0, stage: null);
        return j;
      }
    }
    return null;
  }

  Future<void> _pump() async {
    if (_running) return;
    _running = true;
    try {
      final concurrency = await AppSettings.getExportConcurrency();
      await keepAwake(() => Future.wait([for (var i = 0; i < concurrency; i++) _worker()]));
    } finally {
      _running = false;
    }
  }

  /// Runs jobs until the queue is empty.
  Future<void> _worker() async {
    while (true) {
      final next = _claimNext();
      if (next == null) break;
      await _runJob(next);
    }
  }

  /// Called when [job] has ended. After the last of a batch, notifies once each about successes,
  /// failures and photos exported without their selection data. Cancelled ones do not count.
  Future<void> _jobEnded(ExportJob job) async {
    final batch = _ended[job.config] ??= [];
    if (_find(job.id) case final ended?) batch.add(ended);
    if (state.any((j) => identical(j.config, job.config) && !j.isFinished)) return;
    List<String> names(ExportJobStatus status) => [
      for (final j in batch)
        if (j.status == status) j.displayName,
    ];
    final done = names(ExportJobStatus.done);
    final failed = names(ExportJobStatus.failed);
    debugPrint('[Export] batch ended: ${done.length} done, ${failed.length} failed, '
        '${batch.length - done.length - failed.length} cancelled');
    final lost = [
      for (final j in batch)
        if (j.selectionMissing) j.displayName,
    ];
    void notice(EditNoticeKind kind, List<String> photos) =>
        EditNotices.add(kind, count: photos.length, name: photos.length == 1 ? photos.single : null);
    // Not while the user is in the app: on a desktop the notification would cover the message there.
    final notified =
        !_inFront &&
        await ExportNotificationService.instance.notifyBatch(done: done, failed: failed, selectionMissing: lost);
    if (!notified) {
      // Android may be asking for the permission right now, on top of the app.
      if (!_inFront) await _untilInFront();
      if (done.isNotEmpty && failed.isEmpty && lost.isEmpty) notice(EditNoticeKind.exportDone, done);
    }
    if (failed.isNotEmpty) notice(EditNoticeKind.exportFailed, failed);
    if (lost.isNotEmpty) notice(EditNoticeKind.exportSelectionMissing, lost);
  }

  static bool get _inFront => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  static Future<void> _untilInFront() async {
    final inFront = Completer<void>();
    final listener = AppLifecycleListener(onResume: inFront.complete);
    await inFront.future;
    listener.dispose();
  }

  /// Runs [export]. On iOS again from the start if it fails after the user has left the app, which stops the GPU, once
  /// the user is back.
  static Future<T> _untilRendered<T>(Future<T> Function() export) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) return export();
    while (true) {
      var left = !_inFront;
      final listener = AppLifecycleListener(onHide: () => left = true);
      try {
        return await export();
      } on ExportCancelledException {
        rethrow;
      } catch (e, stack) {
        if (!left) rethrow;
        debugPrint('[Export] stopped because the user left the app, starting again: ${describeError(e, stack)}');
      } finally {
        listener.dispose();
      }
      if (!_inFront) await _untilInFront();
    }
  }

  /// Reads edits the app could not read before; the drive may be back. Only for this export, the
  /// state of the photo does not change.
  static Future<EditDocument?> _readEdits(String path) async {
    final source = await SourceProbe.of(path);
    final read = source == null ? null : await SidecarV2Io.read(path, source: source);
    return switch (read) {
      SidecarV2Loaded(:final file) => file.document,
      SidecarV2Absent() => null,
      SidecarV2Failed() || null => throw const ExportEditsUnreadableException(),
    };
  }

  static String _describe(ExportJob job) {
    final cfg = job.config;
    return [
      if (cfg.format == ExportFormat.jpeg) 'jpeg ${cfg.jpegQuality}' else cfg.format.name,
      if (cfg.watermark?.enabled ?? false) 'watermark',
      if (job.editsUnread) 'the edits are read again' else describeEdits(job.document),
    ].join(', ');
  }

  Future<void> _runJob(ExportJob job) async {
    // [_claimNext] has marked it as running.

    final cfg = job.config;
    final log = TaskLog('[Export] ${logName(job.inputPath)}', _describe(job));
    try {
      final shaders = ref.read(shaderRegistryProvider).value;
      if (shaders == null) {
        _patch(
          job.id,
          status: ExportJobStatus.failed,
          error: 'Shader not loaded',
        );
        log.failed('the shaders are not loaded', StackTrace.empty);
        return;
      }
      final document = job.editsUnread ? await _readEdits(job.inputPath) : job.document;
      Future<File> export(String folder) => _untilRendered(
        () => Exporter.exportDocument(
          inputPath: job.inputPath,
          outputDir: folder,
          filenameTemplate: cfg.filenameTemplate,
          seq: job.seq,
          format: cfg.format,
          shaders: shaders,
          document: document,
          jpegQuality: cfg.jpegQuality,
          writeExif: cfg.writeExif,
          onProgress: (f, s) => _patch(job.id, progress: f, stage: s),
          isCancelled: () => _cancelled.contains(job.id),
          watermarkConfig: cfg.watermark,
          log: log,
        ),
      );
      final outputDir = cfg.outputDir;
      final file = outputDir == null ? null : await export(outputDir);
      if (file == null) await PhotoSaver.add(export);
      log.done();
      _patch(
        job.id,
        status: ExportJobStatus.done,
        progress: 1.0,
        outputPath: file?.path,
        selectionMissing: document != null && DocGraphBuilder.selectionDataMissing(document),
      );
    } on ExportCancelledException {
      log.cancelled();
      _patch(job.id, status: ExportJobStatus.cancelled);
    } catch (e, st) {
      log.failed(e, st);
      // Known errors, such as too little memory for super-resolution, get an explanation, others
      // are shown as they are.
      final message = userErrorText(e, path: job.inputPath);
      _patch(job.id, status: ExportJobStatus.failed, error: message);
    } finally {
      unawaited(_jobEnded(job));
    }
  }
}

final exportQueueProvider =
    NotifierProvider<ExportQueueNotifier, List<ExportJob>>(
      ExportQueueNotifier.new,
    );

/// Number of unfinished jobs.
final exportQueuePendingCountProvider = Provider<int>((ref) {
  final jobs = ref.watch(exportQueueProvider);
  return jobs.where((j) => !j.isFinished).length;
});

/// Whether a job is running.
final exportQueueRunningProvider = Provider<bool>((ref) {
  final jobs = ref.watch(exportQueueProvider);
  return jobs.any((j) => j.status == ExportJobStatus.running);
});
