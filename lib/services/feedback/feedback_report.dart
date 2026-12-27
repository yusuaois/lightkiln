import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import '../../core/constants/app_info.dart';
import '../debug/debug_log_service.dart';
import 'log_redactor.dart';

/// 一份问题反馈的文字。页面上看到的、复制的、填进 GitHub 的、日志文件开头的都从这里来
@immutable
class FeedbackReport {
  /// 发生了什么
  final String what;

  /// 一起发出的信息：版本、系统……
  final String info;

  const FeedbackReport({required this.what, required this.info});

  static const _issues = '${AppInfo.repoUrl}/issues';
  static const _titleLength = 40;

  /// `github.com/…/issues`，给要自己打开的人看
  static const issuesDisplay = '${AppInfo.repoDisplay}/issues';

  String get text => [
    for (final part in [what.trim(), info.trim()])
      if (part.isNotEmpty) part,
  ].join('\n\n');

  /// 第一行，太长的截掉
  String get title {
    final line = what.trim().split('\n').first.trim().characters;
    return line.length <= _titleLength ? line.string : '${line.take(_titleLength - 1)}…';
  }

  /// 填好标题和正文的新议题页。全文太长、放不进地址时正文换成 [pasteHint]，[complete] 为 false。
  /// 不带标签：没有权限的人带了标签会打不开
  ({Uri uri, bool complete}) issue({required String pasteHint, required TargetPlatform platform}) {
    final full = _newIssue(text);
    return fits(full, platform) ? (uri: full, complete: true) : (uri: _newIssue(pasteHint), complete: false);
  }

  Uri _newIssue(String body) =>
      Uri.parse('$_issues/new?title=${Uri.encodeComponent(title)}&body=${Uri.encodeComponent(body)}');

  /// Windows 打开网址最多 2081 个字符。没有登录 GitHub 的人先到登录页，整个地址再编码一次放进它的参数里，
  /// 超过约 7600 就丢掉，登录以后回到首页
  @visibleForTesting
  static bool fits(Uri uri, TargetPlatform platform) {
    final url = uri.toString();
    // encodeComponent 不动这几个字，GitHub 会编码
    final login = '$_login${Uri.encodeComponent(url).replaceAll(RegExp(r"[!'()*~]"), '%21')}';
    return login.length <= 7500 && (platform != TargetPlatform.windows || url.length <= 2000);
  }

  static const _login = 'https://github.com/login?return_to=';

  /// 日志文件的内容：全文，然后是 [redactLog] 出来的日志
  String logFile(String log) => '$text\n\n$log\n';

  /// 日志，去掉个人信息
  static String redactLog(Iterable<LogEntry> entries, LogRedactor redactor) =>
      redactor.apply([for (final e in entries) ...e.toLine().split('\n')].map(_shorten).join('\n'));

  static const _lineLength = 2000;

  /// 太长的一行截在空白处：截断的密钥、文件名认不出来
  static String _shorten(String line) => line.length <= _lineLength
      ? line
      : '${line.substring(0, max(0, line.lastIndexOf(RegExp(r'\s'), _lineLength)))} …';
}
