import 'dart:io';

import 'package:path/path.dart' as p;

/// 往用户的文件夹里写一个**新**文件（导出的图、合成的结果……）：绝不盖掉已有的。
///
/// 名字被占了就 `_1`、`_2`…… 往下排。占名字用 `O_EXCL` 创建，不先查再写：
/// 几个任务、别的程序同时往这里写也不会撞上。
///
/// 不走 [AtomicFile]：改名会盖掉已有的，Android 的相册文件夹里也建不了 `.tmp-…` 这种扩展名的文件
class NewFile {
  NewFile._();

  /// 占住 `<base>.<extension>`（或者往下排的那个），交给 [write] 写，回真正用上的文件。[extension] 可以是空的。
  /// [write] 失败时删掉占着的那个，错误原样抛出。[isTaken] 是「被占」的额外条件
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
        // 同名的是一个文件夹时，有的平台抛的不是上面那一种。查不到东西就是真的写不了
        if (await FileSystemEntity.type(file.path) == FileSystemEntityType.notFound) rethrow;
      }
    }
  }
}
