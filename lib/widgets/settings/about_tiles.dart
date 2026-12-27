import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart' as url_launcher;

import '../../core/constants/app_info.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../screens/feedback_screen.dart';
import '../../services/lens/lensfun_database.dart';
import '../../services/lens/lensfun_update_service.dart';
import '../../state/providers.dart';
import '../app/changelog_dialog.dart';
import '../app/update_notice.dart';

class AboutTiles extends StatelessWidget {
  final BorderRadius? tileBorderRadius;
  const AboutTiles({super.key, this.tileBorderRadius});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<PackageInfo>(
      future: PackageInfo.fromPlatform(),
      builder: (ctx, snap) {
        final ver = snap.data?.version ?? '...';
        return Column(
          children: [
            _VersionTile(version: ver),
            const UpdateNotice(margin: EdgeInsets.symmetric(horizontal: AppSpacing.lg)),
            const _UpdateCheckTile(),
            const LensfunDatabaseTile(),
            const _LensfunAutoUpdateTile(),
            _LicensesTile(version: ver),
            const _TourTile(),
            const _FeedbackTile(),
            ListTile(
              shape: tileBorderRadius != null
                  ? RoundedRectangleBorder(borderRadius: tileBorderRadius!)
                  : null,
              leading: const Icon(Icons.code, size: 20),
              title: Text(tr("projectUrl"), style: AppTypography.title),
              subtitle: Text(
                AppInfo.repoDisplay,
                style: AppTypography.label.copyWith(
                  color: AppColors.text3,
                ),
              ),
              trailing: const Icon(Icons.open_in_new, size: 14),
              onTap: () {
                url_launcher.launchUrl(Uri.parse(AppInfo.repoUrl));
              },
            ),
          ],
        );
      },
    );
  }
}

class _TourTile extends ConsumerWidget {
  const _TourTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) => ListTile(
    leading: const Icon(Icons.explore_outlined, size: 20),
    title: Text(tr('tour'), style: AppTypography.title),
    trailing: const Icon(Icons.arrow_forward_ios, size: 14),
    onTap: () {
      Navigator.of(context).popUntil((route) => route.isFirst);
      ref.read(tourSeenProvider.notifier).set(false);
    },
  );
}

class _FeedbackTile extends StatelessWidget {
  const _FeedbackTile();

  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.feedback_outlined, size: 20),
    title: Text(tr('feedback'), style: AppTypography.title),
    trailing: const Icon(Icons.arrow_forward_ios, size: 14),
    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FeedbackScreen())),
  );
}

// ---- Version (tap to check for updates, long press for release notes) ----

class _VersionTile extends ConsumerStatefulWidget {
  final String version;
  const _VersionTile({required this.version});

  @override
  ConsumerState<_VersionTile> createState() => _VersionTileState();
}

class _VersionTileState extends ConsumerState<_VersionTile> {
  bool _busy = false;

  Future<void> _check() async {
    setState(() => _busy = true);
    final result = await ref.read(updateProvider.notifier).check();
    if (!mounted) return;
    setState(() => _busy = false);
    final message = switch (result) {
      UpdateCheck.failed => 'updateCheckFailed',
      UpdateCheck.upToDate => 'updateUpToDate',
      UpdateCheck.found => null, // The block below shows it.
    };
    if (message != null) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr(message))));
  }

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.info_outline, size: 20),
      title: Text(tr("version"), style: AppTypography.title),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            widget.version,
            style: AppTypography.label.copyWith(
              fontFamily: 'monospace',
              color: AppColors.text2,
            ),
          ),
          const SizedBox(width: 4),
          _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.arrow_forward_ios, size: 14),
        ],
      ),
      onTap: _busy ? null : _check,
      onLongPress: () {
        showDialog(
          context: context,
          builder: (_) => ChangelogDialog(version: widget.version),
        );
      },
    );
  }
}

class _UpdateCheckTile extends ConsumerWidget {
  const _UpdateCheckTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SwitchListTile(
      key: const ValueKey('settingsUpdateCheck'),
      secondary: const Icon(Icons.update, size: 20),
      title: Text(tr('settingsUpdateCheck'), style: AppTypography.title),
      subtitle: Text(
        tr('settingsUpdateCheckHint'),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
      value: ref.watch(updateCheckOnStartProvider),
      onChanged: (v) => ref.read(updateCheckOnStartProvider.notifier).set(v),
    );
  }
}

