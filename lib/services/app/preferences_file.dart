import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../persistence/atomic_file.dart';
import '../../persistence/sidecar_envelope.dart';

/// Which copy replaced settings that were damaged at this start.
@immutable
class PreferencesRepair {
  /// Whether the backup of the last start was used. False means there was none and the settings are
  /// new.
  final bool restored;

  /// Where the damaged file was moved.
  final String damagedPath;

  const PreferencesRepair({required this.restored, required this.damagedPath});
}

/// Protects the settings file on Windows and Linux.
///
/// shared_preferences keeps all settings in one JSON file and overwrites it in place. After an
/// interrupted write every read throws and the app cannot start. [repair] therefore runs before the
/// first read: a readable file is backed up, a damaged one is renamed and replaced by the backup,
/// or by nothing without one. The file holds API keys, so logs and messages never contain its
/// content.
abstract final class PreferencesFile {
  static const _name = 'shared_preferences.json';
  static const _localeKey = 'flutter.locale';

  /// Set when the settings were replaced at this start. The UI reports it once.
  static PreferencesRepair? repaired;

  /// Call before `SharedPreferences.getInstance`. Never throws.
  static Future<void> repair() async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    try {
      repaired = await repairIn((await getApplicationSupportDirectory()).path);
    } catch (e) {
      debugPrint('[Settings] cannot check the settings file: ${e.runtimeType}');
    }
  }

  @visibleForTesting
  static Future<PreferencesRepair?> repairIn(String dir) async {
    final path = p.join(dir, _name), backup = '$path.bak';
    if (!await File(path).exists()) return null;
    var bytes = await AtomicFile.readBytes(path);
    var settings = _parse(bytes);
    if (settings == null) {
      // Another window may be writing.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      bytes = await AtomicFile.readBytes(path);
      settings = _parse(bytes);
    }
    if (settings != null) {
      // One unreadable entry makes the plugin and the UI language fail as a whole, so drop only
      // that one.
      final kept = {
        for (final MapEntry(:key, :value) in settings.entries)
          if (_isSetting(value) && (key != _localeKey || value is String)) key: value,
      };
      if (kept.length != settings.length) await AtomicFile.writeBytes(path, bytes = utf8.encode(jsonEncode(kept)));
      if (!await _sameAs(backup, bytes)) await AtomicFile.writeBytes(backup, bytes);
      return null;
    }

    final damaged = await SidecarEnvelope.quarantine(path, DateTime.now());
    await _deleteOlder(damaged, path);
    final saved = await File(backup).exists() ? await AtomicFile.readBytes(backup) : null;
    final restored = saved != null && _parse(saved) != null;
    if (restored) await AtomicFile.writeBytes(path, saved);
    return PreferencesRepair(restored: restored, damagedPath: damaged);
  }

  /// Null when unreadable: empty, truncated, all zeros or not an object.
  static Map<String, Object?>? _parse(List<int> bytes) {
    try {
      return jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    } catch (_) {
      return null;
    }
  }

  /// Whether the plugin can write a value of this kind.
  static bool _isSetting(Object? v) => v is String || v is num || v is bool || v is List && v.every((e) => e is String);

  static Future<bool> _sameAs(String path, List<int> bytes) async =>
      await File(path).exists() && listEquals(await AtomicFile.readBytes(path), bytes);

  /// Keeps only the latest damaged file.
  static Future<void> _deleteOlder(String keep, String path) async {
    await for (final e in Directory(p.dirname(path)).list()) {
      final name = p.basename(e.path);
      if (e is File && name.startsWith('$_name.corrupt-') && name != p.basename(keep)) await e.delete();
    }
  }
}
