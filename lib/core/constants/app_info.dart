import 'package:package_info_plus/package_info_plus.dart';

class AppInfo {
  AppInfo._();

  static const String repoOwner = 'yusuaois';
  static const String repoName = 'lightkiln';

  static const String repoUrl = 'https://github.com/$repoOwner/$repoName';

  /// The page that lists all releases.
  static const String releasesUrl = '$repoUrl/releases';

  /// github.com/owner/repo
  static const String repoDisplay = 'github.com/$repoOwner/$repoName';

  static const _testReleaseApi = String.fromEnvironment('LIGHTKILN_UPDATE_API');

  /// Whether a test server is used for updates.
  ///
  /// Set with `--dart-define=LIGHTKILN_UPDATE_API=http://127.0.0.1:8000/latest`; it must answer in the
  /// format of GitHub. Only then may the download address be plain http.
  static const bool testRelease = _testReleaseApi != '';

  /// Address of the latest release in the GitHub API.
  static const String latestReleaseApi = testRelease
      ? _testReleaseApi
      : 'https://api.github.com/repos/$repoOwner/$repoName/releases/latest';

  static String? _version;

  /// Returns `version+buildNumber`, for example `2.10.1+97`, which sidecars store as `writer.app`.
  ///
  /// Uses a platform channel, so call it only on the main isolate. Returns `unknown` when the
  /// plugin is missing, as in tests.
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
