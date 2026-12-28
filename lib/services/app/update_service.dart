import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/constants/app_info.dart';
import 'update_http.dart';

/// A file of a release.
class UpdateAsset {
  final String name;
  final String url;
  final int size;

  /// SHA-256 in lowercase hex, computed by GitHub on upload. Without it the file cannot be
  /// installed from the app.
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

/// How this copy of the app was installed. Decides which file an update uses and who installs it.
enum InstallKind { windows, macos, android, ios, appImage, deb, tarGz }

/// [executable] is the running program. [environment] has `APPIMAGE` and `APPDIR` inside an
/// AppImage, but programs started from it inherit them, so the program must also be inside
/// `APPDIR`.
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
    case 'ios':
      return InstallKind.ios;
    case 'linux':
      final mount = environment['APPDIR'] ?? '';
      if ((environment['APPIMAGE'] ?? '').isNotEmpty && mount.isNotEmpty && executable.startsWith('$mount/')) {
        return InstallKind.appImage;
      }
      return executable.startsWith('/opt/lightkiln/') ? InstallKind.deb : InstallKind.tarGz;
  }
  return null;
}

/// The file for this copy of the app, null when the release has none.
///
/// [abi] is the architecture of an Android device. Without a package of its own it gets the
/// universal one.
///
/// Compares only the ending of the name, which must match completely. Installed versions cannot
/// change this table, so every kind of package keeps its name for good. A package for another
/// architecture needs a name with a different ending, or old versions would install it as their
/// own.
UpdateAsset? pickAsset(List<UpdateAsset> assets, InstallKind kind, {String? abi}) {
  final endings = switch (kind) {
    InstallKind.windows => const ['_windows_setup.exe'],
    InstallKind.macos => const ['_macos.dmg'],
    InstallKind.ios => const ['_ios.ipa'],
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
    final resp = await withSystemProxy(
      () => http.get(
        Uri.parse(AppInfo.latestReleaseApi),
        headers: {'Accept': 'application/vnd.github+json'},
      ),
    ).timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      // GitHub allows 60 requests an hour for each address on the internet, which many devices can share.
      final limited = resp.headers['x-ratelimit-remaining'] == '0';
      debugPrint('[Update] check failed: HTTP ${resp.statusCode}${limited ? ', too many requests' : ''}');
      return null;
    }

    final json =
        jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    final info = await PackageInfo.fromPlatform();
    final release = parseRelease(json, current: info.version); // For example 2.6.3
    if (release == null) debugPrint('[Update] check failed: the answer has no version');
    return release;
  }

  /// Converts a GitHub release, null without a version. Fields that are not as expected count as
  /// missing, so that a readable version number is enough to report an update.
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

  /// Rejects odd names and addresses: the name becomes a path and the address is downloaded.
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

  /// Whether version [a] is newer than [b]. A release is newer than its own `-rc.1`. `+97` is
  /// ignored.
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
