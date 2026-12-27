import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'update_download.dart';
import 'update_service.dart';

/// Installs a downloaded update. Throws [UpdateException] on failure, and the old version keeps
/// working.
abstract interface class UpdateInstaller {
  InstallKind get kind;

  /// Architecture of the device, only on Android.
  Future<String?> abi();

  /// Whether updates can be installed from the app. Otherwise the user downloads them.
  Future<bool> canInstall();

  /// Whether an update can also be installed at a normal exit, without "Restart and update".
  bool get installsOnExit;

  /// Installs [package] and with [reopen] opens the app again. Returns true when the install
  /// continues after the app exits, so it must exit now.
  Future<bool> install(File package, UpdateAsset asset, {required bool reopen, required String language});
}

/// Installer for this copy of the app, null when it cannot update itself.
UpdateInstaller? platformInstaller() => switch (currentInstallKind()) {
  InstallKind.windows => WindowsInstaller(p.dirname(Platform.resolvedExecutable)),
  InstallKind.appImage => AppImageInstaller(Platform.environment['APPIMAGE']!),
  InstallKind.android => const AndroidInstaller(),
  _ => null,
};

InstallKind? currentInstallKind() => installKindOf(
  os: Platform.operatingSystem,
  executable: Platform.resolvedExecutable,
  environment: Platform.environment,
);

Future<bool> _isWritable(String folder) async {
  final probe = File(p.join(folder, '.lightkiln-update-$pid'));
  try {
    await probe.writeAsBytes(const []);
    await probe.delete();
    return true;
  } on FileSystemException {
    return false;
  }
}

/// Starts the setup program (windows/installer/lightkiln.iss). It waits for the app to exit, replaces
/// the files, and restores them on failure.
class WindowsInstaller implements UpdateInstaller {
  const WindowsInstaller(this.folder, {this.start = Process.start});

  /// Folder of the app.
  final String folder;

  @visibleForTesting
  final Future<Process> Function(String, List<String>, {String? workingDirectory, ProcessStartMode mode}) start;

  @override
  InstallKind get kind => InstallKind.windows;

  @override
  Future<String?> abi() async => null;

  @override
  bool get installsOnExit => true;

  /// Needs the file list made when packaging, from which the setup program knows the old files.
  /// Local builds have none.
  @override
  Future<bool> canInstall() async =>
      await File(p.join(folder, 'lightkiln-files.txt')).exists() && await _isWritable(folder);

  @override
  Future<bool> install(File package, UpdateAsset asset, {required bool reopen, required String language}) async {
    final cache = package.parent.parent.path;
    await start(
      package.path,
      [
        ...reopen ? const ['/SILENT', '/UPDATE=1'] : const ['/VERYSILENT', '/SUPPRESSMSGBOXES', '/UPDATE=quiet'],
        '/DIR=$folder',
        '/LANG=${language == 'zh' ? 'zh' : 'en'}',
        '/LOG=${p.join(cache, 'update_install.log')}',
      ],
      workingDirectory: cache,
      mode: ProcessStartMode.detached,
    );
    return true;
  }
}

/// Replaces the AppImage file: the new one is placed next to it, checked, then renamed over it. The
/// running app keeps the old file open and is not affected.
class AppImageInstaller implements UpdateInstaller {
  const AppImageInstaller(this.path);
  final String path;

  @override
  InstallKind get kind => InstallKind.appImage;

  @override
  Future<String?> abi() async => null;

  @override
  bool get installsOnExit => true;

  @override
  Future<bool> canInstall() async => await File(path).exists() && await _isWritable(p.dirname(path));

  @override
  Future<bool> install(File package, UpdateAsset asset, {required bool reopen, required String language}) async {
    // Keep a link and replace the file it points to.
    final target = await File(path).resolveSymbolicLinks();
    final fresh = File('$target.new');
    try {
      await package.copy(fresh.path);
      // Flush to disk before renaming, or a power failure could leave an empty file.
      final written = await fresh.open(mode: FileMode.append);
      await written.flush();
      await written.close();
      if (!await UpdateDownloader.isIntact(fresh, asset)) throw const UpdateException(UpdateProblem.mismatch);
      final chmod = await Process.run('chmod', ['755', fresh.path]);
      if (chmod.exitCode != 0) throw UpdateException(UpdateProblem.install, chmod.stderr);
      await fresh.rename(target);
    } on FileSystemException catch (e) {
      throw UpdateException(UpdateProblem.install, e);
    } finally {
      if (await fresh.exists()) await fresh.delete();
    }
    if (reopen) {
      await Process.start(
        'sh',
        ['-c', r'while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec "$2"', 'sh', '$pid', path],
        workingDirectory: p.dirname(path),
        mode: ProcessStartMode.detached,
      );
    }
    return true;
  }
}

/// Uses the system's package installer (UpdateInstaller.kt). It ends the app and shows a
/// notification when done.
class AndroidInstaller implements UpdateInstaller {
  const AndroidInstaller();

  static const _channel = MethodChannel('lightkiln/update');

  @override
  InstallKind get kind => InstallKind.android;

  @override
  Future<String?> abi() async => (await DeviceInfoPlugin().androidInfo).supportedAbis.firstOrNull;

  @override
  bool get installsOnExit => false;

  @override
  Future<bool> canInstall() async => true;

  /// Returns false, with nothing changed, when the user does not allow unknown apps or cancels.
  @override
  Future<bool> install(File package, UpdateAsset asset, {required bool reopen, required String language}) async {
    try {
      await _channel.invokeMethod<void>('install', {'path': package.path});
    } on PlatformException catch (e) {
      throw UpdateException(UpdateProblem.install, e);
    }
    return false;
  }
}

/// Folder for downloads.
Future<Directory> updateFolder() async => Directory(p.join((await getApplicationCacheDirectory()).path, 'update'));
