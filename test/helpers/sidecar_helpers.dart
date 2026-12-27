// Helpers for the sidecar tests.

import 'dart:io';

/// Makes [path] unreadable for a while: an exclusive byte lock on Windows (reading through another
/// handle fails, as when a sync client or virus scanner holds the file), chmod 000 on POSIX.
///
/// Returns a function that undoes it, or null when it cannot be set up, for example when running as
/// root.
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

/// Makes the directory [d] unwritable (icacls denies writing data, appending and deleting children
/// on Windows; chmod 555 on POSIX).
///
/// Returns a function that undoes it, or null when it cannot be set up, for example when running as
/// administrator or root.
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

/// Renames a folder to simulate a drive that is disconnected and reconnected.
///
/// Returns whether it was renamed. Windows refuses while a file inside is open, so this tries up to
/// [tries] times, 2 ms apart.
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
