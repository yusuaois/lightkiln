import 'package:package_info_plus/package_info_plus.dart';

/// 应用信息
class AppInfo {
  AppInfo._();

  static const String repoOwner = 'yusuaois';
  static const String repoName = 'e4pix';

  /// 主页
  static const String repoUrl = 'https://github.com/$repoOwner/$repoName';

  /// github.com/owner/repo
  static const String repoDisplay = 'github.com/$repoOwner/$repoName';

  /// GitHub API 发布地址
  static const String latestReleaseApi =
      'https://api.github.com/repos/$repoOwner/$repoName/releases/latest';

  static String? _version;

  /// `version+buildNumber`（例如 `2.10.1+97`），写进 sidecar 的 `writer.app`（§3.1.12）。
  /// 走平台通道：只能在主 isolate 调用。读不到时（测试里没有插件）为 `unknown`
  static Future<String> version() async {
    final v = _version;
    if (v != null) return v;
    try {
      final info = await PackageInfo.fromPlatform();
      return _version = '${info.version}+${info.buildNumber}';
    } catch (_) {
      return _version = 'unknown';
    }
  }
}
