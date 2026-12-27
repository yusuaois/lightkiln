import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../../core/constants/math_constants.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/theme/neutral_slider.dart';
import '../../../utils/signed_text.dart';
import '../tracked_slider.dart';

// ---- Slider ----
class DevelopSliderTile extends StatelessWidget {
  final String label;
  final double value, min, max;
  final ValueChanged<double> onChanged;
  final String suffix;
  final int fractionDigits;
  final String? valueText; // Text for the value, instead of formatting it with [fractionDigits] and [suffix].
  final double? resetValue; // Double-click on the value goes back to this one, and the text is dimmed when equal. Defaults to 0 for two-sided sliders and to none for others.
  final EdgeInsets? padding;

  const DevelopSliderTile({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.suffix = '',
    this.fractionDigits = 0,
    this.valueText,
    this.resetValue,
    this.padding,
  });

  @override
  Widget build(BuildContext context) {
    final neutralValue = resetValue ?? (min < 0 && max > 0 ? 0.0 : null);
    final isNeutral = neutralValue != null && (value - neutralValue).abs() < kParamEpsilon;
    final span = max - min;
    // Fill from the neutral value when it is between the ends, otherwise from the minimum.
    final fillFrom = neutralValue != null && neutralValue < max ? neutralValue : min;
    final neutralAt = span > 0 ? ((fillFrom - min) / span).clamp(0.0, 1.0) : 0.0;
    final hit = AppSpacing.hitFor(Theme.of(context).platform);

    // Two lines: label and value above, track below. The text sets the row height (4 + text + 28).
    //
    // The touch area of the slider is [hit] high from the bottom of the row and reaches over the
    // label on touch screens. Label and value lie on top of it: a tap on the label does not change
    // the value, and a double-click on the value resets it without moving the slider.
    return Padding(
      padding: padding ?? EdgeInsets.zero,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: hit,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackShape: NeutralTrackShape(neutral: neutralAt, centerFromBottom: _trackFromBottom),
                overlayShape: HitOverlayShape(hit: hit),
              ),
              child: TrackedSlider(
                value: value.clamp(min, max),
                min: min,
                max: max,
                onChanged: onChanged,
              ),
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(left: AppSpacing.inset, top: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: AbsorbPointer(
                          child: Text(
                            label,
                            style: AppTypography.label.copyWith(color: AppColors.text2),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onDoubleTap: neutralValue == null ? null : () => onChanged(neutralValue),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minWidth: 56),
                        child: Padding(
                          padding: const EdgeInsets.only(right: AppSpacing.inset),
                          child: Text(
                            valueText ?? '${signedText(value, fractionDigits, plus: min < 0)}$suffix',
                            textAlign: TextAlign.right,
                            style: AppTypography.value.copyWith(
                              color: isNeutral ? AppColors.text3 : AppColors.text,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 2 * _trackFromBottom - 4),
            ],
          ),
        ],
      ),
    );
  }

  /// Distance of the track center from the bottom of the row.
  static const _trackFromBottom = 16.0;
}

/// Asks before deleting [name].
Future<bool> confirmDelete(BuildContext context, {required String title, required String name}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(tr('confirmDeleteLUT', args: [name])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: AppColors.error),
            child: Text(tr('delete')),
          ),
        ],
      ),
    ) ??
    false;

/// Section tags of the edit panels: fixed English capitals, deliberately not translated and not in
/// the translation files.
class SectionTags {
  SectionTags._();

  static const light = 'LIGHT';
  static const curves = 'CURVES';
  static const whiteBalance = 'WHITE BALANCE';
  static const color = 'COLOR';
  static const hsl = 'HSL';
  static const sharpen = 'SHARPEN';
  static const denoise = 'DENOISE';
  static const grain = 'GRAIN';
  static const lens = 'LENS';
  static const perspective = 'PERSPECTIVE';
  static const local = 'LOCAL';
  static const dodgeBurn = 'DODGE & BURN';
  static const sponge = 'SPONGE';
  static const historyRestore = 'RESTORE FROM HISTORY';
  static const cloneStamp = 'CLONE STAMP';
  static const healingBrush = 'HEALING BRUSH';
  static const spotHeal = 'SPOT HEAL';
  static const historyBrush = 'HISTORY BRUSH';
  static const lut = 'LUT';
  static const preset = 'PRESET';
  static const superResolution = 'SUPER RESOLUTION';
  static const watermark = 'WATERMARK';
  static const watermarkBackground = 'BACKGROUND';
  static const watermarkLayout = 'LAYOUT';
  static const watermarkTexture = 'TEXTURE';
  static const watermarkInfoPosition = 'INFO POSITION';
  static const watermarkLogo = 'LOGO';
  static const watermarkColorMode = 'COLOR MODE';
  static const watermarkExifText = 'EXIF & TEXT';
}

