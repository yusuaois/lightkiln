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
import 'local_view.dart';
import 'stroke_edit_controls.dart';
import 'preset_brush_section.dart';

/// Page of the history restore tool: its items, the effect of the selected one and the brush
/// settings.
///
/// Shares the source with the history brush ([HistoryPanelState.brushSource]), set in the history
/// panel. For where a stroke goes see [presetStrokePlacement].
class HistoryRestoreSection extends ConsumerWidget {
  const HistoryRestoreSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = watchLocalItems(ref, (l) => isPresetLocal(l, PresetBrush.restore));
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    final source = ref.watch(historyPanelProvider.select((s) => s.brushSource));
    final selectedId = ref.watch(selectedLocalIdProvider);
    final current = items.where((l) => l.id == selectedId).firstOrNull?.id;
    final paintable = ref.watch(
      documentProvider.select(
        (s) => switch (current == null ? null : s.doc?.localById(current)?.effect) {
          HistoryRestoreEffect(:final snapshotId) => s.doc?.snapshots[snapshotId] is HistorySnapshot,
          _ => false,
        },
      ),
    );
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
            for (final item in items)
              LocalRow(
                key: ValueKey(item.id),
                index: item.index,
                isSelected: item.id == selectedId,
                readOnly: readOnly,
                onTap: () =>
                    ref.read(selectedLocalIdProvider.notifier).set(item.id == selectedId ? null : item.id),
              ),
            const SizedBox(height: AppSpacing.xs),
          ],
          const MaskOverlayToggle(),
          if (current != null) HistoryRestoreControls(id: current, readOnly: readOnly),
          const StrokeAwareBrushSettings(),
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

/// Effect controls of a history restore, on its page and on the local adjustments page: which state
/// it restores, and a choice of others. Warns when the snapshot is missing or unreadable.
/// [readOnly] only shows.
class HistoryRestoreControls extends ConsumerWidget {
  final NodeId id;
  final bool readOnly;
  const HistoryRestoreControls({super.key, required this.id, this.readOnly = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final doc = ref.watch(documentProvider.select((s) => s.doc));
    final effect = doc?.localById(id)?.effect;
    if (effect is! HistoryRestoreEffect || doc == null) return const SizedBox.shrink();
    final source = ref.watch(historyPanelProvider.select((s) => s.brushSource));
    // Choices: usable snapshots referenced in the document, and the current source even when it was
    // never painted with.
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
                    // Pad the 24 px button to the height of a tappable row.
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
                        : (snapshot) {
                            if (snapshot != null) LocalAdjustmentActions(ref).setHistorySnapshot(id, snapshot);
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
                    onPressed: () => LocalAdjustmentActions(ref).deleteLocal(id),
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

  /// Names of the snapshots. Equal names get their local time added.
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
