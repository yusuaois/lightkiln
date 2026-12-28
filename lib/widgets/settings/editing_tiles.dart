import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../screens/keybinding_settings_screen.dart';
import '../../state/providers.dart';

class EditingTiles extends ConsumerWidget {
  final BorderRadius? tileBorderRadius;
  const EditingTiles({super.key, this.tileBorderRadius});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      children: [
        _buildPreserveHistoryTile(ref),
        _buildSidecarTile(ref),
        // Nothing in an iOS app closes it.
        if (defaultTargetPlatform != TargetPlatform.iOS) _buildExitConfirmTile(ref),
        _buildStylusModeTile(ref),
        _buildKeybindingsTile(context),
      ],
    );
  }

  Widget _buildStylusModeTile(WidgetRef ref) {
    return SwitchListTile(
      key: const ValueKey('settingsStylusMode'),
      secondary: const Icon(Icons.draw_outlined, size: 20),
      title: Text(tr('settingsStylusMode'), style: AppTypography.title),
      subtitle: Text(
        tr('settingsStylusModeHint'),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
      value: ref.watch(stylusModeProvider.select((s) => s.enabled)),
      onChanged: (v) => ref.read(stylusModeProvider.notifier).set(v),
    );
  }

  Widget _buildPreserveHistoryTile(WidgetRef ref) {
    return SwitchListTile(
      secondary: const Icon(Icons.history, size: 20),
      title: Text(
        tr("settingsPreserveHistory"),
        style: AppTypography.title,
      ),
      subtitle: Text(
        tr("settingsPreserveHistoryHint"),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
      value: ref.watch(preserveHistoryProvider),
      onChanged: (v) => ref.read(preserveHistoryProvider.notifier).set(v),
    );
  }

  Widget _buildSidecarTile(WidgetRef ref) {
    return SwitchListTile(
      secondary: const Icon(Icons.save_outlined, size: 20),
      title: Text(tr("settingsSidecar"), style: AppTypography.title),
      subtitle: Text(
        tr("settingsSidecarHint"),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
      value: ref.watch(sidecarEnabledProvider),
      onChanged: (v) => ref.read(sidecarEnabledProvider.notifier).set(v),
    );
  }

  Widget _buildExitConfirmTile(WidgetRef ref) {
    return SwitchListTile(
      secondary: const Icon(Icons.exit_to_app_outlined, size: 20),
      title: Text(tr("settingsExitConfirm"), style: AppTypography.title),
      subtitle: Text(
        tr("settingsExitConfirmHint"),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
      value: !ref.watch(skipExitConfirmProvider),
      onChanged: (v) => ref.read(skipExitConfirmProvider.notifier).set(!v),
    );
  }

  Widget _buildKeybindingsTile(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.keyboard_outlined, size: 20),
      title: Text(tr('settingsKeybindings'), style: AppTypography.title),
      subtitle: Text(
        tr('settingsKeybindingsHint'),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
      trailing: const Icon(Icons.arrow_forward_ios, size: 14),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const KeybindingSettingsScreen()),
      ),
    );
  }

}
