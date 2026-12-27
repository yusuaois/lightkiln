import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/document/document.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../state/providers.dart';
import '../shared.dart';
import 'local_controls.dart';
import 'local_section.dart';

/// Range for resizing a stroke, in percent of its size when selected. The slider has a position in
/// 0–1 on a logarithmic scale, with 100 in the middle.
const int kStrokeSizeMin = 25, kStrokeSizeMax = 400;

int strokeSizeFromSlider(double t) =>
    (kStrokeSizeMin * math.pow(kStrokeSizeMax / kStrokeSizeMin, t.clamp(0.0, 1.0))).round();

/// Inverse of [strokeSizeFromSlider]. Values out of range go to the ends.
double strokeSizeToSlider(num percent) =>
    math.log(percent.clamp(kStrokeSizeMin, kStrokeSizeMax) / kStrokeSizeMin) / math.log(kStrokeSizeMax / kStrokeSizeMin);

/// Brush settings that also edit painted strokes, shared by local brushes, dodge and burn, sponge
/// and history restore.
///
/// The first row always has "Select stroke" and "Last stroke". Below it are the settings of the
/// selected stroke instead of those of the brush, or only a hint while "Select stroke" is on and
/// nothing is selected.
class StrokeAwareBrushSettings extends ConsumerWidget {
  final bool showAutoMask;
  final bool showErase;
  const StrokeAwareBrushSettings({super.key, this.showAutoMask = false, this.showErase = true});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (selected, picking) = ref.watch(strokeSelectionProvider.select((s) => (s.stroke, s.picking != null)));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _StrokePickRow(),
        if (selected != null)
          // Another stroke gets new sliders: a running drag commits on unmount and does not go on
          // with the new one.
          _SelectedStrokeControls(key: ValueKey(selected.id), selected: selected)
        else if (picking)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Text(tr('localStrokePickHint'), style: AppTypography.caption.copyWith(color: AppColors.text3)),
          )
        else
          BrushStrokeSettings(showAutoMask: showAutoMask, showErase: showErase),
      ],
    );
  }
}

/// "Select stroke" and "Last stroke". Disabled without strokes. The only part that rebuilds with
/// every stroke.
class _StrokePickRow extends ConsumerWidget {
  const _StrokePickRow();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final local = ref.watch(strokeEditLocalProvider);
    final component = ref.watch(selectedComponentIdProvider);
    final picking = ref.watch(strokeSelectionProvider.select((s) => s.picking != null));
    final (canPick, hasPrevious) = ref.watch(
      documentProvider.select((s) {
        final l = local == null ? null : s.doc?.localById(local);
        return l == null
            ? (false, false)
            : (pickableBrushes(l).isNotEmpty, previousStrokeTarget(l, component) != null);
      }),
    );
    final n = ref.read(strokeSelectionProvider.notifier);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          PillChip(
            icon: Icons.touch_app_outlined,
            label: tr('localStrokePick'),
            isActive: picking,
            onTap: picking || canPick ? n.togglePicking : null,
          ),
          PillChip(
            icon: Icons.skip_previous_outlined,
            label: tr('localStrokePrevious'),
            isActive: false,
            onTap: hasPrevious ? n.selectPrevious : null,
          ),
        ],
      ),
    );
  }
}

/// Settings of the selected stroke: delete, done, size, hardness and flow. Reads its values from
/// the document, and clamps those outside the slider range for display only.
///
/// A stroke that was just selected scrolls the panel until the whole block is in view. The panel
/// stays where it is when it already was.
class _SelectedStrokeControls extends ConsumerStatefulWidget {
  final SelectedStroke selected;
  const _SelectedStrokeControls({super.key, required this.selected});

  @override
  ConsumerState<_SelectedStrokeControls> createState() => _SelectedStrokeControlsState();
}

class _SelectedStrokeControlsState extends ConsumerState<_SelectedStrokeControls> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.findRenderObject()?.showOnScreen(
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final (:local, :component, :id, radius: _) = selected;
    final now = ref.watch(
      documentProvider.select((s) {
        final c = s.doc?.localById(local)?.componentById(component);
        final stroke = c is BrushComponent ? c.strokeById(id) : null;
        return stroke == null
            ? null
            : (radius: stroke.radius, hardness: stroke.hardness, flow: stroke.opacity, erase: stroke.mode == StrokeMode.erase);
      }),
    );
    if (now == null) return const SizedBox.shrink();
    final actions = LocalAdjustmentActions(ref);
    void edit(Stroke Function(Stroke s) f) => actions.editStroke(local, component, id, f);
    String percent(double v) => (v * 100).round().toString();
    final size = (now.radius / selected.radius * 100).round().clamp(kStrokeSizeMin, kStrokeSizeMax);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  tr(now.erase ? 'localStrokeSelectedErase' : 'localStrokeSelected'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.label.copyWith(color: AppColors.text2),
                ),
              ),
              const SizedBox(width: 8),
              PillChip(
                icon: Icons.delete_outline,
                label: tr('delete'),
                isActive: false,
                onTap: () => actions.deleteStroke(local, component, id),
              ),
              const SizedBox(width: 8),
              PillChip(
                icon: Icons.check,
                label: tr('done'),
                isActive: false,
                onTap: ref.read(strokeSelectionProvider.notifier).close,
              ),
            ],
          ),
        ),
        MiniSlider(
          label: tr('localStrokeSize'),
          value: strokeSizeToSlider(size),
          min: 0,
          max: 1,
          neutral: 0.5,
          formatter: (_) => '$size%',
          onChanged: (t) => edit((s) => s.copyWith(radius: selected.radius * (strokeSizeFromSlider(t) / 100))),
        ),
        MiniSlider(
          label: tr('localBrushHardness'),
          value: now.hardness.clamp(0.0, 1.0),
          min: 0,
          max: 1,
          formatter: percent,
          onChanged: (v) => edit((s) => s.copyWith(hardness: (v * 100).round() / 100)),
        ),
        MiniSlider(
          label: tr('localBrushFlow'),
          value: now.flow.clamp(0.05, 1.0),
          min: 0.05,
          max: 1.0,
          formatter: percent,
          onChanged: (v) => edit((s) => s.copyWith(opacity: (v * 100).round() / 100)),
        ),
      ],
    );
  }
}
