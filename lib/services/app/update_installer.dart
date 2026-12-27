import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'update_download.dart';
import 'update_service.dart';

/// 把下载好的装上。装不上时抛出 [UpdateException]，旧版照样能用
abstract interface class UpdateInstaller {
  InstallKind get kind;

  /// 设备自己的架构；只有安卓分
  Future<String?> abi();

  /// 这里能不能在应用里装；不能的由用户自己下载
  Future<bool> canInstall();

  /// 不点「重启并更新」，正常退出时也能装
  bool get installsOnExit;

  /// [reopen]：装完重新打开。返回 true：应用退出以后才接着装，现在就要退
  Future<bool> install(File package, UpdateAsset asset, {required bool reopen, required String language});
}

/// 这一份应用用哪一种；不能在应用里装的返回 null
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
  final probe = File(p.join(folder, '.e4pix-update-$pid'));
  try {
    await probe.writeAsBytes(const []);
    await probe.delete();
    return true;
  } on FileSystemException {
    return false;
  }
}

/// 交给安装程序（windows/installer/e4pix.iss）：它等应用退出，换好文件，没换成就换回来
class WindowsInstaller implements UpdateInstaller {
  const WindowsInstaller(this.folder, {this.start = Process.start});

  /// 应用所在的文件夹
  final String folder;

  @visibleForTesting
  final Future<Process> Function(String, List<String>, {String? workingDirectory, ProcessStartMode mode}) start;

  @override
  InstallKind get kind => InstallKind.windows;

  @override
  Future<String?> abi() async => null;

  @override
  bool get installsOnExit => true;

  /// 打包时放进去的清单：安装程序靠它知道哪些是旧版的文件。自己编译的没有
  @override
  Future<bool> canInstall() async =>
      await File(p.join(folder, 'e4pix-files.txt')).exists() && await _isWritable(folder);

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

/// 换掉 AppImage 这一个文件：新的先放在旁边，核对过再改名盖上去。正在跑的还连着旧的那一份，不受影响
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
    // 指向别处的链接留着，换它指的那个文件
    final target = await File(path).resolveSymbolicLinks();
    final fresh = File('$target.new');
    try {
      await package.copy(fresh.path);
      // 真的写到盘上再改名：断电以后不会留下一个空的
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

/// 交给系统的安装服务（UpdateInstaller.kt）。装的时候系统会结束应用，装好以后发一条通知
class AndroidInstaller implements UpdateInstaller {
  const AndroidInstaller();

  static const _channel = MethodChannel('e4pix/update');

  @override
  InstallKind get kind => InstallKind.android;

  @override
  Future<String?> abi() async => (await DeviceInfoPlugin().androidInfo).supportedAbis.firstOrNull;

  @override
  bool get installsOnExit => false;

  @override
  Future<bool> canInstall() async => true;

  /// 用户没有允许「安装未知应用」、在系统的确认框里点了取消时返回 false，什么都没有变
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

/// 下载的放在这里
Future<Directory> updateFolder() async => Directory(p.join((await getApplicationCacheDirectory()).path, 'update'));
