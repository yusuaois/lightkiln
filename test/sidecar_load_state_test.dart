// Load states of the sidecar, and the ways in which user data could be lost: a sidecar must never
// be deleted, overwritten with neutral parameters plus one change, or rewritten when the photo
// changes.
//
// Real files and the real call path: import (ShotsNotifier.addFiles), change photos
// (selectShotProvider), edit (DocumentNotifier.apply), change the rating
// (ShotsNotifier.updateRating), turn on "Auto-save edits" (sidecarEnabledProvider), read again
// (SidecarSyncNotifier.reload).
//
// The files on disk are v1, as left by an earlier session. Reading migrates them in memory, and the
// first write backs them up as `.v1.bak`. The photos are fake bytes: a test hook of SourceProbe
// provides the source grid, and overriding activeSourceInfoProvider simulates the end of decoding.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/sidecar_helpers.dart';

const _grid = SourceInfo(600, 400);

/// The current photo counts as decoded, with the grid [_grid].
ProviderContainer _container() => ProviderContainer(
  overrides: [
    activeSourceInfoProvider.overrideWith(
      (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;
  late List<SidecarNotice> notices;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    dir = await Directory.systemTemp.createTemp('e4pix_sidecar_state_');
    c = _container();
    c.listen(documentProvider, (_, _) {});
    notices = [];
    final sub = SidecarService.notices.listen(notices.add);
    addTearDown(() async {
      await c.read(sidecarSyncProvider.notifier).settle();
      c.dispose();
      await sub.cancel();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
  });

  String photo(String name) {
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    return path;
  }

  File sidecarOf(String path) => File(SidecarService.sidecarPath(path));

  /// A sidecar written by another program or an earlier session.
  List<int> putSidecar(String path, {double exposure = 1.0, int rating = 3}) {
    sidecarOf(path).writeAsStringSync(
      jsonEncode({
        'version': kSidecarVersion,
        'params': AdjustmentParams(exposure: exposure).toJson(),
        'rating': rating,
        'flag': 'none',
      }),
    );
    return sidecarOf(path).readAsBytesSync();
  }

  Map<String, dynamic> onDisk(String path) =>
      jsonDecode(sidecarOf(path).readAsStringSync()) as Map<String, dynamic>;

  int diskVersion(String path) => onDisk(path)['version'] as int;

  /// Exposure in the v2 file (develop is encoded sparsely, so a neutral value may be left out).
  double diskExposure(String path) =>
      ((onDisk(path)['document'] as Map)['develop'] as Map)['exposure'] as double? ??
      0;


  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  SidecarSyncNotifier sync() => c.read(sidecarSyncProvider.notifier);
  double? shotExposure(String path) =>
      shots().shotByPath(path)!.document?.develop.exposure;

  double? docExposure() => c.read(documentProvider).doc?.develop.exposure;
  SidecarStatus status(String path) => sync().statusOf(path);
  Future<void> import(List<String> paths) => shots().addFiles(paths);
  void select(String path) =>
      c.read(selectShotProvider)(shots().shotByPath(path)!);
  void edit(double exposure) => c
      .read(documentProvider.notifier)
      .apply(
        (d) => d.copyWith(develop: d.develop.copyWith(exposure: exposure)),
      );
  Future<void> setAutoSave(bool on) =>
      c.read(sidecarEnabledProvider.notifier).set(on);
  Future<void> settle() async {
    await sync().settle();
    // Notices go through a broadcast stream and arrive in the next microtask.
    await Future<void>.delayed(Duration.zero);
  }

  List<String> noticed<T extends SidecarNotice>() =>
      notices.whereType<T>().map((n) => n.rawPath).toList();

  test('未读：「自动保存编辑」关闭时导入，打开后补读；切图不会删掉它', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final original = putSidecar(b);
    await setAutoSave(false);
    await import([a, b]);
    expect(status(b), isA<SidecarNotLoaded>());

    await setAutoSave(true);
    await settle();
    expect(status(b), isA<SidecarLoaded>());
    expect(shotExposure(b), 1.0);
    expect(shots().shotByPath(b)!.rating, 3);

    edit(0.5); // The current photo is a.
    select(b);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original);
    expect(docExposure(), 1.0);
  });

  test('「自动保存编辑」关着时重启：第一次导入也不读 sidecar（S8 B5）', () async {
    // After a restart the preferences say "off", and nothing in the new container has read the
    // switch yet (the settings page was never opened). The switch starts with its default "on"
    // while the preferences are read asynchronously. An import that checked it too early would read
    // the sidecar of the first file in the batch but not the others.
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    c.dispose();
    c = _container();

    final a = photo('a.jpg'), b = photo('b.jpg');
    final onDiskA = putSidecar(a);
    putSidecar(b);
    await import([a, b]);
    for (final path in [a, b]) {
      expect(status(path), isA<SidecarNotLoaded>(), reason: path);
      expect(shots().shotByPath(path)!.document, isNull);
      expect(shots().shotByPath(path)!.rating, 0);
    }
    expect(c.read(sidecarEnabledProvider), isFalse);

    edit(0.5); // The current photo is a.
    await settle();
    expect(sidecarOf(a).readAsBytesSync(), onDiskA, reason: '关着时不写');
  });

  test('暂时读不出：保持读取失败，切图、改星级都不写不删；重新读取后恢复', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final original = putSidecar(b);
    final unlock = await lockForRead(sidecarOf(b).path);
    if (unlock == null) {
      markTestSkipped('无法在本平台 / 当前用户下让文件暂时读不出');
      return;
    }
    try {
      await import([a, b]);
    } finally {
      await unlock();
    }
    expect(status(b), isA<SidecarLoadFailed>());
    expect(
      (status(b) as SidecarLoadFailed).failure,
      SidecarReadFailure.unreadable,
    );
    expect(noticed<SidecarReadFailedNotice>(), [b]);

    edit(0.5);
    select(b);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original, reason: '切图不能删除');

    shots().updateRating(b, 5);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original, reason: '改星级不能覆盖');
    expect(status(b), isA<SidecarLoadFailed>());

    await sync().reload(b);
    expect(status(b), isA<SidecarLoaded>());
    expect(shots().shotByPath(b)!.rating, 3, reason: '以磁盘为准');
    expect(docExposure(), 1.0);

    shots().updateRating(b, 4);
    await settle();
    expect(onDisk(b)['rating'], 4, reason: '重新读到之后照常保存');
    expect(onDisk(b)['version'], 2, reason: '写成 v2');
    expect(diskExposure(b), 1.0);
    expect(
      File(SidecarEnvelope.backupPath(sidecarOf(b).path, 1)).readAsBytesSync(),
      original,
      reason: '第一次写入前 v1 原文件备份成 .v1.bak',
    );
  });

  test('读时文件尚不存在：之后出现的 sidecar 切图不删、改星级不覆盖', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    await import([a, b]);
    expect(status(b), isA<SidecarAbsent>());

    final appeared = putSidecar(b, exposure: 1.0, rating: 2);
    edit(0.5);
    select(b);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: '切图不能删除');

    shots().updateRating(b, 4);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: '改星级不能覆盖');
    expect(status(b), isA<SidecarConflict>());
    expect(
      (status(b) as SidecarConflict).kind,
      SidecarConflictKind.changedOnDisk,
    );
    expect(noticed<SidecarConflictNotice>(), [b]);

    edit(0.7);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: '对不上之后不再写');

    await sync().reload(b);
    expect(status(b), isA<SidecarLoaded>());
    expect(shots().shotByPath(b)!.rating, 2);
    expect(docExposure(), 1.0);
  });

  test('读之后被外部修改：编辑不覆盖，重新读取载入磁盘上的版本', () async {
    final b = photo('b.jpg');
    putSidecar(b);
    await import([b]);
    expect(status(b), isA<SidecarLoaded>());

    final changed = putSidecar(b, exposure: 2.0, rating: 1);
    edit(1.5);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), changed);
    expect(status(b), isA<SidecarConflict>());
    expect(noticed<SidecarConflictNotice>(), [b]);

    await sync().reload(b);
    expect(docExposure(), 2.0);
    expect(shots().shotByPath(b)!.rating, 1);

    sidecarOf(b).deleteSync();
    edit(1.5);
    await settle();
    expect(sidecarOf(b).existsSync(), isFalse);
    expect((status(b) as SidecarConflict).kind, SidecarConflictKind.removedOnDisk);
  });

  test('文件夹连不上：重新读取是读失败，照片上的编辑还在；放弃损坏的文件是写失败', () async {
    final card = Directory(p.join(dir.path, 'card'))..createSync();
    final away = Directory(p.join(dir.path, 'away'));
    final a = photo(p.join('card', 'a.jpg')), b = photo(p.join('card', 'b.jpg'));
    putSidecar(a);
    sidecarOf(b).writeAsStringSync('{');
    await import([a, b]);
    select(a);
    expect((status(b) as SidecarLoadFailed).canDiscard, isTrue);
    notices.clear();

    card.renameSync(away.path);
    await sync().reload(a);
    await sync().discardCorrupt(b);
    await settle();
    expect((status(a) as SidecarLoadFailed).failure, SidecarReadFailure.unreadable);
    expect([docExposure(), shotExposure(a)], [1.0, 1.0]);
    expect(noticed<SidecarReadFailedNotice>(), [a]);
    expect((status(b) as SidecarLoadFailed).canDiscard, isTrue);
    expect(noticed<SidecarWriteFailedNotice>(), [b]);

    away.renameSync(card.path);
    await sync().reload(a);
    await sync().discardCorrupt(b);
    expect(status(a), isA<SidecarLoaded>());
    expect([docExposure(), shotExposure(a)], [1.0, 1.0]);
    expect(status(b), isA<SidecarAbsent>());
  });

  test('关闭期间改过的图：打开后两边都不覆盖，记为对不上', () async {
    final b = photo('b.jpg');
    final original = putSidecar(b);
    await setAutoSave(false);
    await import([b]);
    shots().updateRating(b, 2);

    await setAutoSave(true);
    await settle();
    expect(status(b), isA<SidecarConflict>());
    expect(
      (status(b) as SidecarConflict).kind,
      SidecarConflictKind.editedWhileOff,
    );
    expect(noticed<SidecarConflictNotice>(), [b]);
    expect(shots().shotByPath(b)!.rating, 2, reason: '内存里的修改也不丢');

    shots().updateRating(b, 3);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original);
  });

  test('关闭期间改过的：打开后不再改也写上；两边都有编辑的照旧不写', () async {
    final read = photo('read.jpg'), fresh = photo('fresh.jpg'), starred = photo('starred.jpg'), both = photo('both.jpg');
    putSidecar(read, exposure: 1.0);
    final bothBytes = putSidecar(both, exposure: 2.0);
    await import([read]);
    await setAutoSave(false);
    await import([fresh, starred, both]);
    select(read);
    edit(0.3);
    select(fresh);
    edit(0.4);
    shots().updateRating(starred, 2);
    select(both);
    edit(0.5);
    await settle();
    expect([diskVersion(read), sidecarOf(fresh).existsSync(), sidecarOf(starred).existsSync()], [1, false, false]);

    await setAutoSave(true);
    await settle();
    expect([diskExposure(read), diskExposure(fresh)], [0.3, 0.4]);
    expect(onDisk(starred)['rating'], 2);
    expect(status(both), isA<SidecarConflict>());
    expect(sidecarOf(both).readAsBytesSync(), bothBytes);
    expect(noticed<SidecarConflictNotice>(), [both]);
  });

  group('打开时文件夹连不上', () {
    late Directory card, away;
    late String a, b;

    /// Imports a and b with auto-save off and changes only a. Then the folder becomes unreachable
    /// and auto-save is turned on.
    Future<void> openWhileAway() async {
      await setAutoSave(false);
      await import([a, b]);
      select(a);
      edit(0.5);
      card.renameSync(away.path);
      await setAutoSave(true);
      await settle();
    }

    setUp(() {
      card = Directory(p.join(dir.path, 'card'))..createSync();
      away = Directory(p.join(dir.path, 'away'));
      a = photo(p.join('card', 'a.jpg'));
      b = photo(p.join('card', 'b.jpg'));
    });

    test('关着时改过的不算读取失败，一直再试；接回来自己写上。没有改过的是读取失败', () async {
      await openWhileAway();
      expect(status(a), isNot(isA<SidecarLoadFailed>()));
      expect(status(b), isA<SidecarLoadFailed>());
      expect(await sync().flushAll(), isFalse);
      expect(sync().debugRetryScheduled, isTrue);
      away.renameSync(card.path);
      expect(await sync().flushAll(), isTrue);
      expect([diskExposure(a), shotExposure(a)], [0.5, 0.5]);
      expect(sidecarOf(b).existsSync(), isFalse);
    });

    test('那里原来就有编辑文件：接回来是对不上，两边都留着', () async {
      final before = putSidecar(a, exposure: 1.5);
      await openWhileAway();
      expect(await sync().flushAll(), isFalse);
      away.renameSync(card.path);
      await sync().flushAll();
      expect(status(a), isA<SidecarConflict>());
      expect(sidecarOf(a).readAsBytesSync(), before);
      expect([docExposure(), shotExposure(a)], [0.5, 0.5]);
    });
  });

  test('打开之后马上退出：等补读完，关着时改的写上了才算都存上', () async {
    final names = [for (var i = 0; i < 4; i++) photo('$i.jpg')];
    for (final path in names.take(3)) {
      putSidecar(path);
    }
    await setAutoSave(false);
    await import(names);
    select(names.last);
    edit(0.5);
    await setAutoSave(true);
    expect(await sync().flushAll(), isTrue);
    expect(diskExposure(names.last), 0.5);
    expect([for (final path in names) status(path)], everyElement(isA<SidecarLoaded>()));
  });

  test('打开之后马上退出：补读里发现两边都有编辑的，不算都存上', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final original = putSidecar(b);
    await setAutoSave(false);
    await import([a, b]);
    select(b);
    edit(0.5);
    await setAutoSave(true);
    expect(await sync().flushAll(), isFalse);
    expect(status(b), isA<SidecarConflict>());
    expect(sidecarOf(b).readAsBytesSync(), original);
    expect(await sync().flushAll(), isTrue, reason: '早就对不上的不算');
  });

  test('打开、马上关、再打开：没有改过的都是磁盘上的样子，不是对不上', () async {
    final paths = [for (var i = 0; i < 4; i++) photo('$i.jpg')];
    paths.forEach(putSidecar);
    await setAutoSave(false);
    await import(paths);
    for (final on in [true, false, true]) {
      await setAutoSave(on);
    }
    await settle();
    expect([for (final path in paths) status(path)], everyElement(isA<SidecarLoaded>()));
    expect(paths.map(shotExposure), everyElement(1.0));
    expect(noticed<SidecarConflictNotice>(), isEmpty);
  });

  test('补读到的换上之后，还等着写的旧内容不写出去', () async {
    final a = photo('a.jpg');
    final original = putSidecar(a);
    await setAutoSave(false);
    await import([a]);
    select(a);
    edit(0.5);
    // Reset while missing sidecars are being read: what waits to be written is "no edits".
    SourceProbe.debugClear();
    final reading = Completer<void>(), hold = Completer<void>();
    SourceProbe.debugOverride = (_) async {
      reading.complete();
      await hold.future;
      return _grid;
    };
    await setAutoSave(true);
    await reading.future;
    c.read(documentProvider.notifier).apply((d) => EditDocument.original(d.source));
    hold.complete();
    await settle();
    expect([docExposure(), shotExposure(a)], [1.0, 1.0]);
    expect(sidecarOf(a).readAsBytesSync(), original);
  });

  test('别的照片补读完的时候，正在重新读取的那一张：还等着写的不写出去', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final original = putSidecar(a);
    putSidecar(b);
    await setAutoSave(false);
    await import([a, b]);
    // The missing sidecar of a was read, and reading b hangs. Then a is read again and hangs too.
    final readingB = Completer<void>(), holdA = Completer<void>(), holdB = Completer<void>();
    SourceProbe.debugOverride = (path) async {
      if (path == b) {
        readingB.complete();
        await holdB.future;
      } else if (readingB.isCompleted) {
        await holdA.future;
      }
      return _grid;
    };
    await setAutoSave(true);
    await readingB.future;
    select(a);
    edit(0.5);
    SourceProbe.debugClear();
    final reading = sync().reload(a);
    holdB.complete();
    await settle();
    holdA.complete();
    await reading;
    expect([docExposure(), shotExposure(a)], [1.0, 1.0]);
    expect(sidecarOf(a).readAsBytesSync(), original);
  });

  test('切图不写入：浏览已读到的图不改写 sidecar', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final originalA = putSidecar(a);
    final originalB = putSidecar(b, exposure: 2.0);
    await import([a, b]);
    select(b);
    select(a);
    await settle();
    expect(sidecarOf(a).readAsBytesSync(), originalA);
    expect(sidecarOf(b).readAsBytesSync(), originalB);
  });

  test('删除只发生在已读到之后、用户把参数改回默认时', () async {
    final b = photo('b.jpg');
    putSidecar(b, rating: 0);
    await import([b]);
    edit(0.4);
    await settle();
    expect(diskExposure(b), 0.4);

    edit(0);
    await settle();
    expect(sidecarOf(b).existsSync(), isFalse);
    expect(status(b), isA<SidecarAbsent>());

    edit(0.2);
    await settle();
    expect(diskExposure(b), 0.2, reason: '删除后可以再写');
  });
}
