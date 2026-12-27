import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Copies settings and presets at the first start of another version, before that version changes
/// them.
///
/// The copy goes to `backups/<time>_<old version>/` in the data folder of the app; the last three
/// are kept. Settings use the format of `shared_preferences.json` on Windows and Linux. To restore
/// them, replace that file while the app is closed; for presets, copy `presets/` back.
class UpgradeBackup {
  static const _versionKey = 'upgrade_backup_version';
  static const _kept = 3;

  /// Call before settings are read and bundled presets are placed. A failure does not stop the
  /// start and is tried again next time.
  static Future<void> run() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = (await PackageInfo.fromPlatform()).version;
      final previous = prefs.getString(_versionKey);
      if (previous == current) return;
      final settings = {for (final key in prefs.getKeys()) 'flutter.$key': prefs.get(key)};
      final presets = await _presets();
      // Neither exists: a new installation.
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
      // Do not keep half a copy.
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
      return null; // Some Linux systems have no documents folder
    }
  }
}
