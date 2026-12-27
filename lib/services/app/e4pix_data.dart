import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants/lut_formats.dart';
import '../../persistence/atomic_file.dart';
import '../../utils/documents_folder.dart';

/// Takes over the data of e4pix, the name of the app up to 2.x, at the first start on Windows and
/// Linux.
///
/// Settings, presets, LUTs and watermark pictures are copied. The old files stay as they are, so
/// both versions keep working side by side. On macOS the system stores the settings, not a file of
/// the app, and Android doesn't let an app read the data of another one.
abstract final class E4pixData {
  static const _settings = 'shared_preferences.json';

  /// Folders that e4pix used, next to [getApplicationSupportDirectory]. Linux names the folder
  /// after the application id, or after the program where it can't find the id.
  static const _folders = ['com.yusuaois.e4pix', 'e4pix'];

  /// Call before anything reads or writes settings. Never throws.
  static Future<void> copy() async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    try {
      final support = await getApplicationSupportDirectory();
      final settings = p.join(support.path, _settings);
      if (await File(settings).exists()) return;
      for (final folder in _folders) {
        final old = p.join(support.parent.path, folder);
        if (!await File(p.join(old, _settings)).exists()) continue;
        await _copyFolder(p.join(old, 'luts'), p.join(support.path, 'luts'), LutFormats.isLut);
        await _copyDocuments();
        // Last: an interrupted copy starts again.
        final values = await _read(old);
        if (values != null) await AtomicFile.writeBytes(settings, utf8.encode(jsonEncode(values)));
        return;
      }
    } catch (e) {
      debugPrint('[E4pixData] cannot copy: ${e.runtimeType}');
    }
  }

  /// Presets and watermark pictures. e4pix kept the presets directly in the documents folder.
  static Future<void> _copyDocuments() async {
    final Directory old;
    try {
      old = await getApplicationDocumentsDirectory();
    } on MissingPlatformDirectoryException {
      return;
    }
    final now = (await documentsFolder()).path;
    await _copyFolder(p.join(old.path, 'presets'), p.join(now, 'presets'), (path) => path.endsWith('.xmp'));
    await _copyFolder(p.join(old.path, 'e4pix', 'custom_watermarks'), p.join(now, 'custom_watermarks'), (_) => true);
  }

  /// Copies the files that [wanted] accepts. One that is already there stays, one that can't be
  /// copied is left out.
  static Future<void> _copyFolder(String from, String to, bool Function(String path) wanted) async {
    if (!await Directory(from).exists()) return;
    await Directory(to).create(recursive: true);
    await for (final entry in Directory(from).list()) {
      if (entry is! File || !wanted(entry.path)) continue;
      final target = p.join(to, p.basename(entry.path));
      try {
        if (!await File(target).exists()) await AtomicFile.copy(entry.path, target);
      } on FileSystemException catch (e) {
        debugPrint('[E4pixData] not copied: $e');
      }
    }
  }

  /// The settings in [dir] as this version stores them, from the backup when the file is damaged.
  /// Null when neither can be read.
  ///
  /// Errors are not logged: their text can quote the settings, which contain API keys.
  static Future<Map<String, Object?>?> _read(String dir) async {
    for (final name in const [_settings, '$_settings.bak']) {
      try {
        final values = jsonDecode(utf8.decode(await AtomicFile.readBytes(p.join(dir, name)))) as Map<String, Object?>;
        return {
          for (final MapEntry(:key, :value) in values.entries)
            // The bundled presets and the lens database have to be placed in the new folders.
            if (!key.startsWith('flutter.assets_release_version_'))
              key.replaceFirst('flutter.e4pix_', 'flutter.lightkiln_'): value,
        };
      } catch (_) {}
    }
    return null;
  }
}
