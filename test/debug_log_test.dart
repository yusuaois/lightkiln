// The debug log: nothing is written while it is off, startup reads only the end of the file, and
// lines written by background isolates are read back without loss or duplicates.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/screens/debug_log_screen.dart';
import 'package:e4pix/services/debug/debug_log_service.dart';

import 'helpers/temp_dir.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late File log;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('e4pix_debug_log_');
    log = File(p.join(dir.path, 'debug_log.txt'));
    addTearDown(() => deleteTempDir(dir));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
  });

  /// A new service on the same file. Closes the log file at the end of the test, since Windows
  /// cannot delete the temp folder while it is open.
  DebugLogService create({bool enabled = true}) {
    SharedPreferences.setMockInitialValues({'debug_log_enabled': enabled});
    final service = DebugLogService();
    addTearDown(service.dispose);
    return service;
  }

  /// Starts the app.
  Future<DebugLogService> start({bool enabled = true}) async {
    final service = create(enabled: enabled);
    await service.ensureLoaded();
    return service;
  }

  /// Logs a message from a background isolate the way the app does.
  Future<void> background(DebugLogService service, String message) {
    final path = service.logFilePath;
    return Isolate.run(() {
      DebugLogService.setupIsolateLogging(logFilePath: path);
      debugPrint(message);
    });
  }

  List<String> messages(DebugLogService service) => [for (final e in service.entries) e.message];

  /// Lines now in the file, without their timestamps.
  List<String> written() => [
    if (log.existsSync())
      for (final l in log.readAsLinesSync()) l.substring(l.indexOf('] ') + 2),
  ];

  test('关着：没有路径可给，主线程、后台都不写；打开之后都写', () async {
    final service = await start(enabled: false);
    expect(service.logFilePath, isNull);
    service.add('main');
    await background(service, 'worker');
    expect(log.existsSync(), isFalse);

    service.enabled = true;
    expect(service.logFilePath, log.path);
    service.add('main');
    await background(service, 'worker');
    expect(written(), ['main', 'worker']);

    service.enabled = false;
    expect(service.logFilePath, isNull);
    await background(service, 'worker again');
    expect(written(), hasLength(2));

    // Once switched off, the file is closed: it can be deleted, and switching on again writes a new
    // one.
    log.deleteSync();
    service.enabled = true;
    service.add('again');
    expect(written(), ['again']);
  });

  test('关着时记的只留在内存里；打开之后才写进文件，之前的不补写', () async {
    final service = await start(enabled: false);
    service.add('[A] before');
    await background(service, '[A] 后台');
    await pumpEventQueue();
    expect(messages(service), ['[A] before', '[A] 后台']);
    expect(log.existsSync(), isFalse);
    service.enabled = true;
    service.add('[A] after');
    await background(service, '[A] 后台写文件');
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['[A] before', '[A] 后台', '[A] after', '[A] 后台写文件']);
    expect(written(), ['[A] after', '[A] 后台写文件']);
  });

  test('旧日志读完之前记的，排在旧日志后面', () async {
    log.writeAsStringSync('[2026-03-04 05:06:07] old\n');
    final service = create(enabled: false)..add('early');
    await service.ensureLoaded();
    expect(messages(service), ['old', 'early']);
  });

  test('反馈时带上的：最近两天，最多 1000 条，后台写的也有', () async {
    log.writeAsStringSync('[2026-03-04 05:06:07] old\n[2026-03-06 05:06:07] yesterday\n');
    final service = await start();
    Future<List<String>> recent() async =>
        [for (final e in await service.recent(now: DateTime(2026, 3, 7))) e.message];
    expect(await recent(), ['yesterday']);
    await background(service, 'worker');
    expect(await recent(), ['yesterday', 'worker']);
    for (var i = 0; i < 1100; i++) {
      service.add('main $i');
    }
    expect(await recent(), hasLength(1000));
    expect((await recent()).last, 'main 1099');
  });

  test('主线程、后台轮着写：每一行记下就在文件里，谁也不盖掉谁', () async {
    final service = await start();
    final expected = <String>[];
    for (var i = 0; i < 4; i++) {
      service.add('主线程 $i');
      expect(written(), expected..add('主线程 $i'));
      await background(service, '后台 $i，比主线程的那一行长一些');
      expect(written(), expected..add('后台 $i，比主线程的那一行长一些'));
    }
  });

  test('正在读很长的旧日志时记的行：等读完才往文件里写，文件照样换成短的', () async {
    final sink = log.openSync(mode: FileMode.writeOnly);
    while (sink.positionSync() < 5 << 20) {
      sink.writeStringSync('[2026-03-04 05:06:07] ${'x' * 1000}\n' * 100);
    }
    sink.closeSync();

    final service = create();
    var loaded = false;
    final loading = service.ensureLoaded().whenComplete(() => loaded = true);
    while (!loaded) {
      service.add('early');
      await Future<void>.delayed(Duration.zero);
    }
    await loading;
    expect(log.lengthSync(), inInclusiveRange((1 << 20) - 1100, 1 << 20));
    expect(written().where((m) => m == 'early'), isEmpty);

    service.add('after');
    await background(service, 'worker');
    expect(written().sublist(written().length - 2), ['after', 'worker']);
    await service.syncNewEntriesFromDisk();
    expect(messages(service).sublist(service.length - 2), ['after', 'worker']);
  });

  test('旧的日志有 5 MB：只留下末尾，最后 2000 条都对，第一条是完整的一行', () async {
    String line(int i) => '[2026-03-04 05:06:07] [照片] 第 $i 条 ${'x' * 60}';
    var count = 0;
    final sink = log.openSync(mode: FileMode.writeOnly);
    while (sink.positionSync() < 5 << 20) {
      sink.writeStringSync([for (var i = 0; i < 1000; i++) '${line(count + i)}\n'].join());
      count += 1000;
    }
    sink.closeSync();

    final service = await start();
    expect(service.length, DebugLogService.maxEntries);
    for (final (i, e) in service.entries.indexed) {
      expect(e.toLine(), line(count - DebugLogService.maxEntries + i));
    }
    final kept = log.readAsLinesSync();
    expect(log.lengthSync(), inInclusiveRange((1 << 20) - 200, 1 << 20));
    expect(kept.last, line(count - 1));
    expect(kept.first, line(count - kept.length));

    // Writing and reading go on correctly.
    service.add('new');
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service).sublist(DebugLogService.maxEntries - 2), ['new', 'worker']);
  });

  test('不到 4 MB 的不动它', () async {
    final text = [for (var i = 0; i < 40000; i++) '[2026-03-04 05:06:07] line $i\n'].join();
    log.writeAsStringSync(text);
    expect(log.lengthSync(), greaterThan(1 << 20));
    final service = await start();
    expect(service.length, DebugLogService.maxEntries);
    expect(service.entries.last.message, 'line 39999');
    expect(log.readAsStringSync(), text);
  });

  for (final mainFirst in [true, false]) {
    test('主线程写一行（有中文）、后台写一行，${mainFirst ? '主线程' : '后台'}先：读回来各一次', () async {
      final service = await start();
      if (mainFirst) service.add('[Sidecar] 存好了');
      await background(service, '[RawBridge] 解码 照片.ARW');
      if (!mainFirst) service.add('[Sidecar] 存好了');
      for (var i = 0; i < 2; i++) {
        await service.syncNewEntriesFromDisk();
        expect(messages(service)..sort(), ['[RawBridge] 解码 照片.ARW', '[Sidecar] 存好了']);
      }
      // Later messages are read back too.
      await background(service, '再来一条');
      service.add('main');
      await background(service, '最后一条');
      await service.syncNewEntriesFromDisk();
      expect(messages(service), hasLength(5));
      expect(messages(service).toSet(), hasLength(5));
    });
  }

  test('一条有几行、有编不进 UTF-8 的字：不重复，后面的对得上', () async {
    final service = await start();
    service.add('[Error] 第一行\n第二行\r\n[2026] 第三行');
    service.add('半个\uD800代理');
    service.add('after');
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['[Error] 第一行\n第二行\r\n[2026] 第三行', '半个\uD800代理', 'after', 'worker']);
  });

  test('后台写了一半的一行：等它写完再读，中文不会被切开', () async {
    final service = await start();
    final bytes = utf8.encode('[2026-03-04 05:06:07] 写完了\n');
    log.writeAsBytesSync(bytes.sublist(0, 25));
    await service.syncNewEntriesFromDisk();
    expect(messages(service), isEmpty);
    log.writeAsBytesSync(bytes.sublist(25), mode: FileMode.append);
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['写完了']);
  });

  test('写了一半的一行后面接上了主线程的：只有那一条受影响', () async {
    final service = await start();
    log.writeAsStringSync('[2026-03-04 05:06:07] half');
    service.add('main 1');
    await service.syncNewEntriesFromDisk();
    service.add('main 2');
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service).where((m) => m == 'main 2' || m == 'worker'), hasLength(2));
  });

  test('有坏的字节：照样读，后面的不丢', () async {
    final service = await start();
    log.writeAsBytesSync([...utf8.encode('[2026-03-04 05:06:07] '), 0xff, 0xfe, 10]);
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service).last, 'worker');
  });

  test('文件被别的程序换短了：从那里接着读', () async {
    final service = await start();
    service.add('a long line, longer than the new content');
    service.add('another one');
    await service.syncNewEntriesFromDisk();
    service.add('not read back yet');
    log.writeAsStringSync('');
    await service.syncNewEntriesFromDisk();
    service.add('after');
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service).sublist(3), ['after', 'worker']);
  });

  test('清空：文件也空了；清空的时候正在读的那一次不算数', () async {
    final service = await start();
    await background(service, 'old');
    final reading = service.syncNewEntriesFromDisk();
    await service.clear();
    await reading;
    expect(service.entries, isEmpty);
    expect(log.lengthSync(), 0);
    service.add('new');
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['new', 'worker']);
  });

  test('没有人开着日志页，写了很多条：最多留 2000 条，不丢后台的、不重复', () async {
    final service = await start();
    await background(service, 'worker');
    for (var i = 0; i < 2 * DebugLogService.maxEntries + 100; i++) {
      service.add('main $i');
      if (i % 500 == 0) await pumpEventQueue();
    }
    await service.syncNewEntriesFromDisk();
    await service.syncNewEntriesFromDisk();
    expect(service.length, DebugLogService.maxEntries);
    expect(messages(service).toSet(), hasLength(DebugLogService.maxEntries));
    expect(messages(service).last, 'main ${2 * DebugLogService.maxEntries + 99}');
  });

  test('同一分钟里导出两次：两份都在', () async {
    final target = Directory(p.join(dir.path, 'out'))..createSync();
    final source = File(p.join(dir.path, 'e4pix_log_20260304_0506.txt'));
    for (final (text, name) in [('one', 'e4pix_log_20260304_0506.txt'), ('two', 'e4pix_log_20260304_0506_1.txt')]) {
      source.writeAsStringSync(text);
      final saved = await saveExportedLog(target.path, source);
      expect(p.basename(saved.path), name);
      expect(saved.readAsStringSync(), text);
    }
    expect(File(p.join(target.path, 'e4pix_log_20260304_0506.txt')).readAsStringSync(), 'one');
  });
}
