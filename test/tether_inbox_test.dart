// Inbox for tethered downloads: finished photos move to the save folder without overwriting
// existing files, and those that cannot be moved stay.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/services/tether/tether_inbox.dart';
import 'package:e4pix/services/tether/tether_watcher.dart';

import 'helpers/temp_dir.dart';

void main() {
  late Directory root;
  late Directory saves;
  late List<String> saved;
  late List<FileSystemException> errors;
  final now = DateTime(2026, 3, 4, 5, 6, 7);

  setUp(() {
    root = Directory.systemTemp.createTempSync('e4pix_inbox_');
    saves = Directory(p.join(root.path, 'saves'))..createSync();
    saved = [];
    errors = [];
    addTearDown(() => deleteTempDir(root));
  });

  Future<TetherInbox> open({DateTime? at}) => TetherInbox.open(
    saves.path,
    now: at ?? now,
    onSaved: (path) => saved.add(p.basename(path)),
    onError: errors.add,
  );

  /// The inbox and the save folder are in unrelated places, so that only the latter can be deleted.
  TetherInbox apart() {
    final dir = Directory(p.join(root.path, 'inbox'))..createSync();
    return TetherInbox(
      path: dir.path,
      destination: saves.path,
      onSaved: (path) => saved.add(p.basename(path)),
      onError: errors.add,
    );
  }

  File put(String dir, String name, String content) => File(p.join(dir, name))..writeAsStringSync(content);
  List<String> names(String dir) => [for (final e in Directory(dir).listSync()) p.basename(e.path)]..sort();
  String read(String name) => File(p.join(saves.path, name)).readAsStringSync();

  Future<void> sweepTwice(TetherInbox inbox) async {
    await inbox.sweep();
    await inbox.sweep();
  }

  test('没有同名的：原名搬过去；关掉时收件夹没了', () async {
    final inbox = await open();
    expect(p.basename(inbox.path), 'e4pix-in-20260304-050607');
    put(inbox.path, 'IMG_1.CR3', 'one');
    await sweepTwice(inbox);
    expect(read('IMG_1.CR3'), 'one');
    expect(saved, ['IMG_1.CR3']);
    await inbox.close();
    expect(names(saves.path), ['IMG_1.CR3']);
    expect(errors, isEmpty);
  });

  test('同一秒里又开了一次：各用各的收件夹', () async {
    final a = await open(), b = await open();
    expect(p.basename(b.path), 'e4pix-in-20260304-050608');
    await a.close();
    await b.close();
  });

  test('同名、内容不同：换名字，原来的不变', () async {
    put(saves.path, 'IMG_1.JPG', 'old');
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'new');
    await sweepTwice(inbox);
    expect(read('IMG_1.JPG'), 'old');
    expect(read('IMG_1_1.JPG'), 'new');
    expect(saved, ['IMG_1_1.JPG']);
    await inbox.close();
  });

  test('同名、内容也一样：丢掉收件夹里的，没有多出文件', () async {
    put(saves.path, 'IMG_1.JPG', 'same');
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'same');
    await sweepTwice(inbox);
    await inbox.close();
    expect(names(saves.path), ['IMG_1.JPG']);
    expect(saved, isEmpty);
  });

  test('一样长、只有最后一个字节不同的大文件：是另一张', () async {
    final bytes = List.filled((1 << 20) + 5, 7);
    File(p.join(saves.path, 'a.ARW')).writeAsBytesSync(bytes);
    final inbox = await open();
    File(p.join(inbox.path, 'a.ARW')).writeAsBytesSync([...bytes.take(bytes.length - 1), 8]);
    await sweepTwice(inbox);
    expect(saved, ['a_1.ARW']);
    await inbox.close();
  });

  test('照片不在了、编辑文件还在：换名字，不套上别的照片的编辑', () async {
    put(saves.path, 'IMG_1.JPG.e4pix.json', '{}');
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'new');
    await sweepTwice(inbox);
    expect(saved, ['IMG_1_1.JPG']);
    await inbox.close();
  });

  test('没有扩展名：末尾不加点', () async {
    final inbox = await open();
    put(inbox.path, 'capt0000', 'x');
    await sweepTwice(inbox);
    expect(saved, ['capt0000']);
    await inbox.close();
  });

  test('没传完的不搬，关掉时删掉；大小还在变的等它不变', () async {
    final inbox = await open();
    put(inbox.path, 'tmpfileAb12Cd', 'half');
    final growing = put(inbox.path, 'IMG_2.JPG', '1');
    await inbox.sweep();
    growing.writeAsStringSync('12');
    await inbox.sweep();
    expect(saved, isEmpty);
    await inbox.sweep();
    expect(saved, ['IMG_2.JPG']);
    expect(names(inbox.path), ['tmpfileAb12Cd']);
    await inbox.close();
    expect(names(saves.path), ['IMG_2.JPG']);
  });

  test('关掉时剩下的不用等第二遍', () async {
    final inbox = await open();
    put(inbox.path, 'IMG_3.JPG', 'x');
    await inbox.close();
    expect(saved, ['IMG_3.JPG']);
    expect(names(saves.path), ['IMG_3.JPG']);
  });

  test('保存的文件夹没了：留在收件夹里，只报一次；回来之后搬过去，再没了再报', () async {
    final inbox = apart();
    put(inbox.path, 'IMG_1.JPG', 'one');
    put(inbox.path, 'IMG_2.JPG', 'two');
    saves.deleteSync();
    for (var i = 0; i < 4; i++) {
      await inbox.sweep();
    }
    expect(errors, hasLength(1));
    expect(names(inbox.path), ['IMG_1.JPG', 'IMG_2.JPG']);

    saves.createSync();
    await inbox.sweep();
    expect(saved..sort(), ['IMG_1.JPG', 'IMG_2.JPG']);
    expect(errors, hasLength(1));

    saves.deleteSync(recursive: true);
    put(inbox.path, 'IMG_3.JPG', 'three');
    await sweepTwice(inbox);
    expect(errors, hasLength(2));
    await inbox.close();
    expect(names(inbox.path), ['IMG_3.JPG'], reason: '还有没搬走的：收件夹留着');
  });

  test('改名失败：收件夹里的还在，没有留下占位的空文件', () async {
    final inbox = apart();
    final file = put(inbox.path, 'IMG_1.JPG', 'one');
    await inbox.sweep();
    final real = Directory(inbox.path);
    await IOOverrides.runZoned(() => inbox.sweep(), createDirectory: (_) => _RenameFails(real));
    expect(errors, hasLength(1));
    expect(file.readAsStringSync(), 'one');
    expect(names(saves.path), isEmpty);
    await inbox.sweep();
    expect(read('IMG_1.JPG'), 'one');
  });

  test('几次一起看：不会搬两遍', () async {
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'one');
    await inbox.sweep();
    await Future.wait([inbox.sweep(), inbox.sweep(), inbox.sweep()]);
    expect(saved, ['IMG_1.JPG']);
    await inbox.close();
    expect(names(saves.path), ['IMG_1.JPG']);
  });

  test('以前留下的收件夹：传完的搬出来；一天没有动过的删掉，刚动过的留着；不碰别的文件夹', () async {
    final time = DateTime.now();
    Directory leave(String name) => Directory(p.join(saves.path, name))..createSync();
    final mine = await open(at: time);
    final recent = leave('e4pix-in-20260101-000000');
    put(recent.path, 'IMG_1.JPG', 'one');
    put(recent.path, 'tmpfile000', 'half');
    final other = leave('e4pix-in-notes');
    put(other.path, 'IMG_2.JPG', 'two');
    put(mine.path, 'IMG_3.JPG', 'three');

    await mine.recoverOthers(now: time);
    expect(saved, ['IMG_1.JPG']);
    expect(names(recent.path), ['tmpfile000']);
    expect(names(other.path), ['IMG_2.JPG']);
    expect(names(mine.path), ['IMG_3.JPG']);

    // Two days later.
    put(recent.path, 'IMG_4.JPG', 'four');
    await mine.recoverOthers(now: time.add(const Duration(days: 2)));
    expect(saved, ['IMG_1.JPG', 'IMG_4.JPG']);
    expect(recent.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);
    await mine.close();
  });

  test('监听着保存的文件夹：同一张只进来一次', () async {
    final watcher = TetherWatcher(saves.path);
    await watcher.start();
    final shots = <String>[];
    final sub = watcher.onShot.listen((f) => shots.add(p.basename(f.path)));
    put(saves.path, 'IMG_1.JPG', 'old');
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'new');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(shots, ['IMG_1.JPG'], reason: '收件夹里的不算');
    await sweepTwice(inbox);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(shots, ['IMG_1.JPG', 'IMG_1_1.JPG']);
    await sub.cancel();
    watcher.dispose();
    await inbox.close();
  });

  test('认得出收件夹里的文件', () {
    final root = p.join('a', 'b');
    expect(TetherInbox.contains(root, p.join(root, 'e4pix-in-20260304-050607', 'x.jpg')), isTrue);
    expect(TetherInbox.contains(root, p.join(root, 'e4pix-in-20260304-050607')), isFalse);
    expect(TetherInbox.contains(root, p.join(root, 'x.jpg')), isFalse);
    expect(TetherInbox.contains(root, p.join(root, 'e4pix-in-notes', 'x.jpg')), isFalse);
  });
}

/// Every rename of a listed file fails, the rest works as usual.
class _RenameFails implements Directory {
  _RenameFails(this._real);
  final Directory _real;

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) =>
      _real.list().map((e) => _StuckFile(e as File));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StuckFile implements File {
  _StuckFile(this._real);
  final File _real;

  @override
  String get path => _real.path;
  @override
  Future<bool> exists() => _real.exists();
  @override
  Future<int> length() => _real.length();
  @override
  Future<File> rename(String newPath) =>
      Future.error(FileSystemException('Cannot rename file', path, const OSError('Permission denied', 13)));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
