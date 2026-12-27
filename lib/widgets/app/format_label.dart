import 'package:flutter/material.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';

/// Format name in the corner of a thumbnail. Draws nothing for RAW files.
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
        // Thumbnails do not grow with the system font size, and larger text would cover the flag.
        textScaler: TextScaler.noScaling,
        style: AppTypography.caption.copyWith(color: AppColors.text, letterSpacing: 0.3, height: 1.1),
      ),
    );
  }
}
