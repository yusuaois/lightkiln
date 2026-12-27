import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app/update_download.dart';
import '../services/app/update_installer.dart';
import '../services/app/update_service.dart';
import '../services/debug/error_log.dart';
import '../services/debug/file_facts.dart';
import 'app_settings_state.dart';

/// Progress of an update.
sealed class UpdateState {
  const UpdateState();
}

/// Nothing to report: not checked, check failed, up to date, or version skipped.
final class UpdateNone extends UpdateState {
  const UpdateNone();
}

/// A new version. [asset] is null when the release has no file for this system, only the release
/// page. [installs]: it can be downloaded and installed in the app.
final class UpdateFound extends UpdateState {
  const UpdateFound(this.info, this.asset, {required this.installs});
  final UpdateInfo info;
  final UpdateAsset? asset;
  final bool installs;
}

final class UpdateDownloading extends UpdateState {
  const UpdateDownloading(this.info, this.asset, this.received);
  final UpdateInfo info;
  final UpdateAsset asset;
  final int received;
}

/// Downloaded and verified.
final class UpdateReady extends UpdateState {
  const UpdateReady(this.info, this.asset, {required this.installsOnExit});
  final UpdateInfo info;
  final UpdateAsset asset;

  /// Whether it is also installed on a normal exit, without "Restart and update".
  final bool installsOnExit;
}

final class UpdateFailed extends UpdateState {
  const UpdateFailed(this.info, this.asset, this.problem);
  final UpdateInfo info;
  final UpdateAsset asset;
  final UpdateProblem problem;
}

/// First start after an update.
final class UpdateDone extends UpdateState {
  const UpdateDone(this.version);
  final String version;
}

/// Result of a check.
enum UpdateCheck { failed, upToDate, found }

/// How this copy of the app installs updates, null when the user has to download them.
final updateInstallerProvider = Provider<UpdateInstaller?>((ref) => platformInstaller());

/// Folder for downloads.
final updateFolderProvider = FutureProvider<Directory>((ref) => updateFolder());

final updateProvider = NotifierProvider<UpdateNotifier, UpdateState>(UpdateNotifier.new);

/// Whether to show a dot on "Settings" and on the menu that contains it.
final updateDotProvider = Provider<bool>(
  (ref) => switch (ref.watch(updateProvider)) {
    UpdateFound() || UpdateReady() || UpdateFailed() => true,
    _ => false,
  },
);

class UpdateNotifier extends Notifier<UpdateState> {
  static const _versionKey = 'app_version';
  static const _installingKey = 'update_installing_version';

  Completer<void>? _cancel;

  @override
  UpdateState build() {
    ref.onDispose(_stop);
    return const UpdateNone();
  }

  Future<UpdateDownloader> get _downloader async => UpdateDownloader(await ref.read(updateFolderProvider.future));

