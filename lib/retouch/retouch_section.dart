import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/document/document.dart';
import '../core/registry/registry.dart';
import '../core/theme/app_colors.dart';
import '../core/theme/app_typography.dart';
import '../state/providers.dart';
import '../widgets/develop/sections/local/pressure_controls.dart';
import '../widgets/develop/sections/shared.dart';
import 'retouch_tool_state.dart';

/// Panel of the retouch tools (clone stamp, healing brush, spot heal, history brush). A tool is
/// active while its page is selected in the toolbar. All strokes go to the last retouch layer.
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
    // The sample point moves with every stroke, so watch only whether there is one.
    final (hasSource, sampling) = ref.watch(retouchToolProvider.select((s) => (s.source != null, s.sampling)));
    final n = ref.read(retouchToolProvider.notifier);
    final hud = ref.read(brushHudProvider.notifier);
    final brush = ref.watch(retouchToolProvider.select((s) => s.brushOf(tool)));
    final readOnly = ref.watch(documentProvider.select((s) => s.readOnly));
    final (hintKey, radiusKey, hardnessKey) = _keys;
    final historySource = ref.watch(historyPanelProvider).brushSource;

    String hint;
    Color hintColor = AppColors.text3;
    if (tool.needsSource && hasSource && !sampling) {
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
                    isActive: sampling,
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
                tr('historyBrushSourceLabel', args: [snapshotName(historySource.snapshot, tr)]),
                style: AppTypography.caption.copyWith(color: AppColors.text2),
              ),
            ),
          const SizedBox(height: 4),
          DevelopSliderTile(
            label: tr(radiusKey),
            value: brush.radius,
            min: kRetouchRadiusMin,
            max: kRetouchRadiusMax,
            valueText: formatBrushSize(brush.radius),
            onChanged: (v) {
              n.setBrush(tool, brush.copyWith(radius: v));
              hud.size();
            },
          ),
          DevelopSliderTile(
            label: tr(hardnessKey),
            value: brush.hardness * 100,
            min: 0,
            max: 100,
            fractionDigits: 0,
            suffix: '%',
            onChanged: (v) {
              n.setBrush(tool, brush.copyWith(hardness: v / 100));
              hud.hardness();
            },
          ),
          DevelopSliderTile(
            label: tr('strokeSmoothing'),
            value: ref.watch(strokeSmoothingProvider) * 100,
            min: 0,
            max: 100,
            suffix: '%',
            resetValue: 0,
            onChanged: (v) => ref.read(strokeSmoothingProvider.notifier).set(v / 100),
          ),
          PressureControls(flow: tool.pressureFlow),
          if (!readOnly) _ClearStrokes(tool: tool),
        ],
      ),
    );
  }
}

/// Removes all strokes of this tool. Hidden when there are none.
class _ClearStrokes extends ConsumerWidget {
  final RetouchToolKind tool;
  const _ClearStrokes({required this.tool});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final any = ref.watch(
      documentProvider.select((s) => s.doc?.retouchStrokes.any((r) => r.toolId == tool.toolId) ?? false),
    );
    if (!any) return const SizedBox.shrink();
    return Padding(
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
    );
  }
}
