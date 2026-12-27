import 'dart:io';
import 'dart:math';

/// Atomic writes: `<path>.tmp-<random>` in the same folder → flush → rename over the target.
///
/// - Windows: `File.rename` replaces an existing file, and readers see either the old or the new
///   content. It fails while another handle is open (virus scanner, indexer, sync client,
///   concurrent read; osError 5 / 32), so it is retried for a moment.
/// - POSIX and Android: rename(2) is atomic and ignores open handles, no retry.
/// - Read-only folder: creating the temporary file throws [FileSystemException], the original is
///   untouched.
///
/// Every failure deletes the temporary file and is rethrown.
class AtomicFile {
  AtomicFile._();

  static final _random = Random();

  /// Delays between retries of a rename or read on Windows, in milliseconds.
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

  /// Copies [src] to [dst] through a temporary file: [dst] is either complete or absent.
  static Future<void> copy(String src, String dst) async =>
      writeBytes(dst, await readBytes(src));

  /// Reads a file. Retried on Windows, where opening fails while the file is being replaced
  /// (osError 32).
  static Future<List<int>> readBytes(String path) =>
      _withWindowsRetry(() => File(path).readAsBytes());

  /// Renames within a folder. Retried on Windows, where it fails while another handle is open.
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
