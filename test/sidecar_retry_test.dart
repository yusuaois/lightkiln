// Edits that were not saved: how many are written at the same time, when to try again, and how
// notices are merged.
//
// Timers are fake (the clock of `testWidgets`, which only `pump(duration)` advances). File access
// is real (`step` lets it run for a while).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

const _grid = SourceInfo(600, 400);

/// Fake writes that are let through one by one. The rating tells the requests apart.
class _FakeDisk {
  /// Writes that started, in order, as path:rating.
  final started = <String>[];

  /// Content that was written.
  final content = <String, int>{};
  final _open = <String, Completer<void>>{};
  int most = 0;

  Future<void> write(String path, SidecarWriteRequest r) async {
    expect(_open, isNot(contains(path)), reason: '同一张同时写了两次');
    started.add('$path:${r.rating}');
    final gate = _open[path] = Completer<void>();
    if (_open.length > most) most = _open.length;
    try {
      await gate.future;
      content[path] = r.rating;
    } finally {
      _open.remove(path);
    }
  }

  Future<void> finish(String path, {Object? error}) async {
    error == null ? _open[path]!.complete() : _open[path]!.completeError(error);
    await pumpEventQueue();
  }
}

SidecarWriteRequest _request(int rating) => SidecarWriteRequest(null, rating, ShotFlag.none);

