import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/models/export_errors.dart';
import '../../core/models/export_job.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../render/export/exporter.dart';
import '../../render/graph/v2/doc_graph.dart';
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

  /// 每一批（共用一份配置）里跑完了的：可能已经从队列里清掉，最后说的时候照样算
  final _ended = Expando<List<ExportJob>>();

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
      await Future.wait([for (var i = 0; i < concurrency; i++) _worker()]);
    } finally {
      _running = false;
    }
  }

  /// 单个 worker：从队列取任务执行，直到队列为空
  Future<void> _worker() async {
    while (true) {
      final next = _claimNext();
      if (next == null) break;
      await _runJob(next);
    }
  }

  /// [job] 跑完了。它那一批都结束了，就说一次成功的、说一次没导出的、说一次导出了但选区数据缺失的；取消的不算
  void _jobEnded(ExportJob job) {
    final batch = _ended[job.config] ??= [];
    if (_find(job.id) case final ended?) batch.add(ended);
    if (state.any((j) => identical(j.config, job.config) && !j.isFinished)) return;
    List<String> names(ExportJobStatus status) => [
      for (final j in batch)
        if (j.status == status) j.displayName,
    ];
    final failed = names(ExportJobStatus.failed);
    final lost = [
      for (final j in batch)
        if (j.selectionMissing) j.displayName,
    ];
    ExportNotificationService.instance.notifyBatch(
      done: names(ExportJobStatus.done),
      failed: failed,
      selectionMissing: lost,
    );
    if (failed.isNotEmpty) EditNotices.add(EditNoticeKind.exportFailed, count: failed.length);
    if (lost.isNotEmpty) {
      EditNotices.add(EditNoticeKind.exportSelectionMissing, count: lost.length, name: lost.length == 1 ? lost.single : null);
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

    final cfg = job.config;

    try {
      final shaders = ref.read(shaderRegistryProvider).value;
      if (shaders == null) {
        _patch(
          job.id,
          status: ExportJobStatus.failed,
          error: 'Shader not loaded',
        );
        return;
      }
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
        watermarkConfig: cfg.watermark,
      );
      _patch(
        job.id,
        status: ExportJobStatus.done,
        progress: 1.0,
        outputPath: file.path,
        selectionMissing: document != null && DocGraphBuilder.selectionDataMissing(document),
      );
    } on ExportCancelledException {
      _patch(job.id, status: ExportJobStatus.cancelled);
    } catch (e, st) {
      debugPrint('[ExportQueue] Job failed: ${job.inputPath}: $e');
      debugPrint('[ExportQueue] $st');
      // 认识的错误（超分的内存不够等）给出说明，其余的原样显示
      final message = userErrorText(e, path: job.inputPath);
      _patch(job.id, status: ExportJobStatus.failed, error: message);
    } finally {
      _jobEnded(job);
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
