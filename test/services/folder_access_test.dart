// Picking a folder and opening it again later: through the app's own code on iOS, where paths need an access that ends
// with the app, and through file_picker elsewhere.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/services/files/folder_access.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('lightkiln/folders');
  late List<String> calls;
  String? answer;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add('${call.method} ${call.arguments}');
      return answer;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
  });

  test('iOS: picks from the last folder on, and null means cancelled', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    answer = '/drive/new';
    expect(await pickFolder(title: 'Save to', initial: '/drive/old'), '/drive/new');
    answer = null;
    expect(await pickFolder(title: 'Save to'), isNull);
    expect(calls, ['pick /drive/old', 'pick null']);
  });

  test('iOS: a folder is opened again by its bookmark, and can have a new path', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    answer = '/drive/moved';
    expect(await reopenFolder('/drive/old'), '/drive/moved');
    answer = null;
    expect(await reopenFolder('/drive/old'), isNull);
    expect(calls, ['open /drive/old', 'open /drive/old']);
  });

  test('elsewhere a folder only has to exist', () async {
    final folder = Directory.systemTemp.createTempSync('lightkiln_folder_');
    expect(await reopenFolder(folder.path), folder.path);
    folder.deleteSync();
    expect(await reopenFolder(folder.path), isNull);
    expect(calls, isEmpty);
  });

  test('iOS shows names, because a path there tells the user nothing', () {
    const container = '/private/var/mobile/Containers/Data/Application/0F6C/Documents';
    expect(shownPath('$container/Trip'), '$container/Trip');
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(shownPath('$container/Trip'), 'Trip');
    expect(shownPath(container), 'Lightkiln');
    expect(shownPath('/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Documents'), 'Documents');
  });
}
