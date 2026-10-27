// 能力回归测试（spike S6）：原子写依赖的文件系统行为
//
// lib/persistence/atomic_file.dart 的做法是「同目录写 tmp → flush → rename 覆盖」。
// 这里固定它依赖的平台行为，Flutter / Dart 升级或换平台时先看这里是否还成立：
//   1. 同目录 rename 能直接覆盖已有文件（Windows 上不需要 ReplaceFileW）；
//   2. Windows 上目标文件被别的句柄打开时 rename 失败（osError 5 / 32），关闭后重试成功，
//      所以 atomic_file 要重试；POSIX 上直接成功；
//   3. 不可写的目录里创建 tmp 失败并抛 FileSystemException，原文件不受影响；
//   4. 并发读者只会读到完整的旧内容或新内容。
//
// 主机上随 `flutter test` 运行。Android 上用 `flutter run` 在设备上跑：
//   flutter run test/fs_rename_capability_test.dart -d <device> \
//     --dart-define=E4PIX_FS_TEST_DIR=/storage/emulated/0/Download/e4pix_s6 \
//     --dart-define=E4PIX_FS_RO_DIR=/system/etc
// （E4PIX_FS_TEST_DIR 需要 app 有「所有文件访问权限」；E4PIX_FS_RO_DIR 是一个 app 不可写的目录）

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _testDirDefine = String.fromEnvironment('E4PIX_FS_TEST_DIR');
const _roDirDefine = String.fromEnvironment('E4PIX_FS_RO_DIR');

void main() {
  late Directory dir;

  setUp(() async {
    if (_testDirDefine.isNotEmpty) {
      // 不用 recursive：Android 上 /data/user/0 不可读，递归创建会在检查父目录时失败
      final base = Directory(_testDirDefine);
      if (!await base.exists()) await base.create();
      dir = await base.createTemp('cap_');
    } else {
      dir = await Directory.systemTemp.createTemp('e4pix_fs_cap_');
    }
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('同目录 rename 覆盖已有文件：目标变成新内容，tmp 消失', () async {
    final target = File(p.join(dir.path, 'a.e4pix.json'))
      ..writeAsStringSync('OLD');
    final tmp = File('${target.path}.tmp-1')..writeAsStringSync('NEW');

    await tmp.rename(target.path);

    expect(target.readAsStringSync(), 'NEW');
    expect(tmp.existsSync(), isFalse);
    expect(dir.listSync().map((e) => p.basename(e.path)), ['a.e4pix.json']);
  });

  test('目标被另一个句柄打开时 rename：Windows 失败、关闭后重试成功；POSIX 直接成功', () async {
    final target = File(p.join(dir.path, 'b.e4pix.json'))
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
        expect(target.readAsStringSync(), 'OLD', reason: '失败的 rename 不应动原文件');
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

  test('不可写目录：创建 tmp 抛 FileSystemException，原文件不变', () async {
    final ro = await _makeReadOnlyDir(dir);
    if (ro == null) {
      markTestSkipped('无法在本平台 / 当前用户下构造只读目录');
      return;
    }
    try {
      final existing = File(p.join(ro.dir.path, 'c.e4pix.json'));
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

  test('并发读者只会读到完整的旧内容或新内容', () async {
    final target = File(p.join(dir.path, 'd.e4pix.json'));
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
      // Windows 上读者打开文件期间 rename 会失败（见上一个用例），和 atomic_file 一样重试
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

    expect(stats[0] as int, greaterThan(0), reason: '读者没有读到任何内容');
    expect(stats[1], 0, reason: '读到了不完整的内容');
  });
}

/// 读者 isolate：循环读目标文件，统计读到的不完整内容。打开失败（Windows 上 rename
/// 的瞬间会有 sharing violation）不算不完整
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
      // 打开失败，下一轮再读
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

/// 构造一个当前进程不可写的目录：Windows 用 ACL 拒绝写入，POSIX 用 chmod 555；
/// 也可以用 E4PIX_FS_RO_DIR 指定一个现成的只读目录（Android）。构造后先探测一次，
/// 仍然可写（例如 root 用户）就返回 null
Future<_ReadOnlyDir?> _makeReadOnlyDir(Directory parent) async {
  if (_roDirDefine.isNotEmpty) {
    return _ReadOnlyDir(Directory(_roDirDefine), null, () async {});
  }
  final ro = await Directory(p.join(parent.path, 'ro')).create();
  const content = 'OLD';
  File(p.join(ro.path, 'c.e4pix.json')).writeAsStringSync(content);

  Future<void> Function() restore;
  if (Platform.isWindows) {
    final user = Platform.environment['USERNAME'];
    if (user == null) return null;
    // 拒绝「创建文件 / 写数据 / 删除子项」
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
