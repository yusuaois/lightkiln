import 'package:flutter/foundation.dart';

import '../document/document.dart';
import 'export_config.dart';

enum ExportJobStatus { queued, running, cancelling, done, failed, cancelled }

/// 队列中的单个导出任务（一张图）
///
/// [document] 是 enqueue 时的文档快照（null：没编辑过的图，导出原图）
/// 即使之后用户继续编辑该图，队列仍用入队时的文档
/// [config] 是该批次共享的导出配置（格式/目录/LUT 引用等）
@immutable
class ExportJob {
  final String id;
  final String inputPath;
  final String displayName;
  final EditDocument? document;

  /// [document] 里没有编辑，而编辑文件没有读到：导出时自己读一次，还是读不出来的不导出，算失败
  final bool editsUnread;
  final ExportConfig config;
  final int seq;

  final ExportJobStatus status;
  final double progress; // 0-1
  final String? stage;
  final String? error;
  final String? outputPath;

  /// 导出了，但图里少了一块：用到的选区数据缺失
  final bool selectionMissing;

  const ExportJob({
    required this.id,
    required this.inputPath,
    required this.displayName,
    required this.document,
    this.editsUnread = false,
    required this.config,
    required this.seq,
    this.status = ExportJobStatus.queued,
    this.progress = 0.0,
    this.stage,
    this.error,
    this.outputPath,
    this.selectionMissing = false,
  });

  bool get isFinished =>
      status == ExportJobStatus.done ||
      status == ExportJobStatus.failed ||
      status == ExportJobStatus.cancelled;

  ExportJob copyWith({
    ExportJobStatus? status,
    double? progress,
    String? stage,
    String? error,
    String? outputPath,
    bool? selectionMissing,
  }) => ExportJob(
    id: id,
    inputPath: inputPath,
    displayName: displayName,
    document: document,
    editsUnread: editsUnread,
    config: config,
    seq: seq,
    status: status ?? this.status,
    progress: progress ?? this.progress,
    stage: stage ?? this.stage,
    error: error ?? this.error,
    outputPath: outputPath ?? this.outputPath,
    selectionMissing: selectionMissing ?? this.selectionMissing,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is ExportJob && other.id == id);

  @override
  int get hashCode => id.hashCode;
}
