import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/constants/app_info.dart';
import 'update_http.dart';

/// 发布页上的一个文件
class UpdateAsset {
  final String name;
  final String url;
  final int size;

  /// GitHub 上传时算的 SHA-256（十六进制小写）；没有的不能在应用里装
  final String? sha256;

  const UpdateAsset({required this.name, required this.url, required this.size, this.sha256});
}

class UpdateInfo {
  final String latestVersion; // 2.6.3
  final String tagName; // v2.6.3
  final String releaseUrl;
  final String body;
  final List<UpdateAsset> assets;
  final bool hasUpdate;

  const UpdateInfo({
    required this.latestVersion,
    required this.tagName,
    required this.releaseUrl,
    required this.body,
    required this.assets,
    required this.hasUpdate,
  });
}

/// 这一份应用是怎么装上的，决定更新时拿哪个文件、谁来装
enum InstallKind { windows, macos, android, appImage, deb, tarGz }

/// [executable]：正在跑的程序；[environment]：AppImage 的运行时会设 `APPIMAGE`、`APPDIR`，从它里面打开的别的程序
/// 也看得到，所以还要看程序在不在 `APPDIR` 里
InstallKind? installKindOf({
  required String os,
  required String executable,
  required Map<String, String> environment,
}) {
  switch (os) {
    case 'windows':
      return InstallKind.windows;
    case 'macos':
      return InstallKind.macos;
    case 'android':
      return InstallKind.android;
    case 'linux':
      final mount = environment['APPDIR'] ?? '';
      if ((environment['APPIMAGE'] ?? '').isNotEmpty && mount.isNotEmpty && executable.startsWith('$mount/')) {
        return InstallKind.appImage;
      }
      return executable.startsWith('/opt/e4pix/') ? InstallKind.deb : InstallKind.tarGz;
  }
  return null;
}

/// 给这一份应用的文件；发布里没有合适的返回 null。[abi]：安卓设备自己的架构，没有单独给它的包就用通用的。
///
/// 只认名字的结尾，整个结尾都要对上。已经装出去的版本改不了这张表：每一种包以后一直叫这个名字，
/// 别的架构的包另起名字（不以这些结尾收尾），否则旧版本会把它当成自己的装上
UpdateAsset? pickAsset(List<UpdateAsset> assets, InstallKind kind, {String? abi}) {
  final endings = switch (kind) {
    InstallKind.windows => const ['_windows_setup.exe'],
    InstallKind.macos => const ['_macos.dmg'],
    InstallKind.appImage => const ['_linux_appimage.appimage'],
    InstallKind.deb => const ['_linux_amd64.deb'],
    InstallKind.tarGz => const ['_linux_portable.tar.gz'],
    InstallKind.android => [if (abi != null) '_android_${abi.toLowerCase()}.apk', '_android_universal.apk'],
  };
  for (final ending in endings) {
    for (final a in assets) {
      if (a.name.toLowerCase().endsWith(ending)) return a;
    }
  }
  return null;
}

class UpdateService {
  static const _ignoredKey = 'update_ignored_version';

  static Future<void> ignoreVersion(String v) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_ignoredKey, v);
  }

  static Future<String?> ignoredVersion() async {
    final p = await SharedPreferences.getInstance();
    return p.getString(_ignoredKey);
  }

  static Future<UpdateInfo?> check() async {
    debugPrint('[UpdateService] Checking for updates...');
    final resp = await withSystemProxy(
      () => http.get(
        Uri.parse(AppInfo.latestReleaseApi),
        headers: {'Accept': 'application/vnd.github+json'},
      ),
    ).timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      debugPrint('[UpdateService] API returned ${resp.statusCode}');
      return null;
    }

    final json =
        jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    final info = await PackageInfo.fromPlatform();
    return parseRelease(json, current: info.version); // 如 2.6.3
  }

  /// GitHub 的 release → 更新信息；没有版本号的返回 null。哪一项不是该有的样子就当它没有：只要读得出版本号，
  /// 就说得出有新版本
  static UpdateInfo? parseRelease(Map<String, dynamic> json, {required String current}) {
    final tag = _text(json['tag_name']);
    final latest = tag.startsWith('v') ? tag.substring(1) : tag;
    if (latest.isEmpty) return null;

    final rawBody = _text(json['body']);
    final sepIdx = rawBody.indexOf('---');
    final body = sepIdx >= 0
        ? rawBody.substring(0, sepIdx).trimRight()
        : rawBody.trimRight();

    final page = _text(json['html_url']);
    final assets = json['assets'];
    return UpdateInfo(
      latestVersion: latest,
      tagName: tag,
      releaseUrl: _isWebAddress(page) ? page : AppInfo.releasesUrl,
      body: body,
      assets: [
        if (assets is List)
          for (final a in assets)
            if (a is Map<String, dynamic>) ?_asset(a),
      ],
      hasUpdate: isNewer(latest, current),
    );
  }

  static String _text(Object? value) => value is String ? value : '';

  static bool _isWebAddress(String url) {
    final scheme = Uri.tryParse(url)?.scheme;
    return scheme == 'https' || AppInfo.testRelease && scheme == 'http';
  }

  /// 文件名要拿来当路径、网址要拿来下载：不像样的不要
  static UpdateAsset? _asset(Map<String, dynamic> m) {
    final name = _text(m['name']);
    final url = _text(m['browser_download_url']);
    final size = m['size'];
    if (!RegExp(r'^\w[\w.+-]*$').hasMatch(name) || !_isWebAddress(url)) return null;
    return UpdateAsset(
      name: name,
      url: url,
      size: size is int ? size : 0,
      sha256: RegExp(r'^sha256:([0-9a-f]{64})$').firstMatch('${m['digest']}')?.group(1),
    );
  }

  /// 版本号 [a] 比 [b] 新：先比数字，一样时正式版比带 `-rc.1` 的新。`+97` 不比
  static bool isNewer(String a, String b) {
    a = a.split('+').first;
    b = b.split('+').first;
    List<int> parse(String v) => v.split('-').first.split('.').map((s) => int.tryParse(s.trim()) ?? 0).toList();

    final pa = parse(a), pb = parse(b);
    final len = pa.length > pb.length ? pa.length : pb.length;
    for (int i = 0; i < len; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x > y;
    }
    return b.contains('-') && !a.contains('-');
  }
}
