// Load states of the sidecar, and the ways in which user data could be lost: a sidecar must never
// be deleted, overwritten with neutral parameters plus one change, or rewritten when the photo
// changes.
//
// Real files and the real call path: import (ShotsNotifier.addFiles), change photos
// (selectShotProvider), edit (DocumentNotifier.apply), change the rating
// (ShotsNotifier.updateRating), turn on "Auto-save edits" (sidecarEnabledProvider), read again
// (SidecarSyncNotifier.reload).
//
// The files on disk have version 1. Reading migrates them in memory, and the first write backs them
// up as `.v1.bak`. For files with the name of version 2.x see old_sidecar_sync_test. The photos are
// fake bytes: a test hook of SourceProbe provides the source grid, and overriding
// activeSourceInfoProvider simulates the end of decoding.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/log_lines.dart';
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
    dir = await Directory.systemTemp.createTemp('lightkiln_sidecar_state_');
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

  File sidecarOf(String path) => File(SidecarV2Io.sidecarPath(path));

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

  test('the log says with which edits a photo was opened, and whether later ones were saved', () async {
    final a = photo('a.jpg'), b = photo('b.jpg'), old = photo('old.jpg'), broken = photo('broken.jpg');
    final locked = photo('locked.jpg');
    putSidecar(old, exposure: 0.5);
    sidecarOf(broken).writeAsStringSync('{');
    final lines = await logLines(() async {
      await import([a, b, old, broken, locked]);
      edit(0.3);
      await settle();
      edit(0.4);
      select(old);
      await settle();
      select(a);
      select(broken);
      edit(1);
      await settle();
      select(locked);
      sidecarOf(locked).writeAsStringSync('{"changed": "by another program"}');
      edit(1);
      expect(await sync().flushAll(), isFalse);
      select(b);
      select(locked);
      await setAutoSave(false);
    });
    expect(lines.where((line) => line.startsWith('[Sidecar]')).map((line) => line.substring(10)), [
      startsWith('cannot read the edits of "broken.jpg" (corrupt): '),
      '"a.jpg": nothing saved before, no edits',
      'saved "a.jpg": exposure 0.30',
      '"old.jpg": edits read from a file of an old version, exposure 0.50',
      'saved "a.jpg": exposure 0.40',
      '"a.jpg": first saved in this run, exposure 0.40',
      '"broken.jpg": saved edits are unreadable (corrupt), no edits',
      'cannot save "broken.jpg": saved edits are unreadable (corrupt)',
      '"locked.jpg": nothing saved before, no edits',
      'cannot save "locked.jpg": changedOnDisk',
      '"b.jpg": nothing saved before, no edits',
      '"locked.jpg": not saved any more (changedOnDisk), exposure 1.00',
      'saving edits is off',
    ]);
  });

  test('not read: imported with "Auto-save edits" off and read once it is turned on; changing photos does not delete it', () async {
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

  test('restart with "Auto-save edits" off: the first import does not read sidecars either', () async {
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
    expect(sidecarOf(a).readAsBytesSync(), onDiskA, reason: 'nothing is written while it is off');
  });

  test('temporarily unreadable: stays a failed read, and neither changing photos nor the rating writes or deletes it; reading again recovers', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final original = putSidecar(b);
    final unlock = await lockForRead(sidecarOf(b).path);
    if (unlock == null) {
      markTestSkipped('cannot make a file temporarily unreadable on this platform or as this user');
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
    expect(sidecarOf(b).readAsBytesSync(), original, reason: 'changing photos must not delete it');

    shots().updateRating(b, 5);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original, reason: 'changing the rating must not overwrite it');
    expect(status(b), isA<SidecarLoadFailed>());

    await sync().reload(b);
    expect(status(b), isA<SidecarLoaded>());
    expect(shots().shotByPath(b)!.rating, 3, reason: 'the disk wins');
    expect(docExposure(), 1.0);

    shots().updateRating(b, 4);
    await settle();
    expect(onDisk(b)['rating'], 4, reason: 'saves as usual after it was read again');
    expect(onDisk(b)['version'], 2, reason: 'written as v2');
    expect(diskExposure(b), 1.0);
    expect(
      File(SidecarEnvelope.backupPath(sidecarOf(b).path, 1)).readAsBytesSync(),
      original,
      reason: 'the first write backs up the v1 original as .v1.bak',
    );
  });

  test('no file at the read: a sidecar that appears later is neither deleted by changing photos nor overwritten by the rating', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    await import([a, b]);
    expect(status(b), isA<SidecarAbsent>());

    final appeared = putSidecar(b, exposure: 1.0, rating: 2);
    edit(0.5);
    select(b);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: 'changing photos must not delete it');

    shots().updateRating(b, 4);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: 'changing the rating must not overwrite it');
    expect(status(b), isA<SidecarConflict>());
    expect(
      (status(b) as SidecarConflict).kind,
      SidecarConflictKind.changedOnDisk,
    );
    expect(noticed<SidecarConflictNotice>(), [b]);

    edit(0.7);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), appeared, reason: 'nothing is written after a mismatch');

    await sync().reload(b);
    expect(status(b), isA<SidecarLoaded>());
    expect(shots().shotByPath(b)!.rating, 2);
    expect(docExposure(), 1.0);
  });

  test('changed from outside after the read: an edit does not overwrite it, and reading again loads the version on disk', () async {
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

  test('folder unreachable: reading again is a failed read, and the edits of the photo stay; discarding a damaged file is a failed write', () async {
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

  test('photo edited while it was off: turning it on overwrites neither side and records a mismatch', () async {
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
    expect(shots().shotByPath(b)!.rating, 2, reason: 'changes in memory are not lost either');

    shots().updateRating(b, 3);
    await settle();
    expect(sidecarOf(b).readAsBytesSync(), original);
  });

  test('edited while it was off: turning it on writes the edits without another change; with edits on both sides nothing is written', () async {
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

  group('folder unreachable when it is turned on', () {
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

    test('edits made while it was off are no failed read: it keeps trying and writes them once the folder is back; photos without edits are a failed read', () async {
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

    test('an edit file was already there: a mismatch once the folder is back, and both sides are kept', () async {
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

  test('quitting right after turning it on: waits for the missing sidecars to be read, and counts as saved only when the edits made while it was off are written', () async {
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

  test('quitting right after turning it on: a photo found to have edits on both sides does not count as saved', () async {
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
    expect(await sync().flushAll(), isTrue, reason: 'a photo that already had a mismatch does not count');
  });

  test('on, off right away, on again: photos without edits show what is on disk, without a mismatch', () async {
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

  test('after a sidecar that was read late replaces the content, the old content still waiting is not written', () async {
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

  test('when the missing sidecar of another photo is read, a photo that is being read again does not write what still waits', () async {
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

  test('changing photos writes nothing: browsing photos that were read does not rewrite their sidecars', () async {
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

  test('a sidecar is deleted only after it was read and the user returned to the defaults', () async {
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
    expect(diskExposure(b), 0.2, reason: 'can be written again after the deletion');
  });
}
