// sidecar 测试共用

import 'dart:io';

/// 让 [path] 暂时读不出：Windows 上加独占字节锁（另一个句柄读会失败，
/// 与同步盘、杀毒软件占用文件相同），POSIX 上 chmod 000。返回解除函数；
/// 构造不出来（例如以 root 运行）时返回 null
Future<Future<void> Function()?> lockForRead(String path) async {
  if (Platform.isWindows) {
    final raf = await File(path).open(mode: FileMode.append);
    await raf.lock(FileLock.exclusive);
    return () async {
      await raf.unlock();
      await raf.close();
    };
  }
  await Process.run('chmod', ['000', path]);
  Future<void> restore() async {
    await Process.run('chmod', ['644', path]);
  }

  try {
    File(path).readAsBytesSync();
    await restore();
    return null;
  } on FileSystemException {
    return restore;
  }
}
