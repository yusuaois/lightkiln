import 'dart:io';

import 'package:path/path.dart' as p;

/// Writes a new file into a folder of the user (an export, a merge result) and never replaces an
/// existing one.
///
/// When the name is taken it tries `_1`, `_2` and so on. The name is claimed by an exclusive create
/// (`O_EXCL`) rather than a check before writing, so concurrent jobs and other programs cannot
/// collide. [AtomicFile] does not fit: its rename replaces files, and Android media folders refuse
/// the `.tmp-…` extension.
class NewFile {
  NewFile._();

  /// Claims `<base>.<extension>` or the next free name, lets [write] fill it and returns the file
  /// used.
  ///
  /// [extension] may be empty. When [write] fails, the claimed file is deleted and the error
  /// rethrown. [isTaken] adds a condition for names that count as taken.
  static Future<File> create({
    required String dir,
    required String base,
    required String extension,
    required Future<void> Function(File file) write,
    Future<bool> Function(String path)? isTaken,
  }) async {
    final file = await _claim(dir, base, extension, isTaken);
    try {
      await write(file);
    } catch (_) {
      try {
        await file.delete();
      } catch (_) {}
      rethrow;
    }
    return file;
  }

  static Future<File> _claim(
    String dir,
    String base,
    String extension,
    Future<bool> Function(String path)? isTaken,
  ) async {
    final suffix = extension.isEmpty ? '' : '.$extension';
    for (var n = 0; ; n++) {
      final file = File(p.join(dir, '$base${n == 0 ? '' : '_$n'}$suffix'));
      if (await isTaken?.call(file.path) ?? false) continue;
      try {
        return await file.create(exclusive: true);
      } on PathExistsException {
        continue;
      } on FileSystemException {
        // For a folder of that name some platforms throw another exception. If nothing is there,
        // the write really failed.
        if (await FileSystemEntity.type(file.path) == FileSystemEntityType.notFound) rethrow;
      }
    }
  }
}
