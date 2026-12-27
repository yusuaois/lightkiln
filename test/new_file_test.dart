// NewFile: a new file never replaces an existing one, and a failed write leaves no partial file.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/persistence/new_file.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('e4pix_new_file_'));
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

  test('没有同名的：就用这个名字', () async {
    final f = await create('a', 'new');
    expect(p.basename(f.path), 'a.jpg');
    expect(contents(), {'a.jpg': 'new'});
  });

  test('同名的在：往下排，原来的不变', () async {
    File(p.join(dir.path, 'a.jpg')).writeAsStringSync('old');
    File(p.join(dir.path, 'a_1.jpg')).writeAsStringSync('old 1');
    expect(p.basename((await create('a', 'new')).path), 'a_2.jpg');
    expect(contents(), {'a.jpg': 'old', 'a_1.jpg': 'old 1', 'a_2.jpg': 'new'});
  });

  test('只差大小写的也算同名', () async {
    File(p.join(dir.path, 'A.JPG')).writeAsStringSync('old');
    expect(p.basename((await create('a', 'new')).path), 'a_1.jpg');
    expect(contents(), {'A.JPG': 'old', 'a_1.jpg': 'new'});
  }, skip: Platform.isWindows ? false : '只有不分大小写的文件系统才会撞上');

  test('同名的是一个文件夹：往下排', () async {
    final folder = Directory(p.join(dir.path, 'a.jpg'))..createSync();
    await expectLater(File(folder.path).create(exclusive: true), throwsA(isA<FileSystemException>()));
    expect(p.basename((await create('a', 'new')).path), 'a_1.jpg');
    expect(folder.existsSync(), isTrue);
  });

  test('额外的条件说占了：往下排', () async {
    final f = await create('a', 'new', isTaken: (path) async => p.basename(path) == 'a.jpg');
    expect(p.basename(f.path), 'a_1.jpg');
  });

  test('20 个同时写同一个名字：20 个文件，内容各是各的', () async {
    final files = await Future.wait([for (var i = 0; i < 20; i++) create('a', '$i')]);
    expect({for (final f in files) f.path}, hasLength(20));
    for (var i = 0; i < 20; i++) {
      expect(files[i].readAsStringSync(), '$i');
    }
  });

  test('写到一半抛错：不留文件，错误原样出来，已有的不变', () async {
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

  test('文件夹不存在：错误原样出来，不会一直换名字', () async {
    await expectLater(
      create('a', 'new', into: p.join(dir.path, 'missing')),
      throwsA(isA<PathNotFoundException>()),
    );
  });
}
