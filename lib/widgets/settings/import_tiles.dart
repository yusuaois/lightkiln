import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../state/providers.dart';

class ImportModeTiles extends ConsumerWidget {
  final BorderRadius? tileBorderRadius;
  const ImportModeTiles({super.key, this.tileBorderRadius});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(importModeProvider);
    final notifier = ref.read(importModeProvider.notifier);

    String label(ImportMode m) => switch (m) {
      ImportMode.rawPriority => tr('importModeRawPriority'),
      ImportMode.rawOnly => tr('importModeRawOnly'),
      ImportMode.all => tr('importModeAll'),
    };

    String desc(ImportMode m) => switch (m) {
      ImportMode.rawPriority => tr('importModeRawPriorityDesc'),
      ImportMode.rawOnly => tr('importModeRawOnlyDesc'),
      ImportMode.all => tr('importModeAllDesc'),
    };

    final picker = DropdownButton<ImportMode>(
      value: mode,
      items: [
        for (final m in ImportMode.values)
          DropdownMenuItem(
            value: m,
            child: Text(label(m), style: AppTypography.label),
          ),
      ],
      onChanged: (v) {
        if (v != null) notifier.set(v);
      },
    );
    // With a large system font the dropdown goes below the description, which would otherwise get
    // only a few pixels of width.
    final below = MediaQuery.textScalerOf(context).scale(10) > 13;
    final description = Text(
      desc(mode),
      style: AppTypography.label.copyWith(color: AppColors.text3),
    );
    return ListTile(
      shape: tileBorderRadius != null
          ? RoundedRectangleBorder(borderRadius: tileBorderRadius!)
          : null,
      leading: const Icon(Icons.filter_alt_outlined, size: 20),
      title: Text(tr('importMode'), style: AppTypography.title),
      subtitle: below
          ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [description, picker])
          : description,
      trailing: below ? null : picker,
    );
  }
}
