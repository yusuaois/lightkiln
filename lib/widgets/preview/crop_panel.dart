import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/crop_params.dart';
import '../../core/models/crop_ratio.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../core/theme/neutral_slider.dart';
import '../../state/providers.dart';
import '../../utils/signed_text.dart';
import '../develop/sections/shared.dart';

class CropPanel extends ConsumerStatefulWidget {
  const CropPanel({super.key});

  @override
  ConsumerState<CropPanel> createState() => _CropPanelState();
}

class _CropPanelState extends ConsumerState<CropPanel> {
  final ScrollController _scrollController = ScrollController();

  final _selectedChip = GlobalKey();

  @override
  void initState() {
    super.initState();
    // On narrow screens the selected chip may be out of view on the right.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final chip = _selectedChip.currentContext;
      if (chip != null) Scrollable.ensureVisible(chip, alignment: 0.5);
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.surround.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(AppRadii.control),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          // The ratios or the straighten slider get a line of their own when less than [_minChips]
          // or [_minSlider] would be left for them.
          final splitActions = c.maxWidth - textCellWidth(context, _actionsWidth) < _minChips;
          final besideIcons = c.maxWidth - textCellWidth(context, _degreesWidth);
          final splitSlider = besideIcons - 4 * _minIcon < _minSlider;
          final iconWidth = ((besideIcons - _minSlider) / 4).clamp(_minIcon, _maxIcon);
          // Dividers and icons only when there is space left after a slider of sufficient length.
          final roomy = besideIcons - 4 * _maxIcon >= 2 * _minSlider;
          final chips = _buildAspectChips();
          return Column(
            children: [
              if (splitActions) ...[
                chips,
                // In a row of their own: 40 high, and the whole row reacts to taps.
                _buildActions(40),
              ] else
                Row(
                  children: [
                    Expanded(child: chips),
                    if (roomy) _buildDivider(22) else const SizedBox(width: AppSpacing.sm),
                    _buildActions(_chipsHeight),
                  ],
                ),
              if (splitSlider) ...[
                _buildRotateButtons(iconWidth),
                _buildStraighten(),
              ] else
                Row(
                  children: [
                    _buildRotateButtons(iconWidth),
                    if (roomy) ...[
                      _buildDivider(16),
                      const Icon(Icons.straighten, size: 16, color: AppColors.text3),
                    ],
                    Expanded(child: _buildStraighten()),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }

  /// Widths of the three text buttons and of the angle, at font scale 1.
  static const _actionsWidth = 172.0;
  static const _degreesWidth = 42.0;

  /// Width of the rotate and flip buttons.
  static const _minIcon = 36.0;
  static const _maxIcon = 44.0;

  static const _minChips = 120.0;
  static const _minSlider = 110.0;

  double get _chipsHeight => 22 + MediaQuery.textScalerOf(context).scale(8);

  Widget _buildDivider(double height) => Container(
    width: 1,
    height: height,
    color: AppColors.hairline,
    margin: const EdgeInsets.symmetric(horizontal: 12),
  );

  Widget _buildAspectChips() {
    final aspect = ref.watch(cropAspectProvider);
    // Scrolls horizontally.
    return SizedBox(
      height: _chipsHeight,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: {
            PointerDeviceKind.mouse,
            PointerDeviceKind.touch,
            PointerDeviceKind.trackpad,
          },
        ),
        child: Listener(
          onPointerSignal: (signal) {
            if (signal is PointerScrollEvent) {
              final target =
                  _scrollController.offset + signal.scrollDelta.dy;
              _scrollController.jumpTo(
                target.clamp(
                  0.0,
                  _scrollController.position.maxScrollExtent,
                ),
              );
            }
          },
          child: SingleChildScrollView(
            controller: _scrollController,
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: 4,
              children: [
                for (final r in CropRatio.values)
                  _AspectChip(
                    key: r == aspect.ratio ? _selectedChip : null,
                    label: switch (r) {
                      CropRatio.free => tr('cropAspectFree'),
                      CropRatio.original => tr('cropAspectOriginal'),
                      _ => r == aspect.ratio && aspect.swapped ? '${r.h}:${r.w}' : '${r.w}:${r.h}',
                    },
                    tooltip: r == aspect.ratio && r.canSwap ? tr('cropAspectSwap') : null,
                    selected: r == aspect.ratio,
                    onTap: () => _pickRatio(r),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The three buttons keep their look. The area that reacts to taps is at least [tapHeight] high.
  Widget _buildActions(double tapHeight) {
    void reset() {
      ref.read(cropDraftProvider.notifier).update(CropParams.identity);
      ref.read(cropAspectProvider.notifier).set(CropAspect.free);
    }

    void cancel() => cancelCrop(ref);
    void apply() => commitCrop(ref);
    Widget area(VoidCallback onTap, Widget button) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: tapHeight),
        child: Center(widthFactor: 1, heightFactor: 1, child: button),
      ),
    );
    return Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 2,
      children: [
        area(reset, _buildActionButton(tr("reset"), reset)),
        area(cancel, _buildActionButton(tr("cancel"), cancel)),
        area(
          apply,
          FilledButton(
            onPressed: apply,
            style: FilledButton.styleFrom(
              minimumSize: const Size(54, 28),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              visualDensity: VisualDensity.compact,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(tr("apply"), style: AppTypography.label),
          ),
        ),
      ],
    );
  }

  Widget _buildActionButton(String label, VoidCallback onPressed) {
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: Size.zero,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Text(label, style: AppTypography.label),
    );
  }

  Widget _buildRotateButtons(double width) {
    Widget button(Widget icon, String tooltip, VoidCallback onPressed) => IconButton(
      icon: icon,
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tightFor(width: width, height: _maxIcon),
      visualDensity: VisualDensity.compact,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button(const Icon(Icons.rotate_90_degrees_ccw, size: 16), tr("rotate90CCW"), () => _turn(clockwise: false)),
        button(const Icon(Icons.rotate_90_degrees_cw, size: 16), tr("rotate90CW"), () => _turn(clockwise: true)),
        button(const Icon(Icons.flip, size: 16), tr("flipHorizontal"), _toggleFlipH),
        button(
          Transform.rotate(angle: math.pi / 2, child: const Icon(Icons.flip, size: 16)),
          tr("flipVertical"),
          _toggleFlipV,
        ),
      ],
    );
  }

  Widget _buildStraighten() {
    final draft = ref.watch(cropDraftProvider);
    return Row(
      children: [
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              // Fill from 0° to the handle.
              trackShape: const NeutralTrackShape(neutral: 0.5, inset: 8),
              overlayShape: const HitOverlayShape(hit: 40),
            ),
            child: Slider(
              min: -45,
              max: 45,
              value: draft.straighten.clamp(-45.0, 45.0),
              onChanged: (v) => ref
                  .read(cropDraftProvider.notifier)
                  .update(draft.copyWith(straighten: v)),
            ),
          ),
        ),
        SizedBox(
          width: textCellWidth(context, _degreesWidth),
          child: Text(
            '${signedText(draft.straighten, 1, plus: true)}°',
            textAlign: TextAlign.right,
            maxLines: 1,
            style: AppTypography.value.copyWith(
              color: draft.straighten.abs() < 0.05 ? AppColors.text3 : AppColors.text,
            ),
          ),
        ),
      ],
    );
  }

  /// Changes the ratio to [r] with the largest centered frame. Choosing the selected one again
  /// swaps width and height. "Free" keeps the frame.
  void _pickRatio(CropRatio r) {
    final now = ref.read(cropAspectProvider);
    final next = r == now.ratio ? now.swap : CropAspect(r);
    ref.read(cropAspectProvider.notifier).set(next);
    final source = ref.read(documentProvider).doc?.source;
    if (source == null) return;
    final draft = ref.read(cropDraftProvider);
    final photo = draft.photoAspectFor(source.width, source.height);
    final aspect = next.of(photo);
    if (aspect != null) ref.read(cropDraftProvider.notifier).update(draft.withLargestFrame(aspect, photo));
  }

  void _turn({required bool clockwise}) {
    ref.read(cropDraftProvider.notifier).update(ref.read(cropDraftProvider).turned(clockwise: clockwise));
    ref.read(cropAspectProvider.notifier).set(ref.read(cropAspectProvider).turned);
  }

  void _toggleFlipH() {
    final current = ref.read(cropDraftProvider);
    ref
        .read(cropDraftProvider.notifier)
        .update(current.copyWith(flipH: !current.flipH));
  }

  void _toggleFlipV() {
    final current = ref.read(cropDraftProvider);
    ref
        .read(cropDraftProvider.notifier)
        .update(current.copyWith(flipV: !current.flipV));
  }
}

class _AspectChip extends StatelessWidget {
  final String label;
  final String? tooltip;
  final bool selected;
  final VoidCallback onTap;

  const _AspectChip({
    super.key,
    required this.label,
    required this.tooltip,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final chip = Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: selected ? primary.withValues(alpha: 0.20) : AppColors.hairline,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: selected ? primary.withValues(alpha: 0.4) : Colors.transparent),
          ),
          child: Text(label, style: AppTypography.caption.copyWith(color: selected ? AppColors.text : AppColors.text2)),
        ),
      ),
    );
    return tooltip == null ? chip : Tooltip(message: tooltip!, child: chip);
  }
}
