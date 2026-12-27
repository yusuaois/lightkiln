import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';

/// Background for readouts on the photo: a translucent black rounded box.
class PreviewLabel extends StatelessWidget {
  final Widget child;
  const PreviewLabel({super.key, required this.child});

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: 0.4),
      borderRadius: BorderRadius.circular(AppRadii.control),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: AppSpacing.xs),
      child: child,
    ),
  );
}
