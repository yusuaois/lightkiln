import 'package:flutter/material.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';

/// 缩略图角上的格式名。只标不是 RAW 的，RAW 上什么都不画
class FormatLabel extends StatelessWidget {
  final String path;
  const FormatLabel(this.path, {super.key});

  @override
  Widget build(BuildContext context) {
    if (RawFormats.isRaw(path)) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs, vertical: 1),
      decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(2)),
      child: Text(
        RawFormats.nameOf(path),
        // 缩略图的大小不跟着系统字号变，字跟着变就压到旗标上
        textScaler: TextScaler.noScaling,
        style: AppTypography.caption.copyWith(color: AppColors.text, letterSpacing: 0.3, height: 1.1),
      ),
    );
  }
}
