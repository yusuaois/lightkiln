import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/registry/registry.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../state/providers.dart';
import '../shared.dart';
import 'local_controls.dart';
import 'local_section.dart';
import 'preset_brush_section.dart';

/// 恢复历史画面的工具页：画出来的项、选中那一项的效果区、画笔设置。源与历史记录画笔共用
/// （[HistoryPanelState.brushSource]），在历史面板里设；一笔落在哪里见 [presetStrokePlacement]
class HistoryRestoreSection extends ConsumerWidget {
  const HistoryRestoreSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locals = ref.watch(
      documentProvider.select((s) => s.doc?.locals ?? const <LocalAdjustment>[]),
    );
    final snapshots = ref.watch(
      documentProvider.select((s) => s.doc?.snapshots ?? const <NodeId, Snapshot>{}),
    );
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    final source = ref.watch(historyPanelProvider.select((s) => s.brushSource));
    final selectedId = ref.watch(selectedLocalIdProvider);
    final items = [
      for (var i = 0; i < locals.length; i++)
        if (isPresetLocal(locals[i], PresetBrush.restore)) i,
    ];
    final current = items.map((i) => locals[i]).where((l) => l.id == selectedId).firstOrNull;
    final paintable = switch (current?.effect) {
      HistoryRestoreEffect(:final snapshotId) => snapshots[snapshotId] is HistorySnapshot,
      _ => false,
    };
    final noSource = source == null && !paintable;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel(title: SectionTags.historyRestore),
          Padding(
            padding: const EdgeInsets.fromLTRB(AppSpacing.inset, 0, AppSpacing.inset, AppSpacing.xs),
            child: Text(
              tr(noSource ? 'historyBrushNoSource' : 'historyRestoreHint'),
              style: AppTypography.caption.copyWith(color: noSource ? AppColors.warning : AppColors.text3),
            ),
          ),
          if (current == null && source != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(AppSpacing.inset, 0, AppSpacing.inset, AppSpacing.xs),
              child: Text(
                tr('historyBrushSourceLabel', args: [snapshotName(source.snapshot, tr)]),
                style: AppTypography.caption.copyWith(color: AppColors.text2),
              ),
            ),
          if (items.isNotEmpty) ...[
            for (final i in items)
              LocalRow(
                key: ValueKey(locals[i].id),
                locals: locals,
                index: i,
                isSelected: locals[i].id == selectedId,
                readOnly: readOnly,
                onTap: () => ref
                    .read(selectedLocalIdProvider.notifier)
                    .set(locals[i].id == selectedId ? null : locals[i].id),
              ),
            const SizedBox(height: AppSpacing.xs),
          ],
          const MaskOverlayToggle(),
          if (current != null) HistoryRestoreControls(local: current, readOnly: readOnly),
          const BrushStrokeSettings(showErase: true),
          Padding(
            padding: const EdgeInsets.fromLTRB(AppSpacing.inset, AppSpacing.xs, AppSpacing.inset, AppSpacing.sm),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: current == null ? null : () => ref.read(selectedLocalIdProvider.notifier).set(null),
                icon: const Icon(Icons.add, size: 16),
                label: Text(tr('localPresetNew')),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 恢复历史画面的效果区（工具页和局部调整页共用）：恢复的是哪个历史状态，可以换一个；快照缺失、读不懂时提醒，可以
/// 换一个或者删掉这一项。[readOnly]：只显示
class HistoryRestoreControls extends ConsumerWidget {
  final LocalAdjustment local;
  final bool readOnly;
  const HistoryRestoreControls({super.key, required this.local, this.readOnly = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final effect = local.effect;
    final doc = ref.watch(documentProvider.select((s) => s.doc));
    if (effect is! HistoryRestoreEffect || doc == null) return const SizedBox.shrink();
    final source = ref.watch(historyPanelProvider.select((s) => s.brushSource));
    // 可以换成的：文档里引用着的、能用的快照，加上现在的源（还没有画过的也算）
    final choices = <NodeId, HistorySnapshot>{...doc.referencedSnapshots};
    if (source != null) choices.putIfAbsent(source.snapshotId, () => source.snapshot);
    final names = _names(choices);
    final missing = doc.snapshotRefStatus(effect.snapshotId) != SnapshotRefStatus.ok;
    final style = AppTypography.label.copyWith(color: AppColors.text);
    Widget name(String s) => Text(s, maxLines: 1, overflow: TextOverflow.ellipsis);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.inset),
          child: Row(
            children: [
              Text(tr('historyRestoreState'), style: AppTypography.label.copyWith(color: AppColors.text2)),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<NodeId>(
                    value: missing ? null : effect.snapshotId,
                    hint: Text(tr('historyRestoreReplace'), style: style),
                    isExpanded: true,
                    isDense: true,
                    // 可点的一行的高：按钮自己 24，上下补齐
                    padding: EdgeInsets.symmetric(
                      vertical: (AppSpacing.hitFor(Theme.of(context).platform) - 24) / 2,
                    ),
                    alignment: AlignmentDirectional.centerEnd,
                    dropdownColor: AppColors.raised,
                    borderRadius: BorderRadius.circular(AppRadii.control),
                    style: style,
                    selectedItemBuilder: (_) => [
                      for (final id in choices.keys)
                        Align(alignment: AlignmentDirectional.centerEnd, child: name(names[id]!)),
                    ],
                    items: [
                      for (final id in choices.keys) DropdownMenuItem(value: id, child: name(names[id]!)),
                    ],
                    onChanged: readOnly || choices.isEmpty
                        ? null
                        : (id) {
                            if (id != null) LocalAdjustmentActions(ref).setHistorySnapshot(local.id, id);
                          },
                  ),
                ),
              ),
            ],
          ),
        ),
        if (missing)
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.inset, right: AppSpacing.sm),
            child: Row(
              children: [
                Expanded(child: _warning('historyRestoreMissing')),
                if (!readOnly)
                  TextButton(
                    onPressed: () => LocalAdjustmentActions(ref).deleteLocal(local.id),
                    style: TextButton.styleFrom(foregroundColor: AppColors.error, visualDensity: VisualDensity.compact),
                    child: Text(tr('delete'), style: AppTypography.caption),
                  ),
              ],
            ),
          ),
        if (missing && !readOnly && choices.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(AppSpacing.inset, 0, AppSpacing.inset, AppSpacing.xs),
            child: _warning('historyBrushNoSource'),
          ),
      ],
    );
  }

  static Widget _warning(String key) =>
      Text(tr(key), style: AppTypography.caption.copyWith(color: AppColors.warning));

  /// 每个快照显示的名字；重名的后面加上它的本地时间
  static Map<NodeId, String> _names(Map<NodeId, HistorySnapshot> snapshots) {
    final names = {for (final e in snapshots.entries) e.key: snapshotName(e.value, tr)};
    final count = <String, int>{};
    for (final n in names.values) {
      count[n] = (count[n] ?? 0) + 1;
    }
    String two(int v) => v.toString().padLeft(2, '0');
    return {
      for (final e in names.entries)
        e.key: count[e.value] == 1
            ? e.value
            : () {
                final at = snapshots[e.key]!.at.toLocal();
                return '${e.value} ${two(at.hour)}:${two(at.minute)}';
              }(),
    };
  }
}
