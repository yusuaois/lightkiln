import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/adjustment_params.dart';
import '../../retouch/retouch_section.dart';
import '../../retouch/retouch_tool_state.dart';
import '../../state/providers.dart';
import 'develop_sections.dart';
import 'tool_icons.dart';

/// Tool panel on the right of the landscape layout.
///
/// Global sections still use parameters in the v1 shape: [params] is the `v1Global` view of the
/// document, and [onChanged] writes the global part back.
class HorizontalAdjustmentPanel extends ConsumerWidget {
  final AdjustmentParams params;
  final ValueChanged<ParamsEdit> onChanged;
  final Widget? histogramInfoCombo;
  final Widget? presetBar;
  final VoidCallback? onCurveDone;

  const HorizontalAdjustmentPanel({
    super.key,
    required this.params,
    required this.onChanged,
    this.histogramInfoCombo,
    this.presetBar,
    this.onCurveDone,
  });

  Widget _section(DevelopTool tool, WidgetRef ref) {
    final retouch = RetouchToolKind.ofTool(tool);
    if (retouch != null) return RetouchSection(tool: retouch);
    switch (tool) {
      case DevelopTool.light:
        return LightSection(
          params: params,
          onChanged: onChanged,
          curveMode: CurveMode.inline,
        );
      case DevelopTool.color:
        return WhiteBalanceColorSection(params: params, onChanged: onChanged);
      case DevelopTool.curve:
        return CurveSection(onDone: onCurveDone);
      case DevelopTool.hsl:
        return HslSection(
          bands: params.hsl,
          onChanged: (edit) => onChanged((p) => p.copyWith(hsl: edit(p.hsl))),
        );
      case DevelopTool.lut:
        return const LutSection();
      case DevelopTool.detail:
        return DetailSection(params: params, onChanged: onChanged);
      case DevelopTool.preset:
        return const PresetGrid();
      case DevelopTool.local:
        return const LocalPanel();
      case DevelopTool.dodgeBurn:
        return const PresetBrushSection(sponge: false);
      case DevelopTool.sponge:
        return const PresetBrushSection(sponge: true);
      case DevelopTool.historyRestore:
        return const HistoryRestoreSection();
      case DevelopTool.watermark:
        return const WatermarkSection();
      case DevelopTool.lens:
        return const LensSection();
      case DevelopTool.sr:
        return SrSection(params: params, onChanged: onChanged);
      default:
        return const SizedBox.shrink();
    }
  }

  /// Height of the panel below which the histogram block is hidden and the margin at the bottom is smaller.
  static const _histogramMinHeight = 240.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tool = ref.watch(developToolProvider);

    ref.listen(developToolProvider, (prev, next) {
      exitToolOnChange(ref, prev: prev, next: next);
    });

    return SizedBox(
      width: 340,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Container(
              decoration: const BoxDecoration(color: Colors.transparent),
              child: LayoutBuilder(
                builder: (context, c) => Column(
                  children: [
                    // Too low, as on a landscape phone with the keyboard up: hides the histogram
                    // block to leave room for the page being filled in. It keeps its state and
                    // comes back when the keyboard closes.
                    Offstage(offstage: c.maxHeight < _histogramMinHeight, child: _buildHistogramToggle(ref)),
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(top: 8, bottom: c.maxHeight < _histogramMinHeight ? 8 : 24),
                        child: _section(tool, ref),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          _ToolRail(
            selected: tool,
            onSelect: (t) => ref.read(developToolProvider.notifier).set(t),
            onReset: () => resetDocument(ref),
          ),
        ],
      ),
    );
  }

  Widget _buildHistogramToggle(WidgetRef ref) {
    if (histogramInfoCombo != null) {
      return Column(
        children: [
          histogramInfoCombo!,
          SizedBox(
            height: 18,
            child: Center(
              child: IconButton(
                icon: const Icon(Icons.keyboard_arrow_up, size: 16),
                tooltip: tr('collapse'),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 24, minHeight: 18),
                onPressed: () =>
                    ref.read(histogramCollapsedProvider.notifier).toggle(),
              ),
            ),
          ),
        ],
      );
    }
    return SizedBox(
      height: 18,
      child: Center(
        child: IconButton(
          icon: const Icon(Icons.keyboard_arrow_down, size: 16),
          tooltip: tr('expand'),
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 18),
          onPressed: () =>
              ref.read(histogramCollapsedProvider.notifier).toggle(),
        ),
      ),
    );
  }
}

class _ToolRail extends ConsumerWidget {
  final DevelopTool selected;
  final ValueChanged<DevelopTool> onSelect;
  final VoidCallback onReset;
  const _ToolRail({
    required this.selected,
    required this.onSelect,
    required this.onReset,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Container(
      width: AppSpacing.hitTouch,
      decoration: const BoxDecoration(color: AppColors.inset),
      child: LayoutBuilder(
        builder: (context, c) {
          final top = [
            const SizedBox(height: 8),
            _RailItem(
              icon: Icons.history,
              tooltip: tr('history'),
              onTap: () => showHistoryPanelSheet(context, ref),
            ),
            _RailItem(icon: Icons.refresh, tooltip: tr("reset"), onTap: onReset),
            const Divider(
              height: 14,
              indent: 10,
              endIndent: 10,
              color: AppColors.hairline,
            ),
          ];
          // Too low even for these, as on a landscape phone with the keyboard up: the whole rail
          // scrolls.
          if (c.maxHeight < 8 + 2 * AppSpacing.hitTouch + 14) {
            return SingleChildScrollView(child: Column(children: [...top, _buildToolItems()]));
          }
          return Column(
            children: [
              ...top,
              Expanded(child: SingleChildScrollView(child: _buildToolItems())),
            ],
          );
        },
      ),
    );
  }

  Column _buildToolItems() {
    // Same order and icons as the tabs in portrait.
    return Column(
      children: [
        for (final t in kDevelopToolOrder)
          _RailItem(
            icon: developToolIcon(t),
            tooltip: developToolTitle(t),
            selected: selected == t,
            onTap: () => onSelect(t),
          ),
        const SizedBox(height: 8),
      ],
    );
  }
}

class _RailItem extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;
  const _RailItem({
    required this.icon,
    required this.tooltip,
    this.selected = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        child: Container(
          width: AppSpacing.hitTouch,
          height: AppSpacing.hitTouch,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? primary.withValues(alpha: 0.08) : null,
            border: Border(
              left: BorderSide(color: selected ? primary : Colors.transparent, width: 2),
            ),
          ),
          child: Icon(icon, size: 20, color: selected ? primary : AppColors.text2),
        ),
      ),
    );
  }
}

