// File system behavior that atomic writes rely on. lib/persistence/atomic_file.dart writes a temp
// file in the same folder, flushes it and renames it over the target. Check this file first after a
// Flutter or Dart update or on a new platform.
//
// 1. A rename within a folder replaces an existing file (no ReplaceFileW needed on Windows).
// 2. On Windows the rename fails while another handle has the target open (osError 5 or 32) and
//    works once it is closed, so atomic_file retries. On POSIX it works at once.
// 3. In a folder that is not writable, creating the temp file throws FileSystemException and the
//    original is unaffected.
// 4. Concurrent readers see only the complete old or new content.
//
// Runs on the host with `flutter test`, and on Android with `flutter run`:
//
//   flutter run test/fs_rename_capability_test.dart -d <device> \
//     --dart-define=LIGHTKILN_FS_TEST_DIR=/storage/emulated/0/Download/lightkiln_s6 \
//     --dart-define=LIGHTKILN_FS_RO_DIR=/system/etc
//
// LIGHTKILN_FS_TEST_DIR needs the "All files access" permission. LIGHTKILN_FS_RO_DIR is a folder the app
// cannot write to.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _testDirDefine = String.fromEnvironment('LIGHTKILN_FS_TEST_DIR');
const _roDirDefine = String.fromEnvironment('LIGHTKILN_FS_RO_DIR');