  /// Runs once at startup: reports a finished or failed update, then checks for a new version.
  Future<void> start() async {
    String? tried;
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = (await PackageInfo.fromPlatform()).version;
      final last = prefs.getString(_versionKey);
      tried = prefs.getString(_installingKey);
      if (last != current) await prefs.setString(_versionKey, current);
      if (tried != null) await prefs.remove(_installingKey);
      if (last != null && last != current) debugPrint('[Update] this is $current, the last run was $last');
      if (!ref.mounted) return;
      if (tried != null) await _logInstallation(tried, worked: tried == current);
      if (!ref.mounted) return;
      if (last != null && UpdateService.isNewer(current, last)) {
        state = UpdateDone(current);
        await (await _downloader).keepOnly(null);
      }
    } catch (e) {
      debugPrint('[Update] previous version unknown: $e');
    }
    if (ref.mounted && ref.read(updateCheckOnStartProvider)) await _check(automatic: true, tried: tried);
  }

  Future<void> _logInstallation(String version, {required bool worked}) async {
    final log = await readSetupLog(await ref.read(updateFolderProvider.future));
    debugPrint(
      '[Update] ${worked ? 'installed' : 'failed to install'} $version'
      '${log == null ? '' : ', log of the setup program:\n$log'}',
    );
  }

  /// A check by the user also reports a skipped version.
  Future<UpdateCheck> check() => _check(automatic: false);

  Future<UpdateCheck> _check({required bool automatic, String? tried}) async {
    try {
      final info = await UpdateService.check();
      if (info == null || !ref.mounted) return UpdateCheck.failed;
      if (state is UpdateDownloading) return UpdateCheck.found;

      if (!info.hasUpdate) {
        debugPrint('[Update] up to date, the latest version is ${info.latestVersion}');
        await (await _downloader).keepOnly(null);
        if (ref.mounted && state is! UpdateDone) state = const UpdateNone();
        return UpdateCheck.upToDate;
      }
      if (automatic && await UpdateService.ignoredVersion() == info.latestVersion) {
        debugPrint('[Update] ${info.latestVersion} is available, but was skipped');
        return UpdateCheck.found;
      }

      final installer = ref.read(updateInstallerProvider);
      final kind = installer?.kind ?? currentInstallKind();
      final asset = kind == null ? null : pickAsset(info.assets, kind, abi: await installer?.abi());
      final installs = asset?.sha256 != null && installer != null && await installer.canInstall();
      final downloader = await _downloader;
      await downloader.keepOnly(installs ? asset : null);
      final ready = installs && await UpdateDownloader.isIntact(downloader.file(asset!), asset);
      debugPrint(
        '[Update] ${info.latestVersion} is available: ${[
          asset == null ? 'no file for ${kind?.name}' : '${asset.name}, ${bytesForLog(asset.size)}',
          if (asset != null && !installs) 'cannot be installed in the app',
          if (ready) 'downloaded already',
        ].join(', ')}',
      );
      if (!ref.mounted) return UpdateCheck.failed;
      state = switch (ready) {
        true when tried == info.latestVersion => UpdateFailed(info, asset!, UpdateProblem.install),
        true => _ready(info, asset!),
        // Windows where the app cannot install (folder not writable): link the release page, which
        // has the portable package.
        false => UpdateFound(info, installs || installer == null ? asset : null, installs: installs),
      };
      return UpdateCheck.found;
    } catch (e, stack) {
      debugPrint('[Update] check failed: ${describeError(e, stack)}');
      return UpdateCheck.failed;
    }
  }

  UpdateReady _ready(UpdateInfo info, UpdateAsset asset) =>
      UpdateReady(info, asset, installsOnExit: ref.read(updateInstallerProvider)!.installsOnExit);

  /// Starts the download, also when tapped again after a failed download or installation.
  Future<void> download() async {
    final (info, asset) = switch (state) {
      UpdateFound(:final info, :final asset?, installs: true) => (info, asset),
      UpdateFailed(:final info, :final asset) => (info, asset),
      _ => (null, null),
    };
    if (info == null || asset == null) return;

    final cancel = _cancel = Completer<void>();
    state = UpdateDownloading(info, asset, 0);
    var shown = 0;
    try {
      final file = await (await _downloader).download(
        asset,
        cancelled: cancel.future,
        onProgress: (received) {
          // Update only when the change is visible.
          if (received - shown < 1000 * 1000 && received != asset.size || !ref.mounted) return;
          shown = received;
          state = UpdateDownloading(info, asset, received);
        },
      );
      if (!ref.mounted) return;
      state = file == null ? UpdateFound(info, asset, installs: true) : _ready(info, asset);
    } on UpdateException catch (e) {
      if (ref.mounted) state = UpdateFailed(info, asset, e.problem);
    } finally {
      if (_cancel == cancel) _cancel = null;
    }
  }

  void cancel() => _stop();

  void _stop() {
    final cancel = _cancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
  }

  /// Hides it until the next start.
  void later() => state = const UpdateNone();

  /// Never reports this version again.
  Future<void> skip() async {
    final found = state;
    state = const UpdateNone();
    if (found is UpdateFound) await UpdateService.ignoreVersion(found.info.latestVersion);
  }

  /// Installs the download. Returns true when the app must exit now and the installer continues.
  Future<bool> install({required bool reopen, required String language}) async {
    final ready = state;
    if (ready is! UpdateReady) return false;
    final UpdateReady(:info, :asset) = ready;
    final prefs = await SharedPreferences.getInstance();
    try {
      final package = (await _downloader).file(asset);
      if (!await UpdateDownloader.isIntact(package, asset)) {
        if (await package.exists()) await package.delete();
        throw const UpdateException(UpdateProblem.mismatch, 'changed since the download');
      }
      await prefs.setString(_installingKey, info.latestVersion);
      debugPrint('[Update] installing ${asset.name} ${reopen ? 'and starting again' : 'on exit'}');
      if (await ref.read(updateInstallerProvider)!.install(package, asset, reopen: reopen, language: language)) {
        debugPrint('[Update] closing the app for the update');
        return true;
      }
      debugPrint('[Update] installation cancelled or not allowed');
      await prefs.remove(_installingKey);
    } catch (e, stack) {
      debugPrint('[Update] installation failed: ${describeError(e, stack)}');
      await prefs.remove(_installingKey);
      final problem = e is UpdateException ? e.problem : UpdateProblem.install;
      if (ref.mounted) state = UpdateFailed(info, asset, problem);
    }
    return false;
  }
}
