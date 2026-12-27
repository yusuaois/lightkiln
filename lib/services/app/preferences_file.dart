import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../persistence/atomic_file.dart';
import '../../persistence/sidecar_envelope.dart';

/// 设置文件坏了，这次启动换上的是哪一份
@immutable
class PreferencesRepair {
  /// 换上了上次启动时的备份；false：没有备份，从头来
  final bool restored;

  /// 坏的那份改名后的位置
  final String damagedPath;

  const PreferencesRepair({required this.restored, required this.damagedPath});
}

/// Windows、Linux 上全部设置在一个 JSON 里，shared_preferences 直接盖着写它：写到一半断电、被结束，它就是坏的，
/// 之后每次读都抛错，应用打不开。
///
/// 所以第一次读设置之前先 [repair]：读得出就另存一份备份；读不出就改名留着，换上备份，没有备份就从头来。
/// 里面有 API 密钥，日志和提示里都不写内容
abstract final class PreferencesFile {
  static const _name = 'shared_preferences.json';
  static const _localeKey = 'flutter.locale';

  /// 这次启动换过；界面出来之后提示一次
  static PreferencesRepair? repaired;

  /// 在 `SharedPreferences.getInstance` 之前调用。不抛错
  static Future<void> repair() async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    try {
      repaired = await repairIn((await getApplicationSupportDirectory()).path);
    } catch (e) {
      debugPrint('[Settings] 检查设置文件失败：${e.runtimeType}');
    }
  }

  @visibleForTesting
  static Future<PreferencesRepair?> repairIn(String dir) async {
    final path = p.join(dir, _name), backup = '$path.bak';
    if (!await File(path).exists()) return null;
    var bytes = await AtomicFile.readBytes(path);
    var settings = _parse(bytes);
    if (settings == null) {
      // 另一个窗口可能正在写
      await Future<void>.delayed(const Duration(milliseconds: 200));
      bytes = await AtomicFile.readBytes(path);
      settings = _parse(bytes);
    }
    if (settings != null) {
      // 一项读不了，插件和界面语言就全都读不了：只丢那一项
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

  /// 读不出（空的、半截的、全是 0 的、不是一个对象）时是 null
  static Map<String, Object?>? _parse(List<int> bytes) {
    try {
      return jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    } catch (_) {
      return null;
    }
  }

  /// 插件写得出来的几种值
  static bool _isSetting(Object? v) => v is String || v is num || v is bool || v is List && v.every((e) => e is String);

  static Future<bool> _sameAs(String path, List<int> bytes) async =>
      await File(path).exists() && listEquals(await AtomicFile.readBytes(path), bytes);

  /// 坏的只留最近一份
  static Future<void> _deleteOlder(String keep, String path) async {
    await for (final e in Directory(p.dirname(path)).list()) {
      final name = p.basename(e.path);
      if (e is File && name.startsWith('$_name.corrupt-') && name != p.basename(keep)) await e.delete();
    }
  }
}
