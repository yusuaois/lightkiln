// Exporting into the photo library of iOS: the library gets a file with the right name, and nothing stays behind.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/services/photos/photo_saver.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('lightkiln/photo_saver');
  late List<(String name, String content)> added;
  late Object? Function() answer;
  late Directory folder;

  setUp(() {
    added = [];
    answer = () => null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'add') {
        final file = File(call.arguments as String);
        added.add((p.basename(file.path), file.readAsStringSync()));
      }
      return answer();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  });

  Future<File> write(String to) {
    folder = Directory(to);
    return File(p.join(to, 'IMG_1.jpg')).writeAsString('photo');
  }

  test('adds the file under its name', () async {
    await PhotoSaver.add(write);
    expect(added, [('IMG_1.jpg', 'photo')]);
    expect(folder.existsSync(), isFalse);
  });

  test('a failure is passed on, and the file is gone too', () async {
    answer = () => throw PlatformException(code: 'photos', message: 'full');
    await expectLater(PhotoSaver.add(write), throwsA(isA<PlatformException>()));
    expect(folder.existsSync(), isFalse);

    added.clear();
    final failed = PhotoSaver.add((to) async {
      folder = Directory(to);
      throw const FileSystemException('write');
    });
    await expectLater(failed, throwsA(isA<FileSystemException>()));
    expect(added, isEmpty);
    expect(folder.existsSync(), isFalse);
  });

  test('no answer about the permission counts as no', () async {
    expect(await PhotoSaver.access(), isFalse);
    answer = () => true;
    expect(await PhotoSaver.access(), isTrue);
  });
}
