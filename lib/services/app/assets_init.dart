import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../persistence/atomic_file.dart';

/// Who owns the files in the target folder.
enum AssetsOwner {
  /// The whole folder belongs to the app: files are overwritten, and those no longer bundled are
  /// deleted.
  app,

  /// The folder also holds files of the user: only files placed by the app and unchanged since are
  /// touched.
  user,
}

/// Copies bundled assets to a writable folder, once after each install or update.
///
/// In a folder of the user ([AssetsOwner.user]) the preferences record each file with the sha256 of
/// its content, with line ends counted as LF because the same file may be bundled with CRLF on
/// Windows. For each bundled file:
/// - not in the folder: copy and record it
/// - same content as the bundled one: record it
/// - same content as the record, so nobody changed it: replace and record it
/// - otherwise, changed by the user or different without a record: leave it alone
///
/// Files that are no longer bundled are deleted only when they are recorded and unchanged. Files
/// from versions before the records are recognized by `releasedBeforeRecords` of [releaseIfNeeded].
class AssetsInit {
  /// Copies the files below [assetPrefix] with [fileExtension] to [targetDirPath] when the version
  /// changed.
  ///
  /// [deletedBasenames] (without extension) were deleted or renamed by the user and are not placed
  /// again. [releasedBeforeRecords] (file name → sha256) stands in for the records while there are
  /// none. [onReleased] runs before the version is stored, so an interrupted run repeats it at the
  /// next start.
  static Future<ReleaseResult> releaseIfNeeded({
    required String namespace,
    required String assetPrefix,
    required String fileExtension,
    required String targetDirPath,
    required AssetsOwner owner,
    Set<String> deletedBasenames = const {},
    Map<String, String> releasedBeforeRecords = const {},
    Future<void> Function(SharedPreferences prefs)? onReleased,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    // Older versions use the key assets_init_version_<namespace>. Leave it alone: when one is
    // installed again, it sees its own version and does not clear the folder by its old rules.
    final versionKey = 'assets_release_version_$namespace';
    final currentVersion = (await PackageInfo.fromPlatform()).version;
    if (prefs.get(versionKey) == currentVersion) return ReleaseResult.skipped;

    await Directory(targetDirPath).create(recursive: true);

    final assets = await _bundled(assetPrefix, fileExtension);
    switch (owner) {
      case AssetsOwner.app:
        await _releaseOwn(assets, targetDirPath, fileExtension);
      case AssetsOwner.user:
        final hashes = prefs.containsKey(_hashesKey(namespace))
            ? _loadHashes(prefs, namespace)
            : {...releasedBeforeRecords};
        await _releaseAmongUserFiles(hashes, assets, targetDirPath, fileExtension, deletedBasenames);
        await _saveHashes(prefs, namespace, hashes);
    }

    await onReleased?.call(prefs);
    await prefs.setString(versionKey, currentVersion);
    return ReleaseResult.released;
  }

  /// Names of the bundled files below [assetPrefix], without extension.
  static Future<Set<String>> bundledBasenames({required String assetPrefix, required String fileExtension}) async => {
    for (final filename in (await _bundled(assetPrefix, fileExtension)).keys) p.basenameWithoutExtension(filename),
  };

  /// File name → asset key.
  static Future<Map<String, String>> _bundled(String assetPrefix, String fileExtension) async {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    return {
      for (final key in manifest.listAssets())
        if (key.startsWith(assetPrefix) && key.endsWith(fileExtension)) p.basename(key): key,
    };
  }

  /// Drops the record of [filename], which the user deleted or renamed. Updates then no longer
  /// treat it as a bundled file.
  static Future<void> forget({required String namespace, required String filename}) async {
    final prefs = await SharedPreferences.getInstance();
    final hashes = _loadHashes(prefs, namespace);
    if (hashes.remove(filename) != null) await _saveHashes(prefs, namespace, hashes);
  }

  static Future<void> _releaseOwn(Map<String, String> assets, String dir, String extension) async {
    for (final MapEntry(key: filename, value: assetKey) in assets.entries) {
      try {
        await AtomicFile.writeBytes(p.join(dir, filename), await _loadAsset(assetKey));
      } catch (e) {
        debugPrint('[AssetsInit] Failed to write $filename: $e');
      }
    }
    for (final file in _filesIn(dir, extension)) {
      if (assets.containsKey(p.basename(file.path))) continue;
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  /// [hashes] are the records of placed files, updated for every copy and deletion.
  static Future<void> _releaseAmongUserFiles(
    Map<String, String> hashes,
    Map<String, String> assets,
    String dir,
    String extension,
    Set<String> deletedBasenames,
  ) async {
    // Ignore case: when the user replaces the bundled Warm by warm and deletes it, the list holds
    // warm.
    final deleted = {for (final name in deletedBasenames) name.toLowerCase()};

    for (final MapEntry(key: filename, value: assetKey) in assets.entries) {
      if (deleted.contains(p.basenameWithoutExtension(filename).toLowerCase())) continue;
      try {
        final bytes = await _loadAsset(assetKey);
        final shipped = _hash(bytes);
        // Ask for this path instead of comparing listed names: Windows ignores case, and writing
        // Warm.xmp would write into the user's warm.xmp.
        final file = File(p.join(dir, filename));
        if (await file.exists()) {
          final current = _hash(await AtomicFile.readBytes(file.path));
          if (current != shipped) {
            if (current != hashes[filename]) continue;
            await AtomicFile.writeBytes(file.path, bytes);
          }
        } else {
          await AtomicFile.writeBytes(file.path, bytes);
        }
        hashes[filename] = shipped;
      } catch (e) {
        debugPrint('[AssetsInit] Failed to release $filename: $e');
      }
    }

    // No longer bundled: delete unchanged files, all others now belong to the user. A name that
    // differs only in case is still bundled, because it is the same file on Windows.
    final shippedNames = {for (final name in assets.keys) name.toLowerCase()};
    final onDisk = {for (final file in _filesIn(dir, extension)) p.basename(file.path): file};
    for (final filename in hashes.keys.toList()) {
      if (shippedNames.contains(filename.toLowerCase())) continue;
      final file = onDisk[filename];
      try {
        if (file != null && _hash(await AtomicFile.readBytes(file.path)) == hashes[filename]) await file.delete();
        hashes.remove(filename);
      } catch (e) {
        debugPrint('[AssetsInit] Failed to remove $filename: $e');
      }
    }
  }

  static Future<Uint8List> _loadAsset(String key) async {
    final data = await rootBundle.load(key);
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  static List<File> _filesIn(String dir, String extension) => [
    for (final entry in Directory(dir).listSync())
      if (entry is File && p.extension(entry.path) == extension) entry,
  ];

  /// sha256 of the content, with `\r\n` read as `\n`.
  static String _hash(List<int> bytes) {
    const cr = 0x0D, lf = 0x0A;
    final out = BytesBuilder(copy: false);
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] == cr && i + 1 < bytes.length && bytes[i + 1] == lf) continue;
      out.addByte(bytes[i]);
    }
    return sha256.convert(out.takeBytes()).toString();
  }

  static String _hashesKey(String namespace) => 'assets_release_hashes_$namespace';

  static Map<String, String> _loadHashes(SharedPreferences prefs, String namespace) {
    final raw = prefs.get(_hashesKey(namespace));
    if (raw == null) return {};
    try {
      return Map<String, String>.from(jsonDecode(raw as String) as Map);
    } catch (_) {
      return {};
    }
  }

  static Future<void> _saveHashes(SharedPreferences prefs, String namespace, Map<String, String> hashes) =>
      prefs.setString(_hashesKey(namespace), jsonEncode(hashes));
}

enum ReleaseResult { released, skipped }