/// Row with a section tag. [title] is a constant from [SectionTags].
class SectionLabel extends StatelessWidget {
  final String title;
  final Widget? trailing;
  const SectionLabel({super.key, required this.title, this.trailing});

  @override
  Widget build(BuildContext context) {
    // The row is 32 high, and the button on the right does not make it higher (see
    // [SectionAction]).
    return Padding(
      padding: const EdgeInsets.only(left: AppSpacing.inset, right: 4),
      child: SizedBox(
        height: 32,
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: AppTypography.sectionTag.copyWith(color: AppColors.text3),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// Icon button on the right of a section title. The icon has [size], and the tap target fills the
/// height of the title row (less than 48 on touch screens).
class SectionAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size;
  const SectionAction({super.key, required this.icon, required this.tooltip, required this.onPressed, this.size = 20});

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(icon, size: size),
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      constraints: const BoxConstraints.tightFor(width: 44, height: 32),
    );
  }
}

/// Text button on the right of a section title, such as "Auto" or "Reset". The tap target fills the
/// height of the title row. While [busy] it shows a spinner and is disabled.
class SectionTextAction extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final bool busy;
  const SectionTextAction({super.key, required this.label, required this.onPressed, this.busy = false});

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: busy ? null : onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(44, 32),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: AppColors.text2,
        textStyle: AppTypography.caption.copyWith(fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadii.control)),
      ),
      child: busy
          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.5))
          : Text(label),
    );
  }
}

/// Row with a switch. The label looks like that of a slider row, and only the switch shows the
/// state.
///
/// - [SwitchTile.tile]: the default row
/// - [SwitchTile.header]: a row with a top margin of 8, for the corrections on the lens page
class SwitchTile extends StatelessWidget {
  final String label;
  final bool value;

  /// Null disables the switch.
  final ValueChanged<bool>? onChanged;
  final EdgeInsetsGeometry padding;

  const SwitchTile({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.padding = const EdgeInsets.symmetric(horizontal: AppSpacing.inset, vertical: 2),
  });

  /// Default row.
  factory SwitchTile.tile({
    Key? key,
    required String label,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    return SwitchTile(
      key: key,
      label: label,
      value: value,
      onChanged: onChanged,
    );
  }

  /// Row with a top margin of 8.
  factory SwitchTile.header({
    Key? key,
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return SwitchTile(
      key: key,
      label: label,
      value: value,
      onChanged: onChanged,
      padding: const EdgeInsets.fromLTRB(AppSpacing.inset, 8, 8, 0),
    );
  }

  @override
  Widget build(BuildContext context) {
    final onChanged = this.onChanged;
    // The switch sets the row height (40), and a tap anywhere in the row toggles it.
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onChanged == null ? null : () => onChanged(!value),
        child: Padding(
          padding: padding,
          child: Row(
            children: [
              Expanded(child: Text(label, style: AppTypography.label.copyWith(color: AppColors.text2))),
              Switch(value: value, onChanged: onChanged, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap),
            ],
          ),
        ),
      ),
    );
  }
}

/// Width of label and value cells in the panels: [width] at font scale 1, growing with the system
/// font size.
double textCellWidth(BuildContext context, double width) => width * MediaQuery.textScalerOf(context).scale(12) / 12;

/// Text in a segmented button. Shrinks when it does not fit, without wrapping or truncating.
class SegmentLabel extends StatelessWidget {
  final String text;
  final TextStyle style;
  const SegmentLabel(this.text, {super.key, this.style = AppTypography.caption});

  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Text(text, maxLines: 1, softWrap: false, style: style),
  );
}

/// Shows an empty placeholder in the first frame and builds the content in the next, to make
/// TabBarView and lists open faster.
class LazyBuild extends StatefulWidget {
  final WidgetBuilder builder;
  const LazyBuild({super.key, required this.builder});

  @override
  State<LazyBuild> createState() => _LazyBuildState();
}

class _LazyBuildState extends State<LazyBuild> {
  bool _built = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _built = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_built) return const SizedBox.shrink();
    return widget.builder(context);
  }
}

/// Pill button for one of several exclusive modes. For on and off use [SwitchTile].
class PillChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool isActive;

  /// Null when not available now: dimmed and disabled, but still takes its place.
  final VoidCallback? onTap;

  const PillChip({
    super.key,
    required this.icon,
    required this.label,
    required this.isActive,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = isActive ? cs.primary : AppColors.text2;
    final chip = Material(
      color: isActive ? cs.primary.withValues(alpha: 0.20) : AppColors.inset,
      shape: StadiumBorder(
        side: BorderSide(color: isActive ? cs.primary.withValues(alpha: 0.4) : AppColors.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: 4),
              Text(label, style: AppTypography.caption.copyWith(color: fg)),
            ],
          ),
        ),
      ),
    );
    return onTap == null ? Opacity(opacity: 0.4, child: chip) : chip;
  }
}
