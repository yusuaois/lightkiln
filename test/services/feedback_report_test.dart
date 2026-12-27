// Text of the feedback: the two boxes on the page together are the full text. What fits into the
// address is filled in; otherwise only a "paste" hint remains.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/services/debug/debug_log_service.dart';
import 'package:e4pix/services/feedback/feedback_report.dart';
import 'package:e4pix/services/feedback/log_redactor.dart';

void main() {
  const info = 'e4pix 3.0.0 (98)\nWindows 11 24H2 (26100)';
  FeedbackReport report(String what) => FeedbackReport(what: what, info: info);
  ({Uri uri, bool complete}) issue(String what, [TargetPlatform platform = TargetPlatform.android]) =>
      report(what).issue(pasteHint: '粘贴到这里', platform: platform);

  test('全文是两个框，中间空一行；空的那个不占地方', () {
    expect(report('  打不开  \n').text, '打不开\n\n$info');
    expect(report(' ').text, info);
    expect(const FeedbackReport(what: 'a', info: '').text, 'a');
  });

  test('标题是第一行；太长的截掉，不切开表情', () {
    expect(report('\n 打不开照片 \n第二行').title, '打不开照片');
    expect(report('').title, '');
    final long = report('👩‍👩‍👧' * 50).title;
    expect(long, '${'👩‍👩‍👧' * 39}…');
  });

  test('填好的地址：标题和正文解出来和看到的一样，没有别的参数', () {
    const what = '导出以后发绿 & 变暗 #1 100% +x?\n中文、emoji 👍🏽\n"引号" \'撇号\' (括号)';
    final (:uri, :complete) = issue(what);
    expect(complete, isTrue);
    expect(uri.host, 'github.com');
    expect(uri.path, '/yusuaois/e4pix/issues/new');
    expect(uri.queryParameters, {'title': what.split('\n').first, 'body': '$what\n\n$info'});
  });

  // Without a login GitHub encodes the whole address once more and drops it above about 7600
  // characters.
  for (final (what, unit, count) in [('中文', '照', 440), ('表情', '👍', 330), ('换行', '\n.', 1100), ('英文', 'a', 6800)]) {
    test('放不放得下按编码两次以后的长度算：$what', () {
      int login(Uri uri) => 'https://github.com/login?return_to=${Uri.encodeComponent('$uri')}'.length;
      final fits = issue('x\n${unit * count}');
      expect(fits.complete, isTrue);
      expect(login(fits.uri), inInclusiveRange(6500, 7500));

      final tooLong = issue('x\n${unit * (count * 1.2).round()}');
      expect(tooLong.complete, isFalse);
      expect(tooLong.uri.queryParameters, {'title': 'x', 'body': '粘贴到这里'});
      expect(login(tooLong.uri), lessThan(1000));
    });
  }

  test('Windows 打开的地址不超过 2000 个字符', () {
    final what = 'x\n${'照' * 150}';
    final fits = issue(what, TargetPlatform.windows);
    expect(fits.complete, isTrue);
    expect('${fits.uri}'.length, lessThanOrEqualTo(2000));
    expect(issue('$what${'照' * 60}', TargetPlatform.windows).complete, isFalse);
    expect(issue('$what${'照' * 60}').complete, isTrue);
  });

  test('日志文件：开头是全文，自己写的原样；日志里的去掉个人信息', () {
    final log = FeedbackReport.redactLog([
      LogEntry(DateTime(2026, 3, 4, 5, 6, 7), r'[HDR] Saved C:\Users\Bob\a.jpg'),
    ], LogRedactor());
    expect(log, '[2026-03-04 05:06:07] [HDR] Saved <file 1>.jpg');
    expect(report(r'C:\Users\Bob\a.ARW 打不开').logFile(log), '${r'C:\Users\Bob\a.ARW 打不开'}\n\n$info\n\n$log\n');
  });

  test('日志里太长的一行截在空白处，后面那个字整个不要', () {
    String line(String message) =>
        FeedbackReport.redactLog([LogEntry(DateTime(2026), message)], LogRedactor(secrets: ['key-0123456789']));
    const time = '[2026-01-01 00:00:00]';
    expect(line('${'word ' * 395}key-0123456789'), '$time ${'word ' * 395}…');
    expect(line('a.b-' * 10000), '$time …');
    // Every line of an entry counts on its own.
    expect(line('${'x ' * 900}\n${'y ' * 900}'), '$time ${'x ' * 900}\n${'y ' * 900}');
  });
}
