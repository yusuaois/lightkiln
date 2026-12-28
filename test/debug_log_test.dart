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

import 'package:lightkiln/screens/debug_log_screen.dart';
import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/utils/monotonic.dart';

import 'helpers/temp_dir.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late File log;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_debug_log_');
    log = File(p.join(dir.path, 'Lightkiln', 'debug_log.txt'))..parent.createSync();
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

  /// First lines of the entries now in the file, without their timestamps.
  List<String> written() => [
    if (log.existsSync())
      for (final l in log.readAsLinesSync()) l.substring(l.indexOf('] ') + 2),
  ];

  test('while off, no path is given out and neither the main isolate nor a background one writes; once on, both write', () async {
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

  test('messages logged while off stay in memory and are not added to the file later', () async {
    final service = await start(enabled: false);
    service.add('[A] before');
    await background(service, '[A] background');
    await pumpEventQueue();
    expect(messages(service), ['[A] before', '[A] background']);
    expect(log.existsSync(), isFalse);
    service.enabled = true;
    service.add('[A] after');
    await background(service, '[A] background writes the file');
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['[A] before', '[A] background', '[A] after', '[A] background writes the file']);
    expect(written(), ['[A] after', '[A] background writes the file']);
  });

  test('messages logged before the old log has been read come after it', () async {
    log.writeAsStringSync('[2026-03-04 05:06:07] old\n');
    final service = create(enabled: false)..add('early');
    await service.ensureLoaded();
    expect(messages(service), ['old', 'early']);
  });

  test('a report includes the last week, background entries too, and the whole log is exported', () async {
    log.writeAsStringSync('[2026-02-27 05:06:07] old\n[2026-03-01 05:06:07] on Sunday\n');
    final service = await start();
    Future<List<String>> recent() async =>
        [for (final e in await service.recent(now: DateTime(2026, 3, 7))) e.message];
    expect(await recent(), ['on Sunday']);
    await background(service, 'worker');
    expect(await recent(), ['on Sunday', 'worker']);
    await background(service, 'worker again');
    expect([for (final e in await service.complete()) e.message], ['old', 'on Sunday', 'worker', 'worker again']);
  });

  test('the main isolate and a background one take turns: every line is in the file at once, and none overwrites another', () async {
    final service = await start();
    final expected = <String>[];
    for (var i = 0; i < 4; i++) {
      service.add('main $i');
      expect(written(), expected..add('main $i'));
      await background(service, 'background $i, a line longer than the one from the main isolate');
      expect(written(), expected..add('background $i, a line longer than the one from the main isolate'));
    }
  });

  test('lines logged while a long old log is being read come after it in the file, which is still shortened', () async {
    final sink = log.openSync(mode: FileMode.writeOnly);
    while (sink.positionSync() < 5 << 20) {
      sink.writeStringSync('[2026-03-04 05:06:07] ${'x' * 1000}\n' * 100);
    }
    sink.closeSync();

    final service = create();
    var loaded = false;
    final loading = service.ensureLoaded().whenComplete(() => loaded = true);
    final early = <String>[];
    while (!loaded) {
      service.add(([...early, 'early ${early.length}']).last);
      early.add('early ${early.length}');
      await Future<void>.delayed(Duration.zero);
    }
    await loading;
    final kept = written();
    expect(kept.sublist(kept.length - early.length), early);
    expect(log.lengthSync(), inInclusiveRange((1 << 20) - 1100, (1 << 20) + 60 * early.length));

    service.add('after');
    await background(service, 'worker');
    final expected = [...early, 'after', 'worker'];
    expect(written().sublist(written().length - expected.length), expected);
    await service.syncNewEntriesFromDisk();
    expect(messages(service).sublist(service.length - expected.length), expected);
  });

  test('of a 5 MB old log only the end is kept: the last 2000 entries are right and the first one is a whole line', () async {
    String line(int i) => '[2026-03-04 05:06:07] [Photo] entry $i ${'x' * 60}';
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
      expect('[2026-03-04 05:06:07] ${e.message}', line(count - DebugLogService.maxEntries + i));
      expect(e.time, DateTime(2026, 3, 4, 5, 6, 7));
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

  test('a log under 4 MB is left alone', () async {
    final text = [for (var i = 0; i < 40000; i++) '[2026-03-04 05:06:07] line $i\n'].join();
    log.writeAsStringSync(text);
    expect(log.lengthSync(), greaterThan(1 << 20));
    final service = await start();
    expect(service.length, DebugLogService.maxEntries);
    expect(service.entries.last.message, 'line 39999');
    expect(log.readAsStringSync(), text);
  });

  for (final mainFirst in [true, false]) {
    test('one line with Chinese text from the main isolate and one from the background, ${mainFirst ? 'main' : 'background'} first: each is read back once', () async {
      final service = await start();
      if (mainFirst) service.add('[Sidecar] 存好了');
      await background(service, '[RawBridge] 解码 照片.ARW');
      if (!mainFirst) service.add('[Sidecar] 存好了');
      for (var i = 0; i < 2; i++) {
        await service.syncNewEntriesFromDisk();
        expect(messages(service)..sort(), ['[RawBridge] 解码 照片.ARW', '[Sidecar] 存好了']);
      }
      // Later messages are read back too.
      await background(service, 'one more');
      service.add('main');
      await background(service, 'last one');
      await service.syncNewEntriesFromDisk();
      expect(messages(service), hasLength(5));
      expect(messages(service).toSet(), hasLength(5));
    });
  }

  test('an entry with several lines or characters that UTF-8 cannot encode is not repeated, and later ones are right', () async {
    final service = await start();
    service.add('[Error] first line\nsecond line\r\n[2026] third line');
    service.add('half a \uD800 surrogate');
    service.add('after');
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['[Error] first line\nsecond line\r\n[2026] third line', 'half a \uD800 surrogate', 'after', 'worker']);
  });

  test('after a restart an entry still has all its lines, whichever isolate wrote it', () async {
    const error = '[Export] failed: disk full\n#0      write (package:lightkiln/a.dart:1)\n\n#1      main (package:lightkiln/b.dart:2)';
    final before = await start();
    before.add('$error\n');
    await background(before, '[RawBridge] $error\n');
    before.add('[Export] next');
    await before.syncNewEntriesFromDisk();
    final expected = [error, '[RawBridge] $error', '[Export] next'];
    expect(messages(before), expected);

    final after = await start();
    expect(messages(after), expected);
    expect(after.entries.map((e) => e.level), ['error', 'error', 'info']);
  });

  test('entries from the background stand where they belong by time, not at the end', () async {
    final service = await start();
    for (var i = 0; i < 3; i++) {
      service.add('main $i');
      await background(service, 'background $i');
    }
    service.add('main 3');
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['main 0', 'background 0', 'main 1', 'background 1', 'main 2', 'background 2', 'main 3']);
  });

  test('the time has milliseconds, and older entries without them are still read', () async {
    log.writeAsStringSync('[2026-03-04 05:06:07] old\n[2026-03-04 05:06:07.089] new\n');
    final service = await start();
    expect([for (final e in service.entries) e.time], [DateTime(2026, 3, 4, 5, 6, 7), DateTime(2026, 3, 4, 5, 6, 7, 89)]);
    expect(messages(service), ['old', 'new']);
    expect(service.entries.last.toLine(), '[2026-03-04 05:06:07.089] new');
  });

  test('a line the background has half written is read once it is complete, without splitting Chinese characters', () async {
    final service = await start();
    final bytes = utf8.encode('[2026-03-04 05:06:07] 写完了\n');
    log.writeAsBytesSync(bytes.sublist(0, 25));
    await service.syncNewEntriesFromDisk();
    expect(messages(service), isEmpty);
    log.writeAsBytesSync(bytes.sublist(25), mode: FileMode.append);
    await service.syncNewEntriesFromDisk();
    expect(messages(service), ['写完了']);
  });

  test('a half-written line continued by the main isolate affects only that entry', () async {
    final service = await start();
    log.writeAsStringSync('[2026-03-04 05:06:07] half');
    service.add('main 1');
    await service.syncNewEntriesFromDisk();
    service.add('main 2');
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service).where((m) => m == 'main 2' || m == 'worker'), hasLength(2));
  });

  test('invalid bytes do not stop the read or lose later lines', () async {
    final service = await start();
    log.writeAsBytesSync([...utf8.encode('[2026-03-04 05:06:07] '), 0xff, 0xfe, 10]);
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service).last, 'worker');
  });

  test('a file shortened by another program is read on from its new end', () async {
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

  test('clearing empties the file too, and a read in progress is discarded', () async {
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

  test('many messages while no log page is open: at most 2000 are kept, with none from the background lost or repeated', () async {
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

  test('a full log still tells the log page of new entries, from the background too', () async {
    final service = await start();
    for (var i = 0; i < DebugLogService.maxEntries; i++) {
      service.add('main $i');
    }
    await service.syncNewEntriesFromDisk();
    expect(service.length, DebugLogService.maxEntries);
    var told = 0;
    service.changes.addListener(() => told++);

    service.add('one more');
    expect(told, 1);
    await background(service, 'worker');
    await service.syncNewEntriesFromDisk();
    expect(messages(service).last, 'worker');
    expect(told, 2);
    await service.syncNewEntriesFromDisk();
    expect(told, 2, reason: 'nothing new was read');
  });

  test('of a message that comes again and again only five are kept, then its number; what was logged before stays', () async {
    var now = Duration.zero;
    debugMonotonicNow = () => now;
    addTearDown(() => debugMonotonicNow = null);
    final service = await start();
    service.add('[Photo] opened');
    // The first line counts: the edits below it change while a slider moves.
    String failure(int i) => '[Preview] failed: lost device\nedits: exposure $i\n#0      render';
    void frames(int count) {
      for (var i = 0; i < count; i++) {
        now += const Duration(milliseconds: 16);
        service.add(failure(i));
      }
    }

    frames(600);
    expect(messages(service), ['[Photo] opened', for (var i = 0; i < 5; i++) failure(i)]);
    // It goes on: every ten seconds only the number.
    frames(1300);
    expect(messages(service).skip(6), [
      '[Log] left out 619 repeats of: [Preview] failed: lost device',
      '[Log] left out 625 repeats of: [Preview] failed: lost device',
      '[Log] left out 625 repeats of: [Preview] failed: lost device',
    ]);

    // A report counts the ones since then too.
    await service.recent();
    expect(messages(service).last, '[Log] left out 26 repeats of: [Preview] failed: lost device');
    // After a pause it counts as new.
    now += const Duration(seconds: 11);
    service.add('[Photo] opened');
    now += const Duration(seconds: 11);
    service.add(failure(0));
    expect(messages(service).last, failure(0));
    // After the log was cleared too.
    frames(5);
    await service.clear();
    service.add(failure(1));
    expect(messages(service), [failure(1)]);
  });

  test('messages about failures count as errors, others do not', () {
    for (final (message, level) in [
      ('[Export] failed: disk full', 'error'),
      ('[Sidecar] cannot write a.jpg: Access denied', 'error'),
      ('[RawMerge] Could not delete a.dng', 'error'),
      ('[RawBridge] decoded a.nef: damaged data (3)', 'error'),
      ('[AI] skip "a.nef": another photo is open', 'warning'),
      ('[Photo] open a.nef', 'info'),
    ]) {
      expect(DebugLogService.parseTagAndLevel(message).$2, level, reason: message);
    }
  });

  test('two exports in the same minute give two files', () async {
    final target = Directory(p.join(dir.path, 'out'))..createSync();
    final source = File(p.join(dir.path, 'lightkiln_log_20260304_0506.txt'));
    for (final (text, name) in [('one', 'lightkiln_log_20260304_0506.txt'), ('two', 'lightkiln_log_20260304_0506_1.txt')]) {
      source.writeAsStringSync(text);
      final saved = await saveExportedLog(target.path, source);
      expect(p.basename(saved.path), name);
      expect(saved.readAsStringSync(), text);
    }
    expect(File(p.join(target.path, 'lightkiln_log_20260304_0506.txt')).readAsStringSync(), 'one');
  });
}