void main() {
  late Directory dir;

  setUp(() async {
    if (_testDirDefine.isNotEmpty) {
      // Not recursive: /data/user/0 is not readable on Android, so a recursive create would fail
      // while checking the parents.
      final base = Directory(_testDirDefine);
      if (!await base.exists()) await base.create();
      dir = await base.createTemp('cap_');
    } else {
      dir = await Directory.systemTemp.createTemp('lightkiln_fs_cap_');
    }
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('a rename within a folder replaces an existing file: new content, no temp file left', () async {
    final target = File(p.join(dir.path, 'a.lightkiln.json'))
      ..writeAsStringSync('OLD');
    final tmp = File('${target.path}.tmp-1')..writeAsStringSync('NEW');

    await tmp.rename(target.path);

    expect(target.readAsStringSync(), 'NEW');
    expect(tmp.existsSync(), isFalse);
    expect(dir.listSync().map((e) => p.basename(e.path)), ['a.lightkiln.json']);
  });

  test('renaming onto a file open in another handle fails on Windows and works after closing it; on POSIX it works at once', () async {
    final target = File(p.join(dir.path, 'b.lightkiln.json'))
      ..writeAsStringSync('OLD');
    final tmp = File('${target.path}.tmp-1')..writeAsStringSync('NEW');
    final reader = await target.open();

    if (Platform.isWindows) {
      try {
        await expectLater(
          tmp.rename(target.path),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.osError?.errorCode,
              'osError',
              anyOf(5, 32), // ERROR_ACCESS_DENIED / ERROR_SHARING_VIOLATION
            ),
          ),
        );
        expect(target.readAsStringSync(), 'OLD', reason: 'a failed rename must not touch the original');
      } finally {
        await reader.close();
      }
      await tmp.rename(target.path);
    } else {
      await tmp.rename(target.path);
      await reader.close();
    }
    expect(target.readAsStringSync(), 'NEW');
  });

  test('in a read-only folder, creating the temp file throws FileSystemException and the original stays', () async {
    final ro = await _makeReadOnlyDir(dir);
    if (ro == null) {
      markTestSkipped('cannot create a read-only folder on this platform or as this user');
      return;
    }
    try {
      final existing = File(p.join(ro.dir.path, 'c.lightkiln.json'));
      final before = ro.existingContent;
      expect(
        () => File('${existing.path}.tmp-1').writeAsStringSync('NEW'),
        throwsA(isA<FileSystemException>()),
      );
      if (before != null) expect(existing.readAsStringSync(), before);
    } finally {
      await ro.restore();
    }
  });

  test('concurrent readers see only the complete old or new content', () async {
    final target = File(p.join(dir.path, 'd.lightkiln.json'));
    final body = 'x' * 100000;
    target.writeAsStringSync('A$body');

    final fromReader = ReceivePort();
    final events = StreamIterator(fromReader);
    final iso = await Isolate.spawn(_reader, [
      target.path,
      body.length + 1,
      fromReader.sendPort,
    ]);
    await events.moveNext();
    final stopReader = events.current as SendPort;

    for (var i = 0; i < 200; i++) {
      final tmp = File('${target.path}.tmp-$i')
        ..writeAsStringSync('${i.isEven ? 'B' : 'A'}$body', flush: true);
      // On Windows the rename fails while a reader has the file open (see the test above). Retry as
      // atomic_file does.
      for (var attempt = 0; ; attempt++) {
        try {
          await tmp.rename(target.path);
          break;
        } on FileSystemException {
          if (attempt >= 50) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }
    }
    stopReader.send(null);
    await events.moveNext();
    final stats = events.current as List;
    iso.kill();
    fromReader.close();

    expect(stats[0] as int, greaterThan(0), reason: 'the readers read nothing');
    expect(stats[1], 0, reason: 'incomplete content was read');
  });
}

/// Reader isolate: reads the target in a loop and counts incomplete content. A failed open (a
/// sharing violation on Windows during the rename) does not count.
Future<void> _reader(List<Object> args) async {
  final path = args[0] as String;
  final expectedLength = args[1] as int;
  final out = args[2] as SendPort;
  final ctl = ReceivePort();
  out.send(ctl.sendPort);
  var stop = false;
  ctl.listen((_) => stop = true);
  var reads = 0, torn = 0;
  while (!stop) {
    try {
      final s = File(path).readAsStringSync();
      reads++;
      if (s.length != expectedLength || (s[0] != 'A' && s[0] != 'B')) torn++;
    } on FileSystemException {
      // The open failed. Try again in the next round.
    }
    await Future<void>.delayed(Duration.zero);
  }
  out.send([reads, torn]);
}

class _ReadOnlyDir {
  final Directory dir;
  final String? existingContent;
  final Future<void> Function() restore;
  _ReadOnlyDir(this.dir, this.existingContent, this.restore);
}

/// Creates a folder this process cannot write to: an ACL that denies writes on Windows, chmod 555
/// on POSIX, or an existing folder given in LIGHTKILN_FS_RO_DIR (Android). Returns null when a probe
/// shows that it is still writable, as for root.
Future<_ReadOnlyDir?> _makeReadOnlyDir(Directory parent) async {
  if (_roDirDefine.isNotEmpty) {
    return _ReadOnlyDir(Directory(_roDirDefine), null, () async {});
  }
  final ro = await Directory(p.join(parent.path, 'ro')).create();
  const content = 'OLD';
  File(p.join(ro.path, 'c.lightkiln.json')).writeAsStringSync(content);

  Future<void> Function() restore;
  if (Platform.isWindows) {
    final user = Platform.environment['USERNAME'];
    if (user == null) return null;
    // Deny creating files, writing data and deleting children.
    final r = await Process.run('icacls', [
      ro.path,
      '/deny',
      '$user:(OI)(CI)(WD,AD,DC)',
    ]);
    if (r.exitCode != 0) return null;
    restore = () async {
      await Process.run('icacls', [ro.path, '/remove:d', user]);
    };
  } else {
    final r = await Process.run('chmod', ['555', ro.path]);
    if (r.exitCode != 0) return null;
    restore = () async {
      await Process.run('chmod', ['755', ro.path]);
    };
  }

  try {
    File(p.join(ro.path, 'probe')).writeAsStringSync('');
    await restore();
    return null;
  } on FileSystemException {
    return _ReadOnlyDir(ro, content, restore);
  }
}
