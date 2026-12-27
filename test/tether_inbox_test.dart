// Inbox for tethered downloads: finished photos move to the save folder without overwriting
// existing files, and those that cannot be moved stay.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/services/tether/tether_inbox.dart';
import 'package:lightkiln/services/tether/tether_watcher.dart';

import 'helpers/log_lines.dart';
import 'helpers/temp_dir.dart';

void main() {
  late Directory root;
  late Directory saves;
  late List<String> saved;
  late List<FileSystemException> errors;
  final now = DateTime(2026, 3, 4, 5, 6, 7);

  setUp(() {
    root = Directory.systemTemp.createTempSync('lightkiln_inbox_');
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

  test('no file of that name: moved with its name, and closing removes the inbox', () async {
    final inbox = await open();
    expect(p.basename(inbox.path), 'lightkiln-in-20260304-050607');
    put(inbox.path, 'IMG_1.CR3', 'one');
    await sweepTwice(inbox);
    expect(read('IMG_1.CR3'), 'one');
    expect(saved, ['IMG_1.CR3']);
    await inbox.close();
    expect(names(saves.path), ['IMG_1.CR3']);
    expect(errors, isEmpty);
  });

  test('opened twice within one second: each has its own inbox', () async {
    final a = await open(), b = await open();
    expect(p.basename(b.path), 'lightkiln-in-20260304-050608');
    await a.close();
    await b.close();
  });

  test('same name, other content: gets another name, and the existing file is unchanged', () async {
    put(saves.path, 'IMG_1.JPG', 'old');
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'new');
    await sweepTwice(inbox);
    expect(read('IMG_1.JPG'), 'old');
    expect(read('IMG_1_1.JPG'), 'new');
    expect(saved, ['IMG_1_1.JPG']);
    await inbox.close();
  });

  test('same name and content: the one in the inbox is dropped, without an extra file', () async {
    put(saves.path, 'IMG_1.JPG', 'same');
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'same');
    await sweepTwice(inbox);
    await inbox.close();
    expect(names(saves.path), ['IMG_1.JPG']);
    expect(saved, isEmpty);
  });

  test('large files of equal length that differ only in the last byte are different photos', () async {
    final bytes = List.filled((1 << 20) + 5, 7);
    File(p.join(saves.path, 'a.ARW')).writeAsBytesSync(bytes);
    final inbox = await open();
    File(p.join(inbox.path, 'a.ARW')).writeAsBytesSync([...bytes.take(bytes.length - 1), 8]);
    await sweepTwice(inbox);
    expect(saved, ['a_1.ARW']);
    await inbox.close();
  });

  for (final ending in ['.lightkiln.json', '.e4pix.json']) {
    test('the photo is gone but its edit file remains: gets another name, so that it does not take the edits of another photo ($ending)', () async {
      put(saves.path, 'IMG_1.JPG$ending', '{}');
      final inbox = await open();
      put(inbox.path, 'IMG_1.JPG', 'new');
      await sweepTwice(inbox);
      expect(saved, ['IMG_1_1.JPG']);
      await inbox.close();
    });
  }

  test('without an extension: no dot at the end', () async {
    final inbox = await open();
    put(inbox.path, 'capt0000', 'x');
    await sweepTwice(inbox);
    expect(saved, ['capt0000']);
    await inbox.close();
  });

  test('an incomplete transfer is not moved, and closing deletes it; one whose size still changes waits until it stops', () async {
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

  test('closing moves the rest without waiting for a second look', () async {
    final inbox = await open();
    put(inbox.path, 'IMG_3.JPG', 'x');
    await inbox.close();
    expect(saved, ['IMG_3.JPG']);
    expect(names(saves.path), ['IMG_3.JPG']);
  });

  test('the save folder is gone: photos stay in the inbox, reported once; they move when it is back, and another loss is reported again', () async {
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
    expect(names(inbox.path), ['IMG_3.JPG'], reason: 'something is still waiting to move, so the inbox stays');
  });

  test('a failed rename: the file stays in the inbox, and no empty placeholder remains', () async {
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

  test('several looks at once do not move a photo twice', () async {
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'one');
    await inbox.sweep();
    await Future.wait([inbox.sweep(), inbox.sweep(), inbox.sweep()]);
    expect(saved, ['IMG_1.JPG']);
    await inbox.close();
    expect(names(saves.path), ['IMG_1.JPG']);
  });

  test('inboxes left by earlier runs: complete photos are moved out; those untouched for a day are deleted, recent ones stay, and other folders are not touched', () async {
    final time = DateTime.now();
    Directory leave(String name) => Directory(p.join(saves.path, name))..createSync();
    final mine = await open(at: time);
    final recent = leave('lightkiln-in-20260101-000000');
    put(recent.path, 'IMG_1.JPG', 'one');
    put(recent.path, 'tmpfile000', 'half');
    final other = leave('lightkiln-in-notes');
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

  test('while the save folder is watched, a photo comes in only once', () async {
    final watcher = TetherWatcher(saves.path);
    await watcher.start();
    final shots = <String>[];
    final sub = watcher.onShot.listen((f) => shots.add(p.basename(f.path)));
    put(saves.path, 'IMG_1.JPG', 'old');
    final inbox = await open();
    put(inbox.path, 'IMG_1.JPG', 'new');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(shots, ['IMG_1.JPG'], reason: 'files in the inbox do not count');
    await sweepTwice(inbox);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(shots, ['IMG_1.JPG', 'IMG_1_1.JPG']);
    await sub.cancel();
    watcher.dispose();
    await inbox.close();
  });

  test('the log says how many photos the watched folder has, or why it cannot be watched', () async {
    put(saves.path, 'IMG_1.JPG', 'one');
    put(saves.path, 'notes.txt', 'none');
    final watcher = TetherWatcher(saves.path);
    addTearDown(watcher.dispose);
    expect(await logLines(watcher.start), ['[Tether] watching a folder with 1 photos']);
    final lines = await logLines(
      () => expectLater(TetherWatcher(p.join(root.path, '照片')).start(), throwsException),
    );
    expect(lines, ['[Tether] cannot watch the folder: it does not exist (non-ASCII path)']);
  });

  test('recognizes files in the inbox', () {
    final root = p.join('a', 'b');
    expect(TetherInbox.contains(root, p.join(root, 'lightkiln-in-20260304-050607', 'x.jpg')), isTrue);
    expect(TetherInbox.contains(root, p.join(root, 'lightkiln-in-20260304-050607')), isFalse);
    expect(TetherInbox.contains(root, p.join(root, 'x.jpg')), isFalse);
    expect(TetherInbox.contains(root, p.join(root, 'lightkiln-in-notes', 'x.jpg')), isFalse);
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
