// How the last runs ended, as recorded by Android: sorted into the log where it happened, with
// personal data removed.
import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/services/feedback/exit_reasons.dart';
import 'package:lightkiln/services/feedback/feedback_log.dart';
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

  test('unreadable, or another platform: none', () async {
    answer = () => throw PlatformException(code: 'x');
    expect(await recentExits(), isEmpty);
    answer = () => [exit(DateTime(2026), 3)];
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(await recentExits(), isEmpty);
  });
}
