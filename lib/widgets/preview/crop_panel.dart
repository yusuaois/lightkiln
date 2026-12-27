import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/crop_params.dart';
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

  static const _aspects = <(String?, double?)>[
    (null, null),
    ('1:1', 1.0),
    ('3:2', 3 / 2),
    ('4:3', 4 / 3),
    ('5:4', 5 / 4),
    ('16:9', 16 / 9),
  ];

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final imageState = ref.watch(imageNotifierProvider).value;
    final imgW = imageState?.uiImage.width.toDouble() ?? 0;
    final imgH = imageState?.uiImage.height.toDouble() ?? 0;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.surround.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(AppRadii.control),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          // 同一行里剩给比例的不到 [_minChips]、剩给拉直滑块的不到 [_minSlider]，它就自己占一行
          final splitActions = c.maxWidth - textCellWidth(context, _actionsWidth) < _minChips;
          final besideIcons = c.maxWidth - textCellWidth(context, _degreesWidth);
          final splitSlider = besideIcons - 4 * _minIcon < _minSlider;
          final iconWidth = ((besideIcons - _minSlider) / 4).clamp(_minIcon, _maxIcon);
          // 分隔线和图标只在滑块够长之后还有富余时才有
          final roomy = besideIcons - 4 * _maxIcon >= 2 * _minSlider;
          final chips = _buildAspectChips(imgW, imgH);
          return Column(
            children: [
              if (splitActions) ...[
                chips,
                _buildActions(),
              ] else
                Row(
                  children: [
                    Expanded(child: chips),
                    if (roomy) _buildDivider(22) else const SizedBox(width: AppSpacing.sm),
                    _buildActions(),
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

  /// 三个文字按钮、度数那一格的宽（系统字号 1 倍时）
  static const _actionsWidth = 172.0;
  static const _degreesWidth = 42.0;

  /// 旋转、翻转按钮的宽
  static const _minIcon = 36.0;
  static const _maxIcon = 44.0;

  static const _minChips = 120.0;
  static const _minSlider = 110.0;

  Widget _buildDivider(double height) => Container(
    width: 1,
    height: height,
    color: AppColors.hairline,
    margin: const EdgeInsets.symmetric(horizontal: 12),
  );

  Widget _buildAspectChips(double imgW, double imgH) {
    // 可横向滑动
    return SizedBox(
      height: 22 + MediaQuery.textScalerOf(context).scale(8),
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
          child: ListView.separated(
            controller: _scrollController,
            scrollDirection: Axis.horizontal,
            itemCount: _aspects.length,
            separatorBuilder: (_, _) => const SizedBox(width: 4),
            itemBuilder: (ctx, i) {
              final entry = _aspects[i];
              return _AspectChip(
                label: entry.$1 ?? tr('cropAspectFree'),
                targetAspect: entry.$2,
                imageWidth: imgW,
                imageHeight: imgH,
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildActions() {
    return Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 2,
      children: [
        _buildActionButton(
          tr("reset"),
          () =>
              ref.read(cropDraftProvider.notifier).update(CropParams.identity),
        ),
        _buildActionButton(tr("cancel"), () => cancelCrop(ref)),
        FilledButton(
          onPressed: () => commitCrop(ref),
          style: FilledButton.styleFrom(
            minimumSize: const Size(54, 28),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(tr("apply"), style: AppTypography.label),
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
        button(const Icon(Icons.rotate_90_degrees_ccw, size: 16), tr("rotate90CCW"), () => _rotateBy(-1)),
        button(const Icon(Icons.rotate_90_degrees_cw, size: 16), tr("rotate90CW"), () => _rotateBy(1)),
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
              // 从 0° 填到把手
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

  void _rotateBy(int delta) {
    final current = ref.read(cropDraftProvider);
    final newOrientation = (current.orientation + delta) % 4;
    ref
        .read(cropDraftProvider.notifier)
        .update(current.copyWith(orientation: newOrientation));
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

class _AspectChip extends ConsumerWidget {
  final String label;
  final double? targetAspect;
  final double imageWidth;
  final double imageHeight;

  const _AspectChip({
    required this.label,
    required this.targetAspect,
    required this.imageWidth,
    required this.imageHeight,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return InkWell(
      onTap: () => _apply(ref),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: AppColors.hairline,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(label, style: AppTypography.caption),
      ),
    );
  }

  void _apply(WidgetRef ref) {
    if (targetAspect == null) return;
    if (imageWidth <= 0 || imageHeight <= 0) return;

    final draft = ref.read(cropDraftProvider);
    // 裁剪框画在转过 90° 之后的画面上
    final imgAspect = draft.orientationSwapsAxes
        ? imageHeight / imageWidth
        : imageWidth / imageHeight;
    double w, h;
    if (targetAspect! >= imgAspect) {
      w = 1.0;
      h = imgAspect / targetAspect!;
    } else {
      h = 1.0;
      w = targetAspect! / imgAspect;
    }
    ref
        .read(cropDraftProvider.notifier)
        .update(
          draft.copyWith(x: 0.5 - w / 2, y: 0.5 - h / 2, width: w, height: h),
        );
  }
}
