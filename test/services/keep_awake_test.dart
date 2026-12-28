// The screen of an iPhone stays on while long work runs.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/services/app/keep_awake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('lightkiln/screen_lock');
  late List<Object?> calls;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async => calls.add(call.arguments));
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
  });

  test('iOS: until the last of several has ended, also with an error', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final first = Completer<int>(), second = Completer<int>();
    final done = [keepAwake(() => first.future), keepAwake(() => second.future)];
    first.complete(1);
    expect(await done[0], 1);
    expect(calls, [true]);
    second.completeError(const FormatException());
    await expectLater(done[1], throwsFormatException);
    expect(calls, [true, false]);
  });

  test('elsewhere nothing is asked of the system', () async {
    expect(await keepAwake(() async => 1), 1);
    expect(calls, isEmpty);
  });
}
