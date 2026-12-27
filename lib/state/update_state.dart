import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app/update_download.dart';
import '../services/app/update_installer.dart';
import '../services/app/update_service.dart';
import 'app_settings_state.dart';

/// 更新走到了哪一步
sealed class UpdateState {
  const UpdateState();
}

/// 没有可说的：没查、查不到、已经是最新的、这个版本跳过了
final class UpdateNone extends UpdateState {
  const UpdateNone();
}

/// 有新版本。[asset] 为 null：发布里没有给这里的文件，要到发布页去看。[installs]：能在应用里下载、安装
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

/// 下载好了，核对过
final class UpdateReady extends UpdateState {
  const UpdateReady(this.info, this.asset, {required this.installsOnExit});
  final UpdateInfo info;
  final UpdateAsset asset;

  /// 不点「重启并更新」，正常退出时也会装
  final bool installsOnExit;
}

final class UpdateFailed extends UpdateState {
  const UpdateFailed(this.info, this.asset, this.problem);
  final UpdateInfo info;
  final UpdateAsset asset;
  final UpdateProblem problem;
}

/// 更新以后第一次打开
final class UpdateDone extends UpdateState {
  const UpdateDone(this.version);
  final String version;
}

/// 查的结果
enum UpdateCheck { failed, upToDate, found }

/// 这一份应用用哪一种安装办法；null 是只能自己下载
final updateInstallerProvider = Provider<UpdateInstaller?>((ref) => platformInstaller());

/// 下载的放在哪里
final updateFolderProvider = FutureProvider<Directory>((ref) => updateFolder());

final updateProvider = NotifierProvider<UpdateNotifier, UpdateState>(UpdateNotifier.new);

/// 有要用户来看的：「设置」和收着它的菜单上标一个点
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

  /// 应用打开时做一次：刚更新过的说一声，上次没有装上的说一声，然后查有没有新的
  Future<void> start() async {
    String? tried;
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = (await PackageInfo.fromPlatform()).version;
      final last = prefs.getString(_versionKey);
      tried = prefs.getString(_installingKey);
      if (last != current) await prefs.setString(_versionKey, current);
      if (tried != null) await prefs.remove(_installingKey);
      if (!ref.mounted) return;
      if (last != null && UpdateService.isNewer(current, last)) {
        state = UpdateDone(current);
        await (await _downloader).keepOnly(null);
      }
    } catch (e) {
      debugPrint('[Update] 不知道上次是哪个版本：$e');
    }
    if (ref.mounted && ref.read(updateCheckOnStartProvider)) await _check(automatic: true, tried: tried);
  }

  /// 用户点了检查更新：跳过的版本也照样说
  Future<UpdateCheck> check() => _check(automatic: false);

  Future<UpdateCheck> _check({required bool automatic, String? tried}) async {
    try {
      final info = await UpdateService.check();
      if (info == null || !ref.mounted) return UpdateCheck.failed;
      if (state is UpdateDownloading) return UpdateCheck.found;

      if (!info.hasUpdate) {
        await (await _downloader).keepOnly(null);
        if (ref.mounted && state is! UpdateDone) state = const UpdateNone();
        return UpdateCheck.upToDate;
      }
      if (automatic && await UpdateService.ignoredVersion() == info.latestVersion) return UpdateCheck.found;

      final installer = ref.read(updateInstallerProvider);
      final kind = installer?.kind ?? currentInstallKind();
      final asset = kind == null ? null : pickAsset(info.assets, kind, abi: await installer?.abi());
      final installs = asset?.sha256 != null && installer != null && await installer.canInstall();
      final downloader = await _downloader;
      await downloader.keepOnly(installs ? asset : null);
      final ready = installs && await UpdateDownloader.isIntact(downloader.file(asset!), asset);
      if (!ref.mounted) return UpdateCheck.failed;
      state = switch (ready) {
        true when tried == info.latestVersion => UpdateFailed(info, asset!, UpdateProblem.install),
        true => _ready(info, asset!),
        // 应用里装不了的 Windows（文件夹不能写）给发布页：那里还有便携包
        false => UpdateFound(info, installs || installer == null ? asset : null, installs: installs),
      };
      return UpdateCheck.found;
    } catch (e) {
      debugPrint('[Update] 没有查成：$e');
      return UpdateCheck.failed;
    }
  }

  UpdateReady _ready(UpdateInfo info, UpdateAsset asset) =>
      UpdateReady(info, asset, installsOnExit: ref.read(updateInstallerProvider)!.installsOnExit);

  /// 开始下载；没下载成、没装上以后再点也是它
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
          // 界面上看得出变化才说
          if (received - shown < 1000 * 1000 && received != asset.size || !ref.mounted) return;
          shown = received;
          state = UpdateDownloading(info, asset, received);
        },
      );
      if (!ref.mounted) return;
      state = file == null ? UpdateFound(info, asset, installs: true) : _ready(info, asset);
    } on UpdateException catch (e) {
      debugPrint('[Update] 没有下载成：$e');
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

  /// 收起来；下次打开应用再说
  void later() => state = const UpdateNone();

  /// 这个版本不再说
  Future<void> skip() async {
    final found = state;
    state = const UpdateNone();
    if (found is UpdateFound) await UpdateService.ignoreVersion(found.info.latestVersion);
  }

  /// 装上下载好的。返回 true：应用现在就要退出，后面的由安装程序接着做
  Future<bool> install({required bool reopen, required String language}) async {
    final ready = state;
    if (ready is! UpdateReady) return false;
    final UpdateReady(:info, :asset) = ready;
    final prefs = await SharedPreferences.getInstance();
    try {
      final package = (await _downloader).file(asset);
      if (!await UpdateDownloader.isIntact(package, asset)) {
        if (await package.exists()) await package.delete();
        throw const UpdateException(UpdateProblem.mismatch);
      }
      await prefs.setString(_installingKey, info.latestVersion);
      if (await ref.read(updateInstallerProvider)!.install(package, asset, reopen: reopen, language: language)) {
        return true;
      }
      await prefs.remove(_installingKey);
    } catch (e) {
      debugPrint('[Update] 没有装上：$e');
      await prefs.remove(_installingKey);
      final problem = e is UpdateException ? e.problem : UpdateProblem.install;
      if (ref.mounted) state = UpdateFailed(info, asset, problem);
    }
    return false;
  }
}