void main() {
  group('同时写几张', () {
    late _FakeDisk disk;
    setUp(() => disk = _FakeDisk());

    test('最多四张；名额空出来时，当前这张先写', () async {
      final writer = SidecarWriter(disk.write, first: () => 'i');
      const paths = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i'];
      for (final path in paths) {
        writer.writeNow(path, _request(1));
      }
      expect(disk.started, ['a:1', 'b:1', 'c:1', 'd:1']);
      await disk.finish('b');
      expect(disk.started.last, 'i:1');
      for (final path in ['a', 'c', 'd', 'i', 'e', 'f', 'g', 'h']) {
        await disk.finish(path);
      }
      await writer.flushAll();
      expect(disk.started, ['a:1', 'b:1', 'c:1', 'd:1', 'i:1', 'e:1', 'f:1', 'g:1', 'h:1']);
      expect(disk.content.keys, unorderedEquals(paths));
      expect(disk.most, SidecarWriter.maxConcurrent);
    });

    test('等名额的时候又来新的，只写新的；取消的不写', () async {
      final writer = SidecarWriter(disk.write);
      for (final path in ['a', 'b', 'c', 'd', 'e', 'f']) {
        writer.writeNow(path, _request(1));
      }
      writer.writeNow('e', _request(2));
      writer.cancel('f');
      await writer.flush('f').timeout(const Duration(seconds: 5));
      final flushed = writer.flush('e');
      await disk.finish('a');
      expect(disk.started.last, 'e:2');
      await disk.finish('e');
      await flushed.timeout(const Duration(seconds: 5));
      for (final path in ['b', 'c', 'd']) {
        await disk.finish(path);
      }
      await writer.flushAll();
      expect(disk.started, ['a:1', 'b:1', 'c:1', 'd:1', 'e:2']);
    });

    test('同一张连着来三次：从来不同时写两次，最后是第三次的', () async {
      final writer = SidecarWriter(disk.write);
      for (var i = 1; i <= 3; i++) {
        writer.writeNow('a', _request(i));
      }
      expect(disk.started, ['a:1']);
      await disk.finish('a');
      await disk.finish('a');
      await writer.flushAll();
      expect(disk.started, ['a:1', 'a:3']);
      expect(disk.content['a'], 3);
    });

    test('写入抛错：报出来，排在后面的照写，flushAll 正常返回', () async {
      final errors = <String>[];
      final writer = SidecarWriter(disk.write, onError: (path, e) => errors.add('$path $e'));
      writer.writeNow('a', _request(1));
      writer.writeNow('a', _request(2));
      final all = writer.flushAll();
      await disk.finish('a', error: 'broken');
      expect(errors, ['a broken']);
      expect(disk.started, ['a:1', 'a:2']);
      await disk.finish('a');
      await all;
      expect(disk.content['a'], 2);
    });

    test('都写完了的那一声抛错：等着的照样放行', () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final writer = SidecarWriter((_, _) async {}, onIdle: () => throw StateError('idle'));
        writer.writeNow('a', _request(1));
        await writer.flushAll().timeout(const Duration(seconds: 5));
      }, (e, _) => errors.add(e));
      expect(errors, [isA<StateError>()]);
    });

    testWidgets('同一张后来的请求顶掉先来的，不管各自等多久', (tester) async {
      final written = <int>[];
      final writer = SidecarWriter((_, r) async => written.add(r.rating));
      writer.schedule('a', _request(1), delay: const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
      writer.schedule('a', _request(2));
      await tester.pump(const Duration(seconds: 5));
      expect(written, [2]);
    });
  });

  group('提示合并', () {
    late StreamController<SidecarNotice> source;
    late List<String> shown;

    SidecarNotice failed(String path) => SidecarWriteFailedNotice(path, SidecarWriteFailed('$path 写不了'));
    SidecarNotice conflict(String path) => SidecarConflictNotice(path, SidecarConflictKind.changedOnDisk);

    void listen() {
      source = StreamController.broadcast();
      shown = [];
      final sub = mergeWriteFailures(source.stream).listen(
        (n) => shown.add(n is SidecarWriteFailedNotice ? '${n.result.message} +${n.more}' : n.rawPath),
      );
      addTearDown(sub.cancel);
    }

    testWidgets('300 毫秒里的几条写失败合成一条，写着第一张和另外几张', (tester) async {
      listen();
      for (final path in ['a', 'b', 'c', 'd', 'e']) {
        source.add(failed(path));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(shown, isEmpty);
      await tester.pump(const Duration(milliseconds: 50));
      expect(shown, ['a 写不了 +4']);

      source.add(failed('f'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(shown, ['a 写不了 +4', 'f 写不了 +0']);
    });

    testWidgets('别的提示照旧一条一条，不等', (tester) async {
      listen();
      source
        ..add(failed('a'))
        ..add(conflict('b'))
        ..add(failed('c'))
        ..add(conflict('d'));
      await tester.pump();
      expect(shown, ['b', 'd']);
      await tester.pump(const Duration(milliseconds: 300));
      expect(shown, ['b', 'd', 'a 写不了 +1']);
    });
  });

  group('再试', () {
    late Directory dir;
    late ProviderContainer c;
    late List<SidecarNotice> notices;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = Directory.systemTemp.createTempSync('e4pix_sidecar_retry_');
      c = ProviderContainer(
        overrides: [
          activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        ],
      );
      c.listen(documentProvider, (_, _) {});
      notices = [];
      final sub = SidecarService.notices.listen(notices.add);
      addTearDown(() async {
        SourceProbe.debugOverride = null;
        await sub.cancel();
        dir.deleteSync(recursive: true);
      });
    });

    SidecarSyncNotifier sync() => c.read(sidecarSyncProvider.notifier);
    ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);

    Future<void> step(WidgetTester tester) async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    Future<void> until(WidgetTester tester, bool Function() done, String what) async {
      final sw = Stopwatch()..start();
      while (!done()) {
        if (sw.elapsed.inSeconds >= 10) fail('等不到：$what');
        await step(tester);
      }
    }

    /// Waits until all writes are done. A write starts from a timer of the fake clock, and its
    /// later steps need `pump`, so waiting only in `runAsync` would never end.
    Future<void> settled(WidgetTester tester) async {
      var done = false;
      unawaited(sync().settle().then((_) => done = true));
      await until(tester, () => done, '都写完');
    }

    Future<List<String>> import(WidgetTester tester, List<String> names) async {
      final paths = [for (final name in names) p.join(dir.path, name)];
      await tester.runAsync(() async {
        for (final path in paths) {
          File(path)
            ..createSync(recursive: true)
            ..writeAsBytesSync([0, 1, 2, 3]);
        }
        await shots().addFiles(paths);
      });
      return paths;
    }

    void edit(String path, double exposure) {
      c.read(selectShotProvider)(shots().shotByPath(path)!);
      c
          .read(documentProvider.notifier)
          .apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: exposure)));
    }

    /// Puts a folder in the place of the edit file, so that it cannot be written.
    void block(String path) => Directory(SidecarService.sidecarPath(path)).createSync();
    void unblock(String path) => Directory(SidecarService.sidecarPath(path)).deleteSync();

    Map<String, dynamic>? onDisk(String path) {
      try {
        return jsonDecode(File(SidecarService.sidecarPath(path)).readAsStringSync()) as Map<String, dynamic>;
      } on FileSystemException catch (_) {
        return null;
      } on FormatException catch (_) {
        return null;
      }
    }

    double? diskExposure(String path) => ((onDisk(path)?['document'] as Map?)?['develop'] as Map?)?['exposure'] as double?;

    testWidgets('写不进去的隔 2、5、15、30、60、60 秒再试；写上了就停，下次从头数；原因相同只提示一次', (tester) async {
      final [path] = await import(tester, ['a.jpg']);
      block(path);
      edit(path, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, '第一次失败');

      for (final seconds in [2, 5, 15, 30, 60, 60]) {
        await tester.pump(Duration(milliseconds: seconds * 1000 - 1));
        expect(sync().debugRetryScheduled, isTrue, reason: '还不到 $seconds 秒');
        await tester.pump(const Duration(milliseconds: 1));
        expect(sync().debugRetryScheduled, isFalse, reason: '$seconds 秒到了，正在写');
        await until(tester, () => sync().debugRetryScheduled, '又失败一次');
      }
      expect(notices.map((n) => n.rawPath), [path]);

      unblock(path);
      await tester.pump(const Duration(seconds: 60));
      await until(tester, () => diskExposure(path) == 0.6, '自己写上');
      await settled(tester);
      expect(sync().debugRetryScheduled, isFalse);

      File(SidecarService.sidecarPath(path)).deleteSync();
      block(path);
      edit(path, 0.7);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, '又写不进去');
      await tester.pump(const Duration(seconds: 2));
      expect(sync().debugRetryScheduled, isFalse, reason: '从 2 秒开始');
      await until(tester, () => sync().debugRetryScheduled, '又失败一次');

      await tester.runAsync(() => c.read(sidecarEnabledProvider.notifier).set(false));
      expect(sync().debugRetryScheduled, isFalse, reason: '关掉自动保存就不试了');
      c.dispose();
    });

    testWidgets('还有没写完的时候不数下一次；读不出尺寸的也会再试', (tester) async {
      final [a, b] = await import(tester, ['a.jpg', 'b.jpg']);
      final probe = Completer<SourceInfo?>();
      SourceProbe.debugOverride = (path) => path == b ? probe.future : Future.value(_grid);
      block(a);
      shots().updateRating(b, 4);
      edit(a, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => notices.isNotEmpty, 'a 失败');
      await step(tester);
      expect(sync().debugRetryScheduled, isFalse);

      probe.complete(null);
      await until(tester, () => sync().debugRetryScheduled, 'b 也有了结果');
      expect(notices.map((n) => n.rawPath), [a, b]);
      SourceProbe.debugOverride = (_) async => _grid;
      await tester.pump(const Duration(seconds: 2));
      await until(tester, () => onDisk(b)?['rating'] == 4, 'b 写上');
      expect(onDisk(a), isNull);
      c.dispose();
    });

    testWidgets('文件夹连不上：存过编辑的也是写失败，连上了自己写上', (tester) async {
      final [path] = await import(tester, [p.join('card', 'a.jpg')]);
      edit(path, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => diskExposure(path) == 0.6, '先存过一次');
      await step(tester);

      final away = Directory(p.dirname(path)).renameSync(p.join(dir.path, 'away'));
      edit(path, 0.7);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => notices.isNotEmpty, '有了结果');
      expect(notices.single, isA<SidecarWriteFailedNotice>());
      await until(tester, () => sync().debugRetryScheduled, '在数下一次');
      expect(sync().statusOf(path), isA<SidecarLoaded>());
      expect(await tester.runAsync(() => sync().flushAll()), isFalse);

      away.renameSync(p.dirname(path));
      await tester.pump(const Duration(seconds: 60));
      await until(tester, () => diskExposure(path) == 0.7, '自己写上');
      c.dispose();
    });

    testWidgets('正在重新读取的：到点的再试、进后台都不把内存里旧的那份写出去', (tester) async {
      final [path] = await import(tester, ['a.jpg']);
      edit(path, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => diskExposure(path) == 0.6, '先存过一次');
      final sidecar = File(SidecarService.sidecarPath(path));
      final bytes = sidecar.readAsBytesSync();
      sidecar.deleteSync();
      block(path);
      edit(path, 0.7);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, '写失败');
      unblock(path);
      sidecar.writeAsBytesSync(bytes);

      final probe = Completer<SourceInfo?>();
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) => probe.future;
      var reloaded = false;
      unawaited(sync().reload(path).then((_) => reloaded = true));
      await step(tester);
      await tester.pump(const Duration(seconds: 2));
      bool? flushed;
      unawaited(sync().flushAll().then((v) => flushed = v));
      await until(tester, () => flushed != null, '进后台的那一次');
      expect(flushed, isTrue);
      expect(sidecar.readAsBytesSync(), bytes);
      expect(reloaded, isFalse);
      probe.complete(_grid);
      await until(tester, () => reloaded, '读完');
      expect(shots().shotByPath(path)!.document?.develop.exposure, 0.6);
      expect(sidecar.readAsBytesSync(), bytes);
      c.dispose();
    });

    test('正在补读的：进后台时等它读完，磁盘上的不变', () async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      final sidecar = File(SidecarService.sidecarPath(path))
        ..writeAsStringSync(jsonEncode({'version': 1, 'params': {'exposure': 0.9}, 'rating': 0, 'flag': 'none'}));
      final bytes = sidecar.readAsBytesSync();
      await c.read(sidecarEnabledProvider.notifier).set(false);
      await shots().addFiles([path]);
      final probe = Completer<SourceInfo?>();
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) => probe.future;
      await c.read(sidecarEnabledProvider.notifier).set(true);
      final flushed = sync().flushAll();
      await pumpEventQueue();
      expect(sidecar.readAsBytesSync(), bytes);
      probe.complete(_grid);
      expect(await flushed, isTrue);
      expect(shots().shotByPath(path)!.document?.develop.exposure, 0.9);
      expect(sidecar.readAsBytesSync(), bytes);
      c.dispose();
    });

    test('名额占满时：空出一个，先写当前这张', () async {
      final paths = [for (final name in ['0', '1', '2', '3', '4', 'other', 'current']) p.join(dir.path, '$name.jpg')];
      for (final path in paths) {
        File(path).writeAsBytesSync([0, 1, 2, 3]);
      }
      await shots().addFiles(paths);
      final busy = paths.sublist(1, 5), other = paths[5], current = paths[6];
      c.read(selectShotProvider)(shots().shotByPath(current)!);
      final probes = {for (final path in [...busy, other]) path: Completer<SourceInfo?>()};
      final asked = <String>[];
      bool? currentWritten;
      SourceProbe.debugOverride = (path) {
        asked.add(path);
        if (path == other) currentWritten = onDisk(current) != null;
        return probes[path]!.future;
      };
      for (final path in [...busy, other, current]) {
        shots().updateRating(path, 3);
      }
      await pumpEventQueue();
      expect(asked, busy);
      expect(onDisk(current), isNull);
      probes[busy.first]!.complete(_grid);
      for (var i = 0; i < 500 && currentWritten == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(currentWritten, isTrue);
      for (final probe in probes.values.where((probe) => !probe.isCompleted)) {
        probe.complete(_grid);
      }
      await sync().settle();
      expect(onDisk(other)?['rating'], 3);
      c.dispose();
    });

    test('写的时候才发现对不上：这一次回 false，再叫一次回 true', () async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await shots().addFiles([path]);
      edit(path, 0.6);
      expect(await sync().flushAll(), isTrue);
      final sidecar = File(SidecarService.sidecarPath(path))
        ..writeAsStringSync(jsonEncode({'version': 1, 'params': {'exposure': 0.9}, 'rating': 0, 'flag': 'none'}));
      final bytes = sidecar.readAsBytesSync();
      edit(path, 0.7);
      expect(await sync().flushAll(), isFalse);
      expect(await sync().flushAll(), isTrue);
      expect(sidecar.readAsBytesSync(), bytes);
      c.dispose();
    });

    testWidgets('再试的时候，还在防抖的不动', (tester) async {
      final [a, b] = await import(tester, ['a.jpg', 'b.jpg']);
      block(a);
      edit(a, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, 'a 失败');
      await tester.pump(const Duration(milliseconds: 1800));
      edit(b, 0.4);
      await tester.pump(const Duration(milliseconds: 200));
      await until(tester, () => sync().debugRetryScheduled, 'a 又失败一次');
      expect(onDisk(b), isNull);
      await tester.pump(const Duration(milliseconds: 300));
      await until(tester, () => diskExposure(b) == 0.4, 'b 照原来的时间写');
      c.dispose();
    });
  });
}
