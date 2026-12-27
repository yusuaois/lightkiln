import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../../core/constants/math_constants.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/theme/neutral_slider.dart';
import '../../../utils/signed_text.dart';
import '../tracked_slider.dart';

// 通用滑块
class DevelopSliderTile extends StatelessWidget {
  final String label;
  final double value, min, max;
  final ValueChanged<double> onChanged;
  final String suffix;
  final int fractionDigits;
  final String? valueText; // 数值不按 [fractionDigits] 和 [suffix] 写时，写成什么
  final double? resetValue; // 双击数值回到此值，数值等于它时变灰。双向的不给是 0，单向的不给就没有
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
    // 填充的起点：中性点在两端之间就从它起，否则从最小值那一端
    final fillFrom = neutralValue != null && neutralValue < max ? neutralValue : min;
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

  /// 轨道中心离行底的距离：和原来「字 + 24 高的滑块 + 下边距 4」一样
  static const _trackFromBottom = 16.0;
}

/// 删 [name] 之前先问一句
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

/// 开关行：标签和滑块行的标签一个样子，开没开只看开关
///
/// - [SwitchTile.tile] — 默认行式
/// - [SwitchTile.header] — 上边距 8 的行（镜头页的各个校正）
class SwitchTile extends StatelessWidget {
  final String label;
  final bool value;

  /// 不给就是禁用的
  final ValueChanged<bool>? onChanged;
  final EdgeInsetsGeometry padding;

  const SwitchTile({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.padding = const EdgeInsets.symmetric(horizontal: AppSpacing.inset, vertical: 2),
  });

  /// 默认行式开关（原 `_SwitchTile`）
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

  /// 上边距 8 的开关行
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
    // 行高和原来一样（开关 40）；点这一行的任何地方都切换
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

/// 面板里标签、数值的格宽：[width] 是系统字号 1 倍时的，跟着系统字号放大
double textCellWidth(BuildContext context, double width) => width * MediaQuery.textScalerOf(context).scale(12) / 12;

/// 分段按钮里的字：一段放不下时缩小，不换行、不截断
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

  /// null：现在用不了，变淡、点不动，位置还占着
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
