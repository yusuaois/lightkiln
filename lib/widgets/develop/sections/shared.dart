import 'package:flutter/material.dart';
import '../../../core/constants/math_constants.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/theme/neutral_slider.dart';
import '../tracked_slider.dart';

// 通用滑块
class DevelopSliderTile extends StatelessWidget {
  final String label;
  final double value, min, max;
  final ValueChanged<double> onChanged;
  final String suffix;
  final int fractionDigits;
  final double? resetValue; // 若提供，双击重置到此值且使用该值作为"中性"判断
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
    this.resetValue,
    this.padding,
  });

  @override
  Widget build(BuildContext context) {
    final neutralValue =
        resetValue ?? (min < 0 && max > 0 ? 0.0 : (min + max) / 2);
    final isNeutral = (value - neutralValue).abs() < kParamEpsilon;
    final display = value.toStringAsFixed(fractionDigits);
    // 只有双向的参数（中性点在两端之间）带「+」
    final sign = value > 0 && min < 0 ? '+' : '';
    final span = max - min;
    // 填充的起点：给了 resetValue 用它；双向的参数从 0；单向的从最小值那一端（双击仍回到 neutralValue）
    final fillFrom = resetValue ?? (min < 0 && max > 0 ? 0.0 : min);
    final neutralAt = span > 0 ? ((fillFrom - min) / span).clamp(0.0, 1.0) : 0.0;
    final hit = AppSpacing.hitFor(Theme.of(context).platform);

    // 两行：标签和数值在上，轨道在下，行高由上面一行的字决定（上 4 + 字 + 下 28）。滑块的触控区高 [hit]、贴着行底，
    // 触屏上往上盖住标签那一截；标签的字和数值那一块叠在它上面：点字不改数值，数值双击回中性、不带动滑块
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
                      onDoubleTap: () => onChanged(neutralValue),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minWidth: 56),
                        child: Padding(
                          padding: const EdgeInsets.only(right: AppSpacing.inset),
                          child: Text(
                            '$sign$display$suffix',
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

  /// 轨道中心离行底的距离：和原来「字 + 24 高的滑块 + 下边距 4」一样
  static const _trackFromBottom = 16.0;
}

/// 编辑面板的分区标识：固定的英文大写，故意不翻译，也不进翻译文件（中文界面也显示这些）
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

/// 分区标识那一行：[title] 用 [SectionTags] 里的常量
class SectionLabel extends StatelessWidget {
  final String title;
  final Widget? trailing;
  const SectionLabel({super.key, required this.title, this.trailing});

  @override
  Widget build(BuildContext context) {
    // 一行 32 高；右边的按钮不撑高这一行（见 [SectionAction]）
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

/// 分区标题右边的小图标按钮：看得见的是 [size] 的图标，可点的区域填满标题那一行的高（触屏上不到 48）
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

/// 分区标题右边的文字按钮（自动、重置）：可点的区域填满标题那一行的高；[busy] 时转圈、不能点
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

/// 开关磁贴
///
/// 统一的开关行组件，支持两种视觉变体：
/// - [SwitchTile.tile] — 默认行式
/// - [SwitchTile.header] — 分区标题的样子，开着 / 关着文字色不同
class SwitchTile extends StatelessWidget {
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  final EdgeInsetsGeometry padding;
  final bool uppercase;
  final TextStyle? textStyle;
  final Color? activeColor;
  final Color? inactiveColor;

  const SwitchTile({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.padding = const EdgeInsets.symmetric(horizontal: AppSpacing.inset, vertical: 2),
    this.uppercase = false,
    this.textStyle,
    this.activeColor,
    this.inactiveColor,
  });

  /// 默认行式开关（原 `_SwitchTile`）
  factory SwitchTile.tile({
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
    );
  }

  /// 大写 header 开关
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
      textStyle: AppTypography.title,
      activeColor: AppColors.text,
      inactiveColor: AppColors.text2,
    );
  }

  @override
  Widget build(BuildContext context) {
    final displayLabel = uppercase ? label.toUpperCase() : label;

    TextStyle effectiveStyle = textStyle ?? AppTypography.label.copyWith(color: AppColors.text);
    if (activeColor != null || inactiveColor != null) {
      effectiveStyle = effectiveStyle.copyWith(
        color: value ? activeColor : inactiveColor,
      );
    }

    // 行高和原来一样（开关 40）；点这一行的任何地方都切换
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => onChanged(!value),
        child: Padding(
          padding: padding,
          child: Row(
            children: [
              Expanded(child: Text(displayLabel, style: effectiveStyle)),
              Switch(value: value, onChanged: onChanged, materialTapTargetSize: MaterialTapTargetSize.shrinkWrap),
            ],
          ),
        ),
      ),
    );
  }
}

/// 首帧延迟构建：首帧渲染空占位，下一帧真正构建，减少 TabBarView 或列表初始开销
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

/// 激活/非激活切换胶囊按钮
///
/// 用于二选一 / 多选一的互斥模式切换
/// 激活/非激活总开关请使用 [SwitchTile]
class PillChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool isActive;
  final VoidCallback onTap;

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
    return Material(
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
  }
}
