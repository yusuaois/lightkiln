import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 换了版本以后第一次打开：趁新版本还没有动，把设置和预设抄一份到应用数据文件夹的 `backups/<时间>_<原来的版本>/`，
/// 留最近三份。
///
/// 设置写成 Windows、Linux 上 `shared_preferences.json` 的格式，应用关着时拿它盖掉原来的就是恢复；预设把 `presets/`
/// 里的拷回去
class UpgradeBackup {
  static const _versionKey = 'upgrade_backup_version';
  static const _kept = 3;

  /// 在读设置、释放自带的预设之前调用。没有做成不拦着启动，下次再来
  static Future<void> run() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = (await PackageInfo.fromPlatform()).version;
      final previous = prefs.getString(_versionKey);
      if (previous == current) return;
      final settings = {for (final key in prefs.getKeys()) 'flutter.$key': prefs.get(key)};
      final presets = await _presets();
      // 都没有：刚装上的
      if (settings.isNotEmpty || presets != null) await _write(settings, presets, previous ?? 'old');
      await prefs.setString(_versionKey, current);
    } catch (e) {
      debugPrint('[UpgradeBackup] $e');
    }
  }

  static Future<void> _write(Map<String, Object?> settings, Directory? presets, String previous) async {
    final root = Directory(p.join((await getApplicationSupportDirectory()).path, 'backups'));
    final time = DateTime.now().toIso8601String().substring(0, 19).replaceAll(RegExp('[-:]'), '').replaceAll('T', '-');
    final target = Directory(p.join(root.path, '${time}_$previous'));
    try {
      await Directory(p.join(target.path, 'presets')).create(recursive: true);
      await File(p.join(target.path, 'shared_preferences.json')).writeAsString(jsonEncode(settings));
      if (presets != null) {
        await for (final f in presets.list()) {
          if (f is File) await f.copy(p.join(target.path, 'presets', p.basename(f.path)));
        }
      }
    } catch (_) {
      // 只抄了一半的不留
      if (await target.exists()) await target.delete(recursive: true);
      rethrow;
    }

    final all = [
      await for (final d in root.list())
        if (d is Directory) d.path,
    ]..sort();
    for (final old in all.take(all.length > _kept ? all.length - _kept : 0)) {
      await Directory(old).delete(recursive: true);
    }
  }

  static Future<Directory?> _presets() async {
    try {
      final presets = Directory(p.join((await getApplicationDocumentsDirectory()).path, 'presets'));
      return await presets.exists() ? presets : null;
    } on MissingPlatformDirectoryException {
      return null; // 有的 Linux 上没有「文档」文件夹
    }
  }
}
