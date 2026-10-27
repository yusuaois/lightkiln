import 'dart:io';
import 'dart:math';

/// 原子写：同目录写 `<path>.tmp-<随机数>` → flush → rename 覆盖目标。
///
/// 依赖的平台行为见 spike S6 和 `test/fs_rename_capability_test.dart`：
/// - Windows：`File.rename` 直接覆盖已有文件，读者只会读到完整的旧内容或新内容，
///   不需要 `ReplaceFileW`。但目标被其他句柄打开时（杀毒、索引、同步盘、并发读）
///   rename 失败（osError 5 / 32），句柄关闭后即可成功，所以这里短暂重试。
/// - POSIX / Android：rename(2) 原子替换，打开的句柄不影响，不重试。
/// - 目录不可写：创建 tmp 时就抛 [FileSystemException]，原文件不受影响。
///
/// 任何失败都删掉 tmp 后原样抛给调用方，不吞掉。
class AtomicFile {
  AtomicFile._();

  static final _random = Random();

  /// Windows 上 rename / 读取的重试间隔（总计约 1.6 秒）
  static const _renameRetryDelays = [10, 20, 40, 80, 160, 320, 500, 500];

  static Future<void> writeBytes(String path, List<int> bytes) async {
    final tmp = File(
      '$path.tmp-${_random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0')}',
    );
    try {
      final raf = await tmp.open(mode: FileMode.writeOnly);
      try {
        await raf.writeFrom(bytes);
        await raf.flush();
      } finally {
        await raf.close();
      }
      await _renameWithRetry(tmp, path);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// 把 [src] 完整复制到 [dst]（同样经 tmp + rename，[dst] 要么完整要么不存在）
  static Future<void> copy(String src, String dst) async =>
      writeBytes(dst, await readBytes(src));

  /// 读文件。Windows 上别人正在 rename 覆盖它的瞬间打开会失败（osError 32），同样重试
  static Future<List<int>> readBytes(String path) =>
      _withWindowsRetry(() => File(path).readAsBytes());

  /// 改名（同目录）。Windows 上源文件被别的句柄打开时同样重试
  static Future<void> rename(String src, String dst) =>
      _withWindowsRetry(() => File(src).rename(dst));

  static Future<void> _renameWithRetry(File tmp, String path) =>
      _withWindowsRetry(() => tmp.rename(path));

  static Future<T> _withWindowsRetry<T>(Future<T> Function() op) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await op();
      } on FileSystemException catch (e) {
        if (!Platform.isWindows ||
            e is PathNotFoundException ||
            attempt >= _renameRetryDelays.length) {
          rethrow;
        }
        await Future<void>.delayed(
          Duration(milliseconds: _renameRetryDelays[attempt]),
        );
      }
    }
  }
}
