import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../services/app/update_download.dart';
import '../../services/app/update_service.dart';
import '../../state/update_state.dart';
import 'app_exit_guard.dart';
import 'changelog_dialog.dart';

/// 首页下方的那一个：贴底的提示条要知道它在哪里，好让到它上面
final startPageUpdateNotice = GlobalKey();

/// 更新走到哪一步、能做什么：首页和「关于」里同一块
class UpdateNotice extends ConsumerWidget {
  const UpdateNotice({super.key, this.margin = EdgeInsets.zero});

  /// 有内容时四周留的空；没有时不占地方
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(updateProvider.notifier);
    Widget openPage(UpdateInfo info, {bool primary = false}) =>
        _action('updateOpenPage', () => _open(info.releaseUrl), primary: primary);

    final (title, detail, progress, actions) = switch (ref.watch(updateProvider)) {
      UpdateNone() => (null, null, null, const <Widget>[]),
      UpdateFound(:final info, :final asset, :final installs) => (
        tr('updateAvailable', args: [info.latestVersion]),
        _whatsNew(context, info.latestVersion, notes: info.body, size: asset?.size),
        null,
        [
          _action('updateIgnore', notifier.skip),
          _action('updateLater', notifier.later),
          switch (asset) {
            null => openPage(info, primary: true),
            _ when installs => _action('updateNow', notifier.download, primary: true),
            _ => _action('updateDownload', () => _open(asset.url), primary: true),
          },
        ],
      ),
      UpdateDownloading(:final info, :final asset, :final received) => (
        tr('updateDownloading', args: [info.latestVersion]),
        _hint('${received ~/ _mb} / ${_megabytes(asset.size)}'),
        received / asset.size,
        [_action('cancel', notifier.cancel)],
      ),
      UpdateReady(:final info, :final installsOnExit) => (
        tr('updateReady', args: [info.latestVersion]),
        installsOnExit ? _hint(tr('updateReadyHint')) : _whatsNew(context, info.latestVersion, notes: info.body),
        null,
        [_action('updateRestart', () => AppExitGuard.restartToUpdate(context, ref), primary: true)],
      ),
      UpdateFailed(:final info, :final problem) => (
        tr(switch (problem) {
          UpdateProblem.download => 'updateFailed',
          UpdateProblem.mismatch => 'updateMismatch',
          UpdateProblem.diskFull => 'updateDiskFull',
          UpdateProblem.install => 'updateInstallFailed',
        }),
        null,
        null,
        [openPage(info), _action('updateRetry', notifier.download, primary: true)],
      ),
      UpdateDone(:final version) => (
        tr('updateDone', args: [version]),
        _whatsNew(context, version),
        null,
        [_action('close', notifier.later)],
      ),
    };
    if (title == null) return const SizedBox.shrink();
    return Container(
      margin: margin,
      padding: const EdgeInsets.fromLTRB(AppSpacing.lg, AppSpacing.md, AppSpacing.sm, AppSpacing.xs),
      decoration: BoxDecoration(color: AppColors.raised, borderRadius: BorderRadius.circular(AppRadii.card)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: AppTypography.title.copyWith(color: AppColors.text)),
          if (detail != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: detail,
            ),
          if (progress != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.md, right: AppSpacing.sm),
              child: LinearProgressIndicator(value: progress, minHeight: 4, borderRadius: BorderRadius.circular(2)),
            ),
          const SizedBox(height: AppSpacing.xs),
          Align(
            alignment: Alignment.centerRight,
            child: Wrap(spacing: AppSpacing.xs, alignment: WrapAlignment.end, children: actions),
          ),
        ],
      ),
    );
  }

  Widget _hint(String text) => Text(
    text,
    style: AppTypography.label.copyWith(color: AppColors.text2, fontFeatures: const [FontFeature.tabularFigures()]),
  );

  Widget _whatsNew(BuildContext context, String version, {String? notes, int? size}) => Wrap(
    children: [
      if (size != null) _hint('${_megabytes(size)} · '),
      InkWell(
        onTap: () => showDialog<void>(
          context: context,
          builder: (_) => ChangelogDialog(version: version, notes: notes),
        ),
        child: Text(
          tr('updateWhatsNew'),
          style: AppTypography.label.copyWith(
            color: AppColors.text2,
            decoration: TextDecoration.underline,
            decorationColor: AppColors.outline,
          ),
        ),
      ),
    ],
  );

  Widget _action(String key, VoidCallback onPressed, {bool primary = false}) => TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: primary ? null : AppColors.text2,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
    ),
    child: Text(tr(key)),
  );

  static Future<void> _open(String url) => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);

  static const _mb = 1000 * 1000;
  static String _megabytes(int bytes) => '${(bytes / _mb).round()} MB';
}
