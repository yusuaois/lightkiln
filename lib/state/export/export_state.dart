import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/document/document.dart';
import '../../core/models/export_config.dart';
import '../../core/models/export_job.dart';
import '../../core/models/tethered_shot.dart';
import '../../persistence/codec_v2/sidecar_v2.dart';
import '../providers.dart';

@immutable
class ExportSelection {
  final bool multiSelectMode;
  final Set<String> selectedPaths;

  const ExportSelection({
    this.multiSelectMode = false,
    this.selectedPaths = const {},
  });

  ExportSelection copyWith({
    bool? multiSelectMode,
    Set<String>? selectedPaths,
  }) => ExportSelection(
    multiSelectMode: multiSelectMode ?? this.multiSelectMode,
    selectedPaths: selectedPaths ?? this.selectedPaths,
  );
}

class ExportSelectionNotifier extends Notifier<ExportSelection> {
  @override
  ExportSelection build() => const ExportSelection();

  void toggleMode() {
    if (state.multiSelectMode) {
      state = const ExportSelection(); // 退出清空
    } else {
      state = state.copyWith(multiSelectMode: true);
    }
  }

  void toggleShot(String path) {
    final set = Set<String>.from(state.selectedPaths);
    if (set.contains(path)) {
      set.remove(path);
    } else {
      set.add(path);
    }
    state = state.copyWith(selectedPaths: set);
  }

  void selectAll(Iterable<String> paths) {
    state = state.copyWith(selectedPaths: paths.toSet());
  }

  /// 只留下 [keep] 的
  void retain(bool Function(String path) keep) {
    final kept = state.selectedPaths.where(keep).toSet();
    if (kept.length != state.selectedPaths.length) state = state.copyWith(selectedPaths: kept);
  }

  void clearSelection() {
    state = state.copyWith(selectedPaths: const {});
  }
}

final exportSelectionNotifierProvider =
    NotifierProvider<ExportSelectionNotifier, ExportSelection>(
      ExportSelectionNotifier.new,
    );

/// 多选模式下选中的 shot 列表
final selectedShotsProvider = Provider<List<TetheredShot>>((ref) {
  final shots = ref.watch(shotsNotifierProvider);
  final selection = ref.watch(exportSelectionNotifierProvider);
  if (selection.selectedPaths.isEmpty) return const [];
  return shots.where((s) => selection.selectedPaths.contains(s.path)).toList();
});

// 导出任务
@immutable
class ExportTask {
  final String path;
  /// null：没编辑过的图
  final EditDocument? document;
  final String filename;

  /// 多选里：文档里没有编辑，而编辑文件没有读到（读失败，或者打开自动保存之后还没轮到它）
  final bool editsUnread;
  const ExportTask({
    required this.path,
    required this.document,
    required this.filename,
    this.editsUnread = false,
  });

  /// 排进队列的任务，文档和 [editsUnread] 都是打开导出对话框那一刻的。[batchId]：每一批不同
  static List<ExportJob> toJobs(List<ExportTask> tasks, ExportConfig config, {required int batchId}) => [
    for (final (i, task) in tasks.indexed)
      ExportJob(
        id: '${batchId}_$i',
        inputPath: task.path,
        displayName: p.basename(task.path),
        document: task.document,
        editsUnread: task.editsUnread,
        config: config,
        seq: i + 1,
      ),
  ];
}

final exportTasksProvider = Provider<List<ExportTask>>((ref) {
  final selection = ref.watch(exportSelectionNotifierProvider);
  final shots = ref.watch(shotsNotifierProvider);

  if (selection.multiSelectMode && selection.selectedPaths.isNotEmpty) {
    final sidecars = ref.watch(sidecarSyncProvider);
    final autoSave = ref.watch(sidecarEnabledProvider);
    bool unread(TetheredShot s) =>
        SidecarV2.isDefaultDocument(s.document) &&
        switch (sidecars[s.path]) {
          SidecarLoadFailed() => true,
          SidecarNotLoaded() || null => autoSave,
          _ => false,
        };
    return [
      for (final s in shots)
        if (selection.selectedPaths.contains(s.path))
          ExportTask(
            path: s.path,
            document: s.document,
            filename: s.filename,
            editsUnread: unread(s),
          ),
    ];
  }

  // 单张
  final path = ref.watch(activeFilePathProvider);
  if (path == null) return const [];
  final (current, doc) = ref.watch(documentProvider.select((s) => (s.path, s.doc)));
  if (current == path) return [ExportTask(path: path, document: doc, filename: p.basename(path))];
  // 换照片时文档先换、文件后换（等 LUT 读完）：这之间用那个文件自己的文档。它刚被 RAW 顶掉时列表里没有
  return [
    for (final s in shots)
      if (s.path == path) ExportTask(path: path, document: s.document, filename: s.filename),
  ];
});
