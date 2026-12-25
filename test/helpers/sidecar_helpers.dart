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

/// 让目录 [d] 不能写入（Windows：icacls 拒绝写数据 / 追加 / 删除子项；POSIX：chmod 555）。
/// 返回解除函数；构造不出来（例如以管理员或 root 运行）时返回 null
Future<Future<void> Function()?> denyWrites(Directory d) async {
  Future<void> Function() restore;
  if (Platform.isWindows) {
    final user = Platform.environment['USERNAME'];
    if (user == null) return null;
    final r = await Process.run('icacls', [d.path, '/deny', '$user:(OI)(CI)(WD,AD,DC)']);
    if (r.exitCode != 0) return null;
    restore = () async {
      await Process.run('icacls', [d.path, '/remove:d', user]);
    };
  } else {
    final r = await Process.run('chmod', ['555', d.path]);
    if (r.exitCode != 0) return null;
    restore = () async {
      await Process.run('chmod', ['755', d.path]);
    };
  }
  try {
    File('${d.path}${Platform.pathSeparator}probe').writeAsStringSync('');
    await restore();
    return null;
  } on FileSystemException {
    return restore;
  }
}

/// 把文件夹改名，当作盘断开、接回来。返回改成了没有：Windows 上里面有文件正开着时改不了，隔 2 ms 再试，
/// 一共 [tries] 次
bool moveFolder(String from, String to, {int tries = 100}) {
  for (var i = 1; ; i++) {
    try {
      Directory(from).renameSync(to);
      return true;
    } on FileSystemException {
      if (i >= tries) return false;
      sleep(const Duration(milliseconds: 2));
    }
  }
}
