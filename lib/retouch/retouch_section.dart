import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/document/document.dart';
import '../core/theme/app_colors.dart';
import '../core/theme/app_typography.dart';
import '../state/providers.dart';
import '../widgets/develop/sections/local/pressure_controls.dart';
import '../widgets/develop/sections/shared.dart';
import 'retouch_tool_state.dart';

/// 修饰工具的面板（仿制 / 修复 / 污点修复 / 历史画笔）：工具栏上选中这一页就是在用这支工具。
/// 笔画都进最后一个修饰层（5c 没有修饰层列表）
class RetouchSection extends ConsumerWidget {
  final RetouchToolKind tool;
  const RetouchSection({super.key, required this.tool});

  (String hint, String radius, String hardness) get _keys => switch (tool) {
    RetouchToolKind.clone => ('spotRemoveAltHint', 'spotRemoveRadius', 'spotRemoveHardness'),
    RetouchToolKind.heal => ('healingAltHint', 'healingRadius', 'healingHardness'),
    RetouchToolKind.spotHeal => ('spotHealHint', 'spotHealRadius', 'spotHealHardness'),
    RetouchToolKind.history => ('historyBrushRetouchOnly', 'historyBrushRadius', 'historyBrushHardness'),
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(retouchToolProvider);
    final n = ref.read(retouchToolProvider.notifier);
    final brush = st.brushOf(tool);
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    final count = ref.watch(
      documentProvider.select(
        (s) => s.doc?.retouchStrokes.where((r) => r.toolId == tool.toolId).length ?? 0,
      ),
    );
    final (hintKey, radiusKey, hardnessKey) = _keys;
    final historySource = ref.watch(historyPanelProvider).brushSource;

    String hint;
    Color hintColor = AppColors.text3;
    if (tool.needsSource && st.source != null && !st.sampling) {
      hint = tr(tool == RetouchToolKind.clone ? 'spotRemoveSourceSet' : 'healingSourceSet');
      hintColor = AppColors.success;
    } else if (tool == RetouchToolKind.history && historySource == null) {
      hint = tr('historyBrushNoSource');
      hintColor = AppColors.warning;
    } else {
      hint = tr(hintKey);
    }

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionLabel(
            title: switch (tool) {
              RetouchToolKind.clone => SectionTags.cloneStamp,
              RetouchToolKind.heal => SectionTags.healingBrush,
              RetouchToolKind.spotHeal => SectionTags.spotHeal,
              RetouchToolKind.history => SectionTags.historyBrush,
            },
          ),
          if (tool.needsSource && !readOnly)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  PillChip(
                    icon: Icons.colorize_outlined,
                    label: tr(tool == RetouchToolKind.clone ? 'spotRemoveSample' : 'healingSample'),
                    isActive: st.sampling,
                    onTap: n.toggleSampling,
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(hint, style: AppTypography.caption.copyWith(color: hintColor)),
          ),
          if (tool == RetouchToolKind.history && historySource != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
              child: Text(
                tr('historyBrushSourceLabel', args: [_sourceLabel(historySource)]),
                style: AppTypography.caption.copyWith(color: AppColors.text2),
              ),
            ),
          const SizedBox(height: 4),
          DevelopSliderTile(
            label: tr(radiusKey),
            value: brush.radius * 1000,
            min: 2,
            max: 100,
            fractionDigits: 0,
            suffix: '‰',
            onChanged: (v) => n.setBrush(tool, brush.copyWith(radius: v / 1000)),
          ),
          DevelopSliderTile(
            label: tr(hardnessKey),
            value: brush.hardness * 100,
            min: 0,
            max: 100,
            fractionDigits: 0,
            suffix: '%',
            onChanged: (v) => n.setBrush(tool, brush.copyWith(hardness: v / 100)),
          ),
          PressureControls(flow: tool.pressureFlow),
          if (count > 0 && !readOnly)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () => ref.read(documentProvider.notifier).apply(
                    (d) => d.removeRetouchStrokesWhere((s) => s.toolId == tool.toolId),
                    labelKeys: [tool.titleKey],
                  ),
                  icon: const Icon(Icons.delete_outline, size: 16),
                  label: Text(tr('ClearAll')),
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.error,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static String _sourceLabel(HistoryBrushSource s) {
    final keys = s.snapshot.label.split(',').where((k) => k.isNotEmpty);
    return keys.isEmpty ? tr('historyInitial') : keys.map((k) => tr(k)).join(', ');
  }
}
