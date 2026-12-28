// How the last runs ended, as recorded by Android, Windows or iOS, and errors in the log of Android: sorted
// into the log where it happened, with personal data removed.
import 'dart:convert';

import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/services/feedback/exit_reasons.dart';
import 'package:lightkiln/services/feedback/feedback_log.dart';
import 'package:lightkiln/services/feedback/system_errors.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('lightkiln/exit_reasons');
  late Object? Function() answer;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(channel, (_) async => answer());
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
  });

  Map<String, Object?> exit(DateTime time, int reason, [String? description]) => {
    'time': time.millisecondsSinceEpoch,
    'reason': reason,
    'description': description,
  };

  test('the oldest first; reasons are words, unknown ones numbers', () async {
    answer = () => [
      exit(DateTime(2026, 3, 5, 9), 3),
      exit(DateTime(2026, 3, 4, 9), 5, ' crash '),
      exit(DateTime(2026, 3, 3, 9), 99),
    ];
    expect(
      [for (final e in await recentExits()) e.toLine()],
      [
        '[2026-03-03 09:00:00.000] [Exit] reason 99',
        '[2026-03-04 09:00:00.000] [Exit] native crash: crash',
        '[2026-03-05 09:00:00.000] [Exit] low memory',
      ],
    );
  });

  test('what else Android knows: status, importance and memory; a trace that cannot be read is left out', () async {
    answer = () => [
      {
        ...exit(DateTime(2026, 3, 5, 9), 6, 'Input dispatching timed out'),
        'importance': 100,
        'trace': utf8.encode('"main" prio=5 tid=1 Native\n  at android.os.Looper.loop(Looper.java:288)\n'),
      },
      {
        ...exit(DateTime(2026, 3, 4, 9), 5),
        ...{'status': 11, 'importance': 400, 'rss': 831488, 'trace': utf8.encode('cut')},
      },
    ];
    expect([for (final e in await recentExits()) e.message], [
      '[Exit] native crash, status 11, in the background, 812 MB used',
      '[Exit] not responding, on the screen: Input dispatching timed out\n'
          '"main" prio=5 tid=1 Native\n'
          'at android.os.Looper.loop(Looper.java:288)',
    ]);
  });

  test('Windows: crashes and hangs of the app and its camera helper, not of other programs', () {
    String event(int id, String provider, String time, List<String> data, {bool named = true}) {
      const names = ['AppName', 'AppVersion', 'AppTimeStamp', 'ModuleName', 'ModuleVersion', 'ModuleTimeStamp'];
      return "<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System><Provider Name='$provider'/>"
          "<EventID${named ? '' : " Qualifiers='0'"}>$id</EventID><Level>2</Level><TimeCreated SystemTime='$time'/>"
          '<Channel>Application</Channel><Computer>BOB-PC</Computer><Security/></System><EventData>'
          '${[for (final (i, d) in data.indexed) named && i < names.length ? "<Data Name='${names[i]}'>$d</Data>" : '<Data>$d</Data>'].join()}'
          '</EventData></Event>\r\n';
    }

    const crash = [
      ...['lightkiln.exe', '3.0.0.98', '69a7c1b2', 'flutter_windows.dll', '0.0.0.0', '695f0e11', 'c0000005'],
      ...['00000000001b1ac0', '0x3a20', '0x1dcab', r'C:\Users\Bob\lightkiln.exe', r'C:\Users\Bob\flutter_windows.dll', 'id'],
    ];
    final xml = [
      event(1000, 'Application Error', '2026-03-05T08:00:00.1234567Z', crash),
      event(1000, 'Application Error', '2026-03-04T09:00:00.0000000Z', ['other.exe', ...crash.skip(1)]),
      event(1002, 'Application Hang', '2026-03-04T08:00:00.000000000Z', [
        ...['lightkiln.exe', '3.0.0.98', '3a20', '01dcab', '4294967295', r'C:\Users\Bob\lightkiln.exe', 'id'],
      ], named: false),
      event(1000, 'Application Error', '2026-03-03T08:00:00Z', ['Lightkiln_Camera.exe', ...crash.skip(1)], named: false),
    ].join();
    expect([for (final e in parseWindowsEvents(xml)) (e.time.toUtc().toIso8601String(), e.message)], [
      (
        '2026-03-05T08:00:00.123456Z',
        '[Exit] crash: exception c0000005 in flutter_windows.dll 0.0.0.0 at 0x00000000001b1ac0, lightkiln.exe 3.0.0.98',
      ),
      ('2026-03-04T08:00:00.000Z', '[Exit] not responding, lightkiln.exe 3.0.0.98'),
      (
        '2026-03-03T08:00:00.000Z',
        '[Exit] crash: exception c0000005 in flutter_windows.dll 0.0.0.0 at 0x00000000001b1ac0, '
            'Lightkiln_Camera.exe 3.0.0.98',
      ),
    ]);
    expect(parseWindowsEvents(''), isEmpty);
  });

  test('errors in the log of Android: a message of several lines is one entry, and repeats are left out', () {
    final entries = parseLogcat('''
--------- beginning of crash
         1772604000.123  4000  4000 E AndroidRuntime: FATAL EXCEPTION: main
         1772604000.123  4000  4000 E AndroidRuntime: Process: com.lightkiln.lightkiln, PID: 4000
         1772604000.123  4000  4000 E AndroidRuntime: \tat com.lightkiln.lightkiln.MainActivity.onCreate(MainActivity.kt:12)
--------- beginning of main
${[for (var i = 0; i < 9; i++) '         1772604001.00$i  4100  4120 E flutter : [ERROR:impeller.cc(12)] lost: device '].join('\n')}
         1772604002.000  4100  4130 F libc    : Fatal signal 11
''');
    expect([for (final e in entries) (e.time.millisecondsSinceEpoch, e.message)], [
      (
        1772604000123,
        '[Logcat] E/AndroidRuntime: FATAL EXCEPTION: main\nProcess: com.lightkiln.lightkiln, PID: 4000\n'
            '\tat com.lightkiln.lightkiln.MainActivity.onCreate(MainActivity.kt:12)',
      ),
      for (var i = 0; i < 3; i++) (1772604001000 + i, '[Logcat] E/flutter: [ERROR:impeller.cc(12)] lost: device '),
      (1772604002000, '[Logcat] F/libc: Fatal signal 11'),
    ]);
  });

  test('goes where it happened, and paths in the description are removed too', () async {
    final log = DebugLogService.instance;
    await log.clear();
    log.add('[Test] this time');
    final now = log.entries.single.time;
    answer = () => [
      exit(now.add(const Duration(minutes: 1)), 6),
      exit(now.subtract(const Duration(days: 9)), 4, '/data/user/0/zhang/a.arw'),
    ];
    final lines = (await collectFeedbackLog()).split('\n');
    // Follows what the log comes from.
    expect(lines.skip(lines.indexOf('') + 1).map((l) => l.substring(26)), [
      '[Exit] crash: <file 1>.arw',
      '[Test] this time',
      '[Exit] not responding',
    ]);
  });

  test('iOS: each crash and hang of a report, one that cannot be read is left out', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    const crash =
        '{"crashDiagnostics": [{"diagnosticMetaData": {"appVersion": "3.0.0", "osVersion": "iPhone OS 17.2 (21C62)", '
        '"signal": 11, "exceptionType": 1, "exceptionCode": 1}}]}';
    answer = () => [
      {'time': DateTime(2026, 3, 5, 9).millisecondsSinceEpoch, 'report': crash},
      {'time': DateTime(2026, 3, 4, 9).millisecondsSinceEpoch, 'report': '{'},
      {'time': DateTime(2026, 3, 3, 9).millisecondsSinceEpoch, 'report': crash.replaceAll('17.2', '17.1')},
    ];
    const what = '[Exit] crash: signal 11, exception 1, code 1, app 3.0.0, iPhone OS';
    expect(
      [for (final e in await recentExits()) e.toLine()],
      ['[2026-03-03 09:00:00.000] $what 17.1 (21C62)', '[2026-03-05 09:00:00.000] $what 17.2 (21C62)'],
    );
  });

  test('unreadable, or another platform: none', () async {
    answer = () => throw PlatformException(code: 'x');
    expect(await recentExits(), isEmpty);
    answer = () => [exit(DateTime(2026), 3)];
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(await recentExits(), isEmpty);
  });
}
