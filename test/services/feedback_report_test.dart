// Text of the feedback: the two boxes on the page together are the full text. What fits into the
// address is filled in; otherwise only a "paste" hint remains.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/services/feedback/feedback_report.dart';
import 'package:lightkiln/services/feedback/log_redactor.dart';

void main() {
  const info = 'Lightkiln 3.0.0 (98)\nWindows 11 24H2 (26100)';
  FeedbackReport report(String what) => FeedbackReport(what: what, info: info);
  ({Uri uri, bool complete}) issue(String what, [TargetPlatform platform = TargetPlatform.android]) =>
      report(what).issue(pasteHint: 'paste here', platform: platform);

  test('the full text is the two boxes with a blank line between; an empty box takes no space', () {
    expect(report('  打不开  \n').text, '打不开\n\n$info');
    expect(report(' ').text, info);
    expect(const FeedbackReport(what: 'a', info: '').text, 'a');
  });

  test('the title is the first line; a long one is cut without splitting an emoji', () {
    expect(report('\n 打不开照片 \n第二行').title, '打不开照片');
    expect(report('').title, '');
    final long = report('👩‍👩‍👧' * 50).title;
    expect(long, '${'👩‍👩‍👧' * 39}…');
  });

  test('prefilled address: title and body decode to what is shown, without other parameters', () {
    const what = '导出以后发绿 & 变暗 #1 100% +x?\n中文、emoji 👍🏽\n"引号" \'撇号\' (括号)';
    final (:uri, :complete) = issue(what);
    expect(complete, isTrue);
    expect(uri.host, 'github.com');
    expect(uri.path, '/yusuaois/lightkiln/issues/new');
    expect(uri.queryParameters, {'title': what.split('\n').first, 'body': '$what\n\n$info'});
  });

  // Without a login GitHub encodes the whole address once more and drops it above about 7600
  // characters.
  for (final (what, unit, count) in [('Chinese', '照', 440), ('emoji', '👍', 330), ('line breaks', '\n.', 1100), ('English', 'a', 6800)]) {
    test('whether it fits is judged by the length after encoding twice: $what', () {
      int login(Uri uri) => 'https://github.com/login?return_to=${Uri.encodeComponent('$uri')}'.length;
      final fits = issue('x\n${unit * count}');
      expect(fits.complete, isTrue);
      expect(login(fits.uri), inInclusiveRange(6500, 7500));

      final tooLong = issue('x\n${unit * (count * 1.2).round()}');
      expect(tooLong.complete, isFalse);
      expect(tooLong.uri.queryParameters, {'title': 'x', 'body': 'paste here'});
      expect(login(tooLong.uri), lessThan(1000));
    });
  }

  test('addresses opened on Windows have at most 2000 characters', () {
    final what = 'x\n${'照' * 150}';
    final fits = issue(what, TargetPlatform.windows);
    expect(fits.complete, isTrue);
    expect('${fits.uri}'.length, lessThanOrEqualTo(2000));
    expect(issue('$what${'照' * 60}', TargetPlatform.windows).complete, isFalse);
    expect(issue('$what${'照' * 60}').complete, isTrue);
  });

  test("log file: starts with the full text, with the user's own words unchanged; personal data is removed from the log", () {
    final log = FeedbackReport.redactLog([
      LogEntry(DateTime(2026, 3, 4, 5, 6, 7), r'[HDR] Saved C:\Users\Bob\a.jpg'),
    ], LogRedactor());
    expect(log, '[2026-03-04 05:06:07.000] [HDR] Saved <file 1>.jpg');
    expect(report(r'C:\Users\Bob\a.ARW 打不开').logFile(log), '${r'C:\Users\Bob\a.ARW 打不开'}\n\n$info\n\n$log\n');
  });

  test('an overlong line of the log is cut at a space, dropping the whole next word', () {
    String line(String message) =>
        FeedbackReport.redactLog([LogEntry(DateTime(2026), message)], LogRedactor(secrets: ['key-0123456789']));
    const time = '[2026-01-01 00:00:00.000]';
    expect(line('${'word ' * 395}key-0123456789'), '$time ${'word ' * 395}…');
    expect(line('a.b-' * 10000), '$time …');
    // Every line of an entry counts on its own.
    expect(line('${'x ' * 900}\n${'y ' * 900}'), '$time ${'x ' * 900}\n${'y ' * 900}');
  });
}
