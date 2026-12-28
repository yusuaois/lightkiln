import 'package:flutter/foundation.dart';

import '../document/document.dart';
import 'export_config.dart';

enum ExportJobStatus { queued, running, cancelling, done, failed, cancelled }

/// Export job of one photo.
///
/// [document] is the document at the time of queueing; later edits do not affect the job. Null
/// exports the original. [config] is shared by the batch.
@immutable
class ExportJob {
  final String id;
  final String inputPath;
  final String displayName;
  final EditDocument? document;

  /// Whether the edit file was not read, so [document] lacks its edits.
  ///
  /// The export then reads the file itself and fails when that is impossible.
  final bool editsUnread;
  final ExportConfig config;
  final int seq;

  final ExportJobStatus status;
  final double progress; // 0-1
  final String? stage;
  final String? error;

  /// The file. Null in the photo library.
  final String? outputPath;

  /// Whether the photo was exported without a selection because the data of the selection is
  /// missing.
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
