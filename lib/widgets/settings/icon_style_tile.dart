import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../state/providers.dart';
import '../app/app_icon.dart';

String iconStyleName(IconStyle style) => switch (style) {
  IconStyle.fire => tr('iconStyleFire'),
  IconStyle.terracotta => tr('iconStyleTerracotta'),
  IconStyle.navy => tr('iconStyleNavy'),
  IconStyle.celadon => tr('iconStyleCeladon'),
  IconStyle.purple => tr('iconStylePurple'),
  IconStyle.charcoal => tr('iconStyleCharcoal'),
  IconStyle.mono => tr('iconStyleMono'),
};

/// Shows the color of the app icon, and lets the user choose another one.
class IconStyleTile extends ConsumerWidget {
  const IconStyleTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = ref.watch(iconStyleProvider);
    return ListTile(
      leading: const AppIcon(size: 36),
      title: Text(tr('settingsIconStyle'), style: AppTypography.title),
      subtitle: Text(iconStyleName(style), style: AppTypography.label.copyWith(color: AppColors.text3)),
      onTap: () async {
        final messenger = ScaffoldMessenger.of(context);
        final picked = await showDialog<IconStyle>(context: context, builder: (_) => _IconStyleDialog(style));
        if (picked == null || picked == style || await ref.read(iconStyleProvider.notifier).set(picked)) return;
        messenger.showSnackBar(SnackBar(content: Text(tr('iconStyleFailed'))));
      },
    );
  }
}

class _IconStyleDialog extends StatelessWidget {
  const _IconStyleDialog(this.current);

  final IconStyle current;

  @override
  Widget build(BuildContext context) {
    const styles = IconStyle.values;
    final columns = MediaQuery.sizeOf(context).width < 480 ? 3 : 4;
    return AlertDialog(
      title: Text(tr('settingsIconStyle')),
      insetPadding: const EdgeInsets.all(AppSpacing.xxl),
      scrollable: true,
      content: SizedBox(
        width: columns * 92,
        child: Column(
          children: [
            for (var row = 0; row < styles.length; row += columns)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = row; i < row + columns; i++)
                    Expanded(child: i < styles.length ? _choice(context, styles[i]) : const SizedBox()),
                ],
              ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('cancel')))],
    );
  }

  Widget _choice(BuildContext context, IconStyle style) {
    final selected = style == current;
    return InkWell(
      borderRadius: BorderRadius.circular(AppRadii.control),
      onTap: () => Navigator.pop(context, style),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  width: 2,
                  color: selected ? Theme.of(context).colorScheme.primary : Colors.transparent,
                ),
              ),
              child: AppIcon(size: 60, style: style),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              iconStyleName(style),
              textAlign: TextAlign.center,
              style: AppTypography.label.copyWith(color: selected ? AppColors.text : AppColors.text2),
            ),
          ],
        ),
      ),
    );
  }
}
