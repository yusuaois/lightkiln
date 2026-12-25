import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/models/export_errors.dart';
import '../../core/models/export_job.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../render/export/exporter.dart';
import '../../services/app/app_settings.dart';
import '../../services/app/user_error.dart';
import '../../services/image/source_probe.dart';
import '../../services/notifications/export_notification_service.dart';
import '../providers.dart';

/// 导出队列：串行执行，后台运行，可取消
/// - enqueue 后立即返回，任务在后台串行跑
/// - 取消：排队中的直接标记 cancelled；正在跑的靠 exporter 的阶段检查点中止
/// - shader 注册表执行时 ref.read；LUT、曲线由执行器按每张图自己的文档解析
class ExportQueueNotifier extends Notifier<List<ExportJob>> {
  bool _running = false;
  final Set<String> _cancelled = {};

  @override
  List<ExportJob> build() => const [];

  /// 入队一批任务并启动执行（若未在运行）
  void enqueue(List<ExportJob> jobs) {
    if (jobs.isEmpty) return;
    state = [...state, ...jobs];
    _pump();
  }

  /// 取消单个任务
  void cancel(String id) {
    _cancelled.add(id);
    final job = _find(id);
    if (job == null) return;
    if (job.status == ExportJobStatus.queued) {
      _patch(id, status: ExportJobStatus.cancelled); // 排队中立即取消
    } else if (job.status == ExportJobStatus.running) {
      _patch(id, status: ExportJobStatus.cancelling); // 运行中：标记取消中，等检查点
    }
  }

  /// 取消所有未完成任务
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

  /// 移除已结束（done/failed/cancelled）的任务
  void clearFinished() {
    state = state.where((j) => !j.isFinished).toList();
    // 清理已结束的取消标记
    _cancelled.removeWhere((id) => _find(id) == null);
  }

  /// 全部清空（保留正在跑的——它会自然结束）
  void clearAll() {
    cancelAll();
    state = state.where((j) => j.status == ExportJobStatus.running).toList();
  }

  // 内部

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
          )
        else
          j,
    ];
  }

  /// 取出下一个排队任务并立即标记为 running（防止并发 worker 抢到同一个 job）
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
      if (concurrency <= 1) {
        // 单线程模式：串行执行
        while (true) {
          final next = _claimNext();
          if (next == null) break;
          if (_cancelled.contains(next.id)) {
            _patch(next.id, status: ExportJobStatus.cancelled);
            continue;
          }
          await _runJob(next);
        }
      } else {
        // 并发模式：同时启动 N 个 worker
        final futures = <Future<void>>[];
        for (int i = 0; i < concurrency; i++) {
          futures.add(_worker());
        }
        await Future.wait(futures);
      }
    } finally {
      _running = false;
    }
  }

  /// 单个 worker：从队列取任务执行，直到队列为空
  Future<void> _worker() async {
    while (true) {
      final next = _claimNext();
      if (next == null) break;
      if (_cancelled.contains(next.id)) {
        _patch(next.id, status: ExportJobStatus.cancelled);
        continue;
      }
      await _runJob(next);
    }
  }

  /// 应用没有读到的编辑，自己读一次：可能盘接回来了。只管这一次导出，照片的状态不变
  static Future<EditDocument?> _readEdits(String path) async {
    final source = await SourceProbe.of(path);
    final read = source == null ? null : await SidecarV2Io.read(path, source: source);
    return switch (read) {
      SidecarV2Loaded(:final file) => file.document,
      SidecarV2Absent() => null,
      SidecarV2Failed() || null => throw const ExportEditsUnreadableException(),
    };
  }

  Future<void> _runJob(ExportJob job) async {
    // job 已被 _claimNext 标记为 running

    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) {
      _patch(
        job.id,
        status: ExportJobStatus.failed,
        error: 'Shader not loaded',
      );
      return;
    }

    final watermarkCfg = ref.read(watermarkConfigProvider);
    final cfg = job.config;

    try {
      final document = job.editsUnread ? await _readEdits(job.inputPath) : job.document;
      final file = await Exporter.exportDocument(
        inputPath: job.inputPath,
        outputDir: cfg.outputDir,
        filenameTemplate: cfg.filenameTemplate,
        seq: job.seq,
        format: cfg.format,
        shaders: shaders,
        document: document,
        jpegQuality: cfg.jpegQuality,
        writeExif: cfg.writeExif,
        onProgress: (f, s) => _patch(job.id, progress: f, stage: s),
        isCancelled: () => _cancelled.contains(job.id),
        watermarkConfig: watermarkCfg.enabled ? watermarkCfg : null,
      );
      _patch(
        job.id,
        status: ExportJobStatus.done,
        progress: 1.0,
        outputPath: file.path,
      );

      final remaining = state
          .where((j) => !j.isFinished && j.id != job.id)
          .length;
      if (remaining == 0) {
        final doneCount = state
            .where((j) => j.status == ExportJobStatus.done || j.id == job.id)
            .length;
        if (doneCount == 1) {
          ExportNotificationService.instance.notifyDone(
            filename: job.displayName,
            outputPath: file.path,
          );
        } else {
          ExportNotificationService.instance.notifyBatchDone(
            count: doneCount,
            outputDir: job.config.outputDir,
          );
        }
      }
    } on ExportCancelledException {
      _patch(job.id, status: ExportJobStatus.cancelled);
    } catch (e, st) {
      debugPrint('[ExportQueue] Job failed: ${job.inputPath}: $e');
      debugPrint('[ExportQueue] $st');
      // 认识的错误（超分的内存不够等）给出说明，其余的原样显示
      final message = userErrorText(e, path: job.inputPath);
      _patch(job.id, status: ExportJobStatus.failed, error: message);

      ExportNotificationService.instance.notifyFailed(
        filename: job.displayName,
        error: message,
        outputDir: job.config.outputDir,
      );
    }
  }
}

final exportQueueProvider =
    NotifierProvider<ExportQueueNotifier, List<ExportJob>>(
      ExportQueueNotifier.new,
    );

/// 未完成任务数
final exportQueuePendingCountProvider = Provider<int>((ref) {
  final jobs = ref.watch(exportQueueProvider);
  return jobs.where((j) => !j.isFinished).length;
});

/// 是否有正在运行的任务
final exportQueueRunningProvider = Provider<bool>((ref) {
  final jobs = ref.watch(exportQueueProvider);
  return jobs.any((j) => j.status == ExportJobStatus.running);
});