// ---- Lensfun database ----

class LensfunDatabaseTile extends StatefulWidget {
  const LensfunDatabaseTile({super.key});

  @override
  State<LensfunDatabaseTile> createState() => _LensfunDatabaseTileState();
}

class _LensfunDatabaseTileState extends State<LensfunDatabaseTile> {
  bool _busy = false;
  String? _sha;

  @override
  void initState() {
    super.initState();
    _loadSha();
  }

  Future<void> _loadSha() async {
    final sha = await LensfunUpdateService.localSha();
    if (mounted) setState(() => _sha = sha);
  }

  Future<void> _check() async {
    setState(() => _busy = true);
    try {
      final latest = await LensfunUpdateService.fetchLatestSha();
      if (latest == null) {
        debugPrint('[LensfunDB] Manual check: fetchLatestSha returned null');
        _showSnack(tr("updateCheckFailed"));
        return;
      }
      // Unpacking the bundled database clears this record: wait for it before reading.
      await LensfunDatabase.instance.ensureReleased();
      final local = await LensfunUpdateService.localSha();
      debugPrint(
        '[LensfunDB] Manual check: latest SHA=$latest, local SHA=${local ?? "none"}',
      );
      if (latest == local) {
        debugPrint('[LensfunDB] Manual check: already up to date');
        _showSnack(tr("lensfunUpToDate"));
        return;
      }
      debugPrint('[LensfunDB] Manual check: downloading $latest');
      final ok = await LensfunUpdateService.downloadAndExtract(latest);
      if (ok) {
        LensfunDatabase.instance.invalidate();
        if (mounted) setState(() => _sha = latest);
        debugPrint('[LensfunDB] Manual check: updated to $latest');
        _showSnack(tr("lensfunUpdated"));
      } else {
        debugPrint('[LensfunDB] Manual check: downloadAndExtract failed');
        _showSnack(tr("updateCheckFailed"));
      }
    } catch (e) {
      debugPrint('[LensfunDB] Manual check error: $e');
      _showSnack(tr("updateCheckFailed"));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// When this page was left during the download, the result is shown on the current one.
  late ScaffoldMessengerState _messenger;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _messenger = ScaffoldMessenger.of(context);
  }

  void _showSnack(String msg) => _messenger.showSnackBar(SnackBar(content: Text(msg)));

  @override
  Widget build(BuildContext context) {
    final shortSha = _sha != null && _sha!.length >= 7
        ? _sha!.substring(0, 7)
        : (_sha ?? '--');
    return ListTile(
      leading: const Icon(Icons.camera_alt_outlined, size: 20),
      title: Text(tr("lensfunDatabase"), style: AppTypography.title),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            shortSha,
            style: AppTypography.label.copyWith(
              fontFamily: 'monospace',
              color: AppColors.text2,
            ),
          ),
          const SizedBox(width: 4),
          _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.arrow_forward_ios, size: 14),
        ],
      ),
      onTap: _busy ? null : _check,
    );
  }
}

class _LensfunAutoUpdateTile extends ConsumerWidget {
  const _LensfunAutoUpdateTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SwitchListTile(
      key: const ValueKey('settingsLensfunAutoUpdate'),
      secondary: const Icon(Icons.sync, size: 20),
      title: Text(tr('lensfunAutoUpdate'), style: AppTypography.title),
      subtitle: Text(
        tr('lensfunAutoUpdateHint'),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
      value: ref.watch(lensfunAutoUpdateProvider),
      onChanged: (v) => ref.read(lensfunAutoUpdateProvider.notifier).set(v),
    );
  }
}

// ---- Open-source licenses ----

class _LicensesTile extends StatelessWidget {
  final String version;
  const _LicensesTile({required this.version});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      key: const ValueKey('settingsLicenses'),
      leading: const Icon(Icons.description_outlined, size: 20),
      title: Text(tr('licenses'), style: AppTypography.title),
      trailing: const Icon(Icons.arrow_forward_ios, size: 14),
      onTap: () => showLicensePage(context: context, applicationName: 'Lightkiln', applicationVersion: version),
    );
  }
}
