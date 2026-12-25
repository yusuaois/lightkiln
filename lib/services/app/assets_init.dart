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

/// 目标目录里的文件归谁
enum AssetsOwner {
  /// 整个目录是 app 自己的：同名的盖掉，自带清单里没有的删掉
  app,

  /// 目录里也有用户的文件：只动「我们放下的、之后没有人改过」的
  user,
}

/// 把打包的 assets 按 app 版本释放到可写目录：首次启动和升级时做一次，版本没变就跳过
///
/// 用户的目录（[AssetsOwner.user]）里，放下过的文件连同内容的 sha256 记在偏好里
/// （换行按 LF 算：同一个文件在 Windows 上打包时可能是 CRLF）。每个自带的文件：
/// - 目录里没有：放下，记下
/// - 内容和现在自带的一样：只记下
/// - 内容和记录一样（我们放的，没有人改过）：换成新的，记下
/// - 其余（用户改过，或者没有记录而内容不同）：不动，不记
///
/// 自带清单里没有的文件，只有记录里有、内容也没变过的才删。
///
/// 开始记录之前的版本放下的，靠调用方给的那一份认（[releaseIfNeeded] 的 `releasedBeforeRecords`）
class AssetsInit {
  /// 检查 app 版本，变了就把 [assetPrefix] 下匹配 [fileExtension] 的文件释放到 [targetDirPath]。
  ///
  /// [deletedBasenames]（不带扩展名）是用户删掉或者改过名的，不再放。
  /// [releasedBeforeRecords]（文件名 → sha256）是开始记录之前放下过的内容：偏好里还没有记录时拿它当记录。
  /// [onReleased] 在释放之后、版本号记下之前调用：中途被结束时，下次启动会连它一起重来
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
    // 旧版本用的键是 assets_init_version_<namespace>：不读也不改。装回旧版本时，它看到的还是
    // 自己的版本号，就不会按旧规则清目录
    final versionKey = 'assets_release_version_$namespace';
    final currentVersion = (await PackageInfo.fromPlatform()).version;
    if (prefs.getString(versionKey) == currentVersion) return ReleaseResult.skipped;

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

  /// 打包的清单里 [assetPrefix] 下的文件名（不带扩展名）
  static Future<Set<String>> bundledBasenames({required String assetPrefix, required String fileExtension}) async => {
    for (final filename in (await _bundled(assetPrefix, fileExtension)).keys) p.basenameWithoutExtension(filename),
  };

  /// 文件名 → 资源的键
  static Future<Map<String, String>> _bundled(String assetPrefix, String fileExtension) async {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    return {
      for (final key in manifest.listAssets())
        if (key.startsWith(assetPrefix) && key.endsWith(fileExtension)) p.basename(key): key,
    };
  }

  /// 用户删掉或者改名了 [filename]：去掉它的记录，升级时不再当成我们放的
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

  /// [hashes]：放下过的文件的记录，照放下、删掉的改好
  static Future<void> _releaseAmongUserFiles(
    Map<String, String> hashes,
    Map<String, String> assets,
    String dir,
    String extension,
    Set<String> deletedBasenames,
  ) async {
    // 不分大小写：用户的 warm 换掉了自带的 Warm，再删掉，名单里记的是 warm
    final deleted = {for (final name in deletedBasenames) name.toLowerCase()};

    for (final MapEntry(key: filename, value: assetKey) in assets.entries) {
      if (deleted.contains(p.basenameWithoutExtension(filename).toLowerCase())) continue;
      try {
        final bytes = await _loadAsset(assetKey);
        final shipped = _hash(bytes);
        // 有没有只问这一个路径，不拿目录列表比名字：Windows 不分大小写，
        // 往 Warm.xmp 写会写进用户的 warm.xmp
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

    // 不再自带的：没有人改过的删掉，其余的从此是用户的。
    // 和自带清单只差大小写的不算「不再自带」：在 Windows 上那是同一个文件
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

  /// 内容的 sha256，`\r\n` 当成 `\n`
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
    final raw = prefs.getString(_hashesKey(namespace));
    if (raw == null) return {};
    try {
      return Map<String, String>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return {};
    }
  }

  static Future<void> _saveHashes(SharedPreferences prefs, String namespace, Map<String, String> hashes) =>
      prefs.setString(_hashesKey(namespace), jsonEncode(hashes));
}

enum ReleaseResult { released, skipped }
