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

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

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
    expect(_open, isNot(contains(path)), reason: 'the same photo was written twice at the same time');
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
  group('writing several at the same time', () {
    late _FakeDisk disk;
    setUp(() => disk = _FakeDisk());

    test('at most four; when a slot becomes free the current photo goes first', () async {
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

    test('a new request while waiting for a slot replaces the old one, and a canceled one is not written', () async {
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

    test('three requests for one photo in a row: never two writes at the same time, and the third one is the result', () async {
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

    test('a write throws: it is reported, the queued ones are written, and flushAll returns normally', () async {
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

    test('the callback after the last write throws: those waiting are still released', () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final writer = SidecarWriter((_, _) async {}, onIdle: () => throw StateError('idle'));
        writer.writeNow('a', _request(1));
        await writer.flushAll().timeout(const Duration(seconds: 5));
      }, (e, _) => errors.add(e));
      expect(errors, [isA<StateError>()]);
    });

    testWidgets('a later request for a photo replaces an earlier one, whatever their delays', (tester) async {
      final written = <int>[];
      final writer = SidecarWriter((_, r) async => written.add(r.rating));
      writer.schedule('a', _request(1), delay: const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
      writer.schedule('a', _request(2));
      await tester.pump(const Duration(seconds: 5));
      expect(written, [2]);
    });
  });

  group('merging notices', () {
    late StreamController<SidecarNotice> source;
    late List<String> shown;

    SidecarNotice failed(String path) => SidecarWriteFailedNotice(path, SidecarWriteFailed('cannot write $path'));
    SidecarNotice conflict(String path) => SidecarConflictNotice(path, SidecarConflictKind.changedOnDisk);

    void listen() {
      source = StreamController.broadcast();
      shown = [];
      final sub = mergeWriteFailures(source.stream).listen(
        (n) => shown.add(n is SidecarWriteFailedNotice ? '${n.result.message} +${n.more}' : n.rawPath),
      );
      addTearDown(sub.cancel);
    }

    testWidgets('write failures within 300 ms are merged into one, with the first photo and the number of others', (tester) async {
      listen();
      for (final path in ['a', 'b', 'c', 'd', 'e']) {
        source.add(failed(path));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(shown, isEmpty);
      await tester.pump(const Duration(milliseconds: 50));
      expect(shown, ['cannot write a +4']);

      source.add(failed('f'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(shown, ['cannot write a +4', 'cannot write f +0']);
    });

    testWidgets('other notices still come one by one without delay', (tester) async {
      listen();
      source
        ..add(failed('a'))
        ..add(conflict('b'))
        ..add(failed('c'))
        ..add(conflict('d'));
      await tester.pump();
      expect(shown, ['b', 'd']);
      await tester.pump(const Duration(milliseconds: 300));
      expect(shown, ['b', 'd', 'cannot write a +1']);
    });
  });

  group('trying again', () {
    late Directory dir;
    late ProviderContainer c;
    late List<SidecarNotice> notices;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = Directory.systemTemp.createTempSync('lightkiln_sidecar_retry_');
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
        if (sw.elapsed.inSeconds >= 10) fail('not reached: $what');
        await step(tester);
      }
    }

    /// Waits until all writes are done. A write starts from a timer of the fake clock, and its
    /// later steps need `pump`, so waiting only in `runAsync` would never end.
    Future<void> settled(WidgetTester tester) async {
      var done = false;
      unawaited(sync().settle().then((_) => done = true));
      await until(tester, () => done, 'write everything');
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
    void block(String path) => Directory(SidecarV2Io.sidecarPath(path)).createSync();
    void unblock(String path) => Directory(SidecarV2Io.sidecarPath(path)).deleteSync();

    Map<String, dynamic>? onDisk(String path) {
      try {
        return jsonDecode(File(SidecarV2Io.sidecarPath(path)).readAsStringSync()) as Map<String, dynamic>;
      } on FileSystemException catch (_) {
        return null;
      } on FormatException catch (_) {
        return null;
      }
    }

    double? diskExposure(String path) => ((onDisk(path)?['document'] as Map?)?['develop'] as Map?)?['exposure'] as double?;

    testWidgets('tries again after 2, 5, 15, 30, 60 and 60 s; stops when written and counts from the start next time; shows the same reason only once', (tester) async {
      final [path] = await import(tester, ['a.jpg']);
      block(path);
      edit(path, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, 'first failure');

      for (final seconds in [2, 5, 15, 30, 60, 60]) {
        await tester.pump(Duration(milliseconds: seconds * 1000 - 1));
        expect(sync().debugRetryScheduled, isTrue, reason: 'before $seconds s');
        await tester.pump(const Duration(milliseconds: 1));
        expect(sync().debugRetryScheduled, isFalse, reason: '$seconds s passed, writing');
        await until(tester, () => sync().debugRetryScheduled, 'fails again');
      }
      expect(notices.map((n) => n.rawPath), [path]);

      unblock(path);
      await tester.pump(const Duration(seconds: 60));
      await until(tester, () => diskExposure(path) == 0.6, 'written on its own');
      await settled(tester);
      expect(sync().debugRetryScheduled, isFalse);

      File(SidecarV2Io.sidecarPath(path)).deleteSync();
      block(path);
      edit(path, 0.7);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, 'cannot be written again');
      await tester.pump(const Duration(seconds: 2));
      expect(sync().debugRetryScheduled, isFalse, reason: 'starts at 2 s');
      await until(tester, () => sync().debugRetryScheduled, 'fails again');

      await tester.runAsync(() => c.read(sidecarEnabledProvider.notifier).set(false));
      expect(sync().debugRetryScheduled, isFalse, reason: 'no more attempts once auto-save is off');
      c.dispose();
    });

    testWidgets('the next attempt is not counted down while something is still being written; a photo with an unreadable size is tried again too', (tester) async {
      final [a, b] = await import(tester, ['a.jpg', 'b.jpg']);
      final probe = Completer<SourceInfo?>();
      SourceProbe.debugOverride = (path) => path == b ? probe.future : Future.value(_grid);
      block(a);
      shots().updateRating(b, 4);
      edit(a, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => notices.isNotEmpty, 'a fails');
      await step(tester);
      expect(sync().debugRetryScheduled, isFalse);

      probe.complete(null);
      await until(tester, () => sync().debugRetryScheduled, 'b has a result too');
      expect(notices.map((n) => n.rawPath), [a, b]);
      SourceProbe.debugOverride = (_) async => _grid;
      await tester.pump(const Duration(seconds: 2));
      await until(tester, () => onDisk(b)?['rating'] == 4, 'b is written');
      expect(onDisk(a), isNull);
      c.dispose();
    });

    testWidgets('folder unreachable: a failed write for a photo saved before, which is written on its own once the folder is back', (tester) async {
      final [path] = await import(tester, [p.join('card', 'a.jpg')]);
      edit(path, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => diskExposure(path) == 0.6, 'saved once before');
      await step(tester);

      final away = Directory(p.dirname(path)).renameSync(p.join(dir.path, 'away'));
      edit(path, 0.7);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => notices.isNotEmpty, 'has a result');
      expect(notices.single, isA<SidecarWriteFailedNotice>());
      await until(tester, () => sync().debugRetryScheduled, 'counting down to the next attempt');
      expect(sync().statusOf(path), isA<SidecarLoaded>());
      expect(await tester.runAsync(() => sync().flushAll()), isFalse);

      away.renameSync(p.dirname(path));
      await tester.pump(const Duration(seconds: 60));
      await until(tester, () => diskExposure(path) == 0.7, 'written on its own');
      c.dispose();
    });

    testWidgets('a photo that is being read again: neither the next attempt nor going to the background writes the old content in memory', (tester) async {
      final [path] = await import(tester, ['a.jpg']);
      edit(path, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => diskExposure(path) == 0.6, 'saved once before');
      final sidecar = File(SidecarV2Io.sidecarPath(path));
      final bytes = sidecar.readAsBytesSync();
      sidecar.deleteSync();
      block(path);
      edit(path, 0.7);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, 'write failed');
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
      await until(tester, () => flushed != null, 'the flush when going to the background');
      expect(flushed, isTrue);
      expect(sidecar.readAsBytesSync(), bytes);
      expect(reloaded, isFalse);
      probe.complete(_grid);
      await until(tester, () => reloaded, 'read');
      expect(shots().shotByPath(path)!.document?.develop.exposure, 0.6);
      expect(sidecar.readAsBytesSync(), bytes);
      c.dispose();
    });

    test('a missing sidecar is being read: going to the background waits for it, and the disk is unchanged', () async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      final sidecar = File(SidecarV2Io.sidecarPath(path))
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

    test('all slots taken: the current photo gets the first free one', () async {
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

    test('a mismatch found only while writing: this call returns false, the next one true', () async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await shots().addFiles([path]);
      edit(path, 0.6);
      expect(await sync().flushAll(), isTrue);
      final sidecar = File(SidecarV2Io.sidecarPath(path))
        ..writeAsStringSync(jsonEncode({'version': 1, 'params': {'exposure': 0.9}, 'rating': 0, 'flag': 'none'}));
      final bytes = sidecar.readAsBytesSync();
      edit(path, 0.7);
      expect(await sync().flushAll(), isFalse);
      expect(await sync().flushAll(), isTrue);
      expect(sidecar.readAsBytesSync(), bytes);
      c.dispose();
    });

    testWidgets('a retry leaves photos that are still debouncing alone', (tester) async {
      final [a, b] = await import(tester, ['a.jpg', 'b.jpg']);
      block(a);
      edit(a, 0.6);
      await tester.pump(const Duration(milliseconds: 500));
      await until(tester, () => sync().debugRetryScheduled, 'a fails');
      await tester.pump(const Duration(milliseconds: 1800));
      edit(b, 0.4);
      await tester.pump(const Duration(milliseconds: 200));
      await until(tester, () => sync().debugRetryScheduled, 'a fails again');
      expect(onDisk(b), isNull);
      await tester.pump(const Duration(milliseconds: 300));
      await until(tester, () => diskExposure(b) == 0.4, 'b is written at its original time');
      c.dispose();
    });
  });
}
