import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/registry/snapshot_closure.dart';
import '../../render/thumbnail_renderer.dart';
import '../providers.dart';

/// 旧管线的历史画笔快照图像：只有旧管线的 `history_brush_layer`（测试里）还读它。
/// 5c 起 app 不再写它：历史画笔（H1）的源是文档里的快照（[HistoryPanelNotifier.brushSource]）
final historyBrushSnapshot = ValueNotifier<ui.Image?>(null);

/// 历史记录画笔和恢复历史画面共用的源：某条历史生成的快照（develop + 修饰层 + 局部调整，不含几何）。按对象认：内容
/// 改写过（[HistoryPanelNotifier.followRewrite]，`snapshotId` 不变）就是另一个源，备好的实时会话要重新备
@immutable
class HistoryBrushSource {
  /// 来自哪条历史（[DocHistoryEntry.id]）
  final int entryId;

  /// 第一笔提交时以这个 id 写进 `doc.snapshots`
  final NodeId snapshotId;
  final HistorySnapshot snapshot;

  /// [snapshot] 传递地引用的快照（从那条历史的文档里取，`snapshotClosure`）：与它一起写进文档——当前文档可能在
  /// 另一条分支上，没有这些快照
  final Map<NodeId, Snapshot> referenced;

  const HistoryBrushSource(this.entryId, this.snapshotId, this.snapshot, {this.referenced = const {}});

  /// 把快照和它引用的快照写进 [d]（用这个源的第一笔、换成它时，与那次修改是同一次编辑）。[d] 里已有的同 id 快照不换：
  /// 那一份可能更新（污点修复的写回）。都有了时返回 [d] 自己
  EditDocument writeInto(EditDocument d) {
    final add = <NodeId, Snapshot>{
      for (final e in {snapshotId: snapshot, ...referenced}.entries)
        if (!d.snapshots.containsKey(e.key)) e.key: e.value,
    };
    return add.isEmpty ? d : d.copyWith(snapshots: {...d.snapshots, ...add});
  }
}

@immutable
class HistoryPanelState {
  final HistoryBrushSource? brushSource;
  const HistoryPanelState({this.brushSource});
}

/// 历史面板的操作。条目本身就是 [DocumentState.history]（撤销栈和面板是同一个列表，§3.1.11）
class HistoryPanelNotifier extends Notifier<HistoryPanelState> {
  @override
  HistoryPanelState build() {
    // 换图：历史画笔的源属于那张图，清掉
    ref.listen(documentProvider.select((s) => s.path), (prev, next) {
      if (prev != next) state = const HistoryPanelState();
    });
    return const HistoryPanelState();
  }

  /// 跳到第 [index] 条（后面的条目保留，直到下一次新的编辑）
  void revertTo(int index) =>
      ref.read(documentProvider.notifier).jumpTo(index);

  /// 设为两种历史画笔的源：从这条历史的文档生成快照（不含几何，渲染时套用当前几何）。选中的恢复历史画面用的是别的
  /// 快照时取消选中——下一笔用这个源新建；在局部调整页上不动选中的项
  void selectBrushSource(int index) {
    final doc = ref.read(documentProvider);
    if (index < 0 || index >= doc.history.length) return;
    final entry = doc.history[index];
    final d = entry.doc;
    final existing = state.brushSource;
    if (existing != null && existing.entryId == entry.id) {
      _deselectOther(existing.snapshotId);
      return;
    }
    HistorySnapshot taken(DateTime at) => HistorySnapshot(
      label: entry.labelKeys.join(','),
      at: at,
      fromRevision: d.revision,
      develop: d.develop,
      retouch: d.retouch,
      locals: d.locals,
    );
    // 快照里只有比它早的引用才用得上：一定晚于它引用的那些（时钟往回调过、文档在时钟快的设备上改过时，它们可能比现在晚）
    var at = DateTime.now().toUtc();
    final referenced = d.snapshotClosure(taken(at));
    for (final s in referenced.values.whereType<HistorySnapshot>()) {
      final after = s.at.add(const Duration(milliseconds: 1));
      if (after.isAfter(at)) at = after;
    }
    final source = HistoryBrushSource(entry.id, NodeId.generate(NodeId.snapshot), taken(at), referenced: referenced);
    state = HistoryPanelState(brushSource: source);
    _deselectOther(source.snapshotId);
  }

  /// 历史刚用 [f] 不进历史地改写过（`DocumentNotifier.rewriteHistory`，[moved] 是它给的）：源是其中一条的拷贝，内容
  /// 照样改写，指着那一条现在的 id。`snapshotId` 不变；内容和 id 都没变时源还是原来的对象
  void followRewrite(EditDocument Function(EditDocument d) f, Map<int, int> moved) {
    final s = state.brushSource, doc = ref.read(documentProvider).doc;
    if (s == null || doc == null) return;
    final held = EditDocument(source: doc.source, snapshots: {s.snapshotId: s.snapshot, ...s.referenced});
    final next = f(held);
    final entryId = moved[s.entryId] ?? s.entryId;
    if (identical(next, held) && entryId == s.entryId) return;
    state = HistoryPanelState(
      brushSource: HistoryBrushSource(
        entryId,
        s.snapshotId,
        next.snapshots[s.snapshotId]! as HistorySnapshot,
        referenced: {for (final id in s.referenced.keys) id: next.snapshots[id]!},
      ),
    );
  }

  void _deselectOther(NodeId source) {
    if (ref.read(developToolProvider) == DevelopTool.local) return;
    final effect = ref.read(selectedLocalProvider)?.effect;
    if (effect is HistoryRestoreEffect && effect.snapshotId != source) {
      ref.read(selectedLocalIdProvider.notifier).set(null);
    }
  }

  void clearBrushSource() => state = const HistoryPanelState();

  /// 清空当前图的历史（只留当前版本）和它们的缩略图
  void clear() {
    ref.read(documentProvider.notifier).clearHistory();
    ref.read(thumbnailRendererProvider.notifier).removeNamespace('history');
    state = const HistoryPanelState();
  }
}

final historyPanelProvider =
    NotifierProvider<HistoryPanelNotifier, HistoryPanelState>(
      HistoryPanelNotifier.new,
    );
