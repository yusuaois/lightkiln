// NewFile: a new file never replaces an existing one, and a failed write leaves no partial file.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/persistence/new_file.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lightkiln_new_file_'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<File> create(String base, String content, {String? into, Future<bool> Function(String)? isTaken}) =>
      NewFile.create(
        dir: into ?? dir.path,
        base: base,
        extension: 'jpg',
        isTaken: isTaken,
        write: (f) => f.writeAsString(content),
      );

  Map<String, String> contents() => {
    for (final e in dir.listSync().whereType<File>()) p.basename(e.path): e.readAsStringSync(),
  };

  test('a free name is used as is', () async {
    final f = await create('a', 'new');
    expect(p.basename(f.path), 'a.jpg');
    expect(contents(), {'a.jpg': 'new'});
  });

  test('a name in use moves on to the next number and leaves the existing file alone', () async {
    File(p.join(dir.path, 'a.jpg')).writeAsStringSync('old');
    File(p.join(dir.path, 'a_1.jpg')).writeAsStringSync('old 1');
    expect(p.basename((await create('a', 'new')).path), 'a_2.jpg');
    expect(contents(), {'a.jpg': 'old', 'a_1.jpg': 'old 1', 'a_2.jpg': 'new'});
  });

  test('names that differ only in case count as equal', () async {
    File(p.join(dir.path, 'A.JPG')).writeAsStringSync('old');
    expect(p.basename((await create('a', 'new')).path), 'a_1.jpg');
    expect(contents(), {'A.JPG': 'old', 'a_1.jpg': 'new'});
  }, skip: Platform.isWindows ? false : 'these clash only on a case-insensitive file system');

  test('a folder with that name: moves on to the next number', () async {
    final folder = Directory(p.join(dir.path, 'a.jpg'))..createSync();
    await expectLater(File(folder.path).create(exclusive: true), throwsA(isA<FileSystemException>()));
    expect(p.basename((await create('a', 'new')).path), 'a_1.jpg');
    expect(folder.existsSync(), isTrue);
  });

  test('the extra condition says the name is taken: moves on to the next number', () async {
    final f = await create('a', 'new', isTaken: (path) async => p.basename(path) == 'a.jpg');
    expect(p.basename(f.path), 'a_1.jpg');
  });

  test('20 simultaneous writes of one name give 20 files, each with its own content', () async {
    final files = await Future.wait([for (var i = 0; i < 20; i++) create('a', '$i')]);
    expect({for (final f in files) f.path}, hasLength(20));
    for (var i = 0; i < 20; i++) {
      expect(files[i].readAsStringSync(), '$i');
    }
  });

  test('an error in the middle of a write leaves no file, is passed on, and existing files stay', () async {
    File(p.join(dir.path, 'a.jpg')).writeAsStringSync('old');
    await expectLater(
      NewFile.create(
        dir: dir.path,
        base: 'a',
        extension: 'jpg',
        write: (f) async {
          await f.writeAsString('half');
          throw StateError('boom');
        },
      ),
      throwsStateError,
    );
    expect(contents(), {'a.jpg': 'old'});
  });

  test('a missing folder: the error is passed on, without trying name after name', () async {
    await expectLater(
      create('a', 'new', into: p.join(dir.path, 'missing')),
      throwsA(isA<PathNotFoundException>()),
    );
  });
}
