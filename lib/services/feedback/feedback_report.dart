import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import '../../core/constants/app_info.dart';
import '../debug/debug_log_service.dart';
import 'log_redactor.dart';

/// Text of a problem report. The page, the copied text, the GitHub issue and the start of the log
/// file all come from here.
@immutable
class FeedbackReport {
  /// What happened.
  final String what;

  /// Data sent with it: version, system and so on.
  final String info;

  const FeedbackReport({required this.what, required this.info});

  static const _issues = '${AppInfo.repoUrl}/issues';
  static const _titleLength = 40;

  /// `github.com/…/issues`, for users who open it themselves.
  static const issuesDisplay = '${AppInfo.repoDisplay}/issues';

  String get text => [
    for (final part in [what.trim(), info.trim()])
      if (part.isNotEmpty) part,
  ].join('\n\n');

  /// The first line, shortened when it is too long.
  String get title {
    final line = what.trim().split('\n').first.trim().characters;
    return line.length <= _titleLength ? line.string : '${line.take(_titleLength - 1)}…';
  }

  /// Address of a new issue with title and body filled in.
  ///
  /// When the full text does not fit into an address, [pasteHint] becomes the body and `complete`
  /// is false. No labels, because the page fails for users who may not set them.
  ({Uri uri, bool complete}) issue({required String pasteHint, required TargetPlatform platform}) {
    final full = _newIssue(text);
    return fits(full, platform) ? (uri: full, complete: true) : (uri: _newIssue(pasteHint), complete: false);
  }

  Uri _newIssue(String body) =>
      Uri.parse('$_issues/new?title=${Uri.encodeComponent(title)}&body=${Uri.encodeComponent(body)}');

  /// Whether the address is short enough.
  ///
  /// Windows opens at most 2081 characters. Without a login GitHub goes to its login page and
  /// encodes the address again as a parameter; above about 7600 characters it is dropped, and the
  /// login leads to the home page.
  @visibleForTesting
  static bool fits(Uri uri, TargetPlatform platform) {
    final url = uri.toString();
    // encodeComponent leaves these characters alone, GitHub encodes them.
    final login = '$_login${Uri.encodeComponent(url).replaceAll(RegExp(r"[!'()*~]"), '%21')}';
    return login.length <= 7500 && (platform != TargetPlatform.windows || url.length <= 2000);
  }

  static const _login = 'https://github.com/login?return_to=';

  /// Content of the log file: the full text, then the log from [redactLog].
  String logFile(String log) => '$text\n\n$log\n';

  /// The log without personal data.
  static String redactLog(Iterable<LogEntry> entries, LogRedactor redactor) =>
      redactor.apply([for (final e in entries) ...e.toLine().split('\n')].map(_shorten).join('\n'));

  static const _lineLength = 2000;

  /// Cuts long lines at whitespace: a key or file name that is cut in two would not be recognized.
  static String _shorten(String line) => line.length <= _lineLength
      ? line
      : '${line.substring(0, max(0, line.lastIndexOf(RegExp(r'\s'), _lineLength)))} …';
}
