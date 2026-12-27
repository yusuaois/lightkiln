// Random walks through auto-save. The photo list, documents, history and edit files are real. The
// test makes the drive drop out (the folder of the photos disappears) and lets another program
// change edit files, both on disk.
//
// Each seed takes random steps: select a photo, edit, undo or redo, reset, rate, flag, batch sync,
// import (without always waiting for the read), switch auto-save off or on, unplug or reconnect the
// drive, change or delete an edit file from outside, reload, discard an unreadable file, wait,
// write everything, go to the background. Checked after each step:
// - Edits, ratings and flags in memory change only through the user.
// - An edit file the app has not read, cannot read or finds changed is neither overwritten nor
//   deleted.
// - A file no other program has touched is never reported as changed.
// - When going to the background reports that everything is saved, it is: no photo is unread, no
//   conflict is newly found, and the files match memory.
// - After a reload, memory holds what is on disk, or stays as it was when the file is still
//   unreadable.
// - With the drive present, switching auto-save on or discarding an unreadable file leaves
//   everything saved after a write.
//
// At the end, with the drive back, everything can be saved, the files match memory and no retry is
// scheduled.
//
// Seeds are fixed. A failure prints the seed and every step taken. For longer runs:
// --dart-define=SAVE_SEEDS=… --dart-define=SAVE_STEPS=…
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/sync_options.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/sidecar_helpers.dart';

const _groups = 4;
const _seeds = int.fromEnvironment('SAVE_SEEDS', defaultValue: 80);
const _steps = int.fromEnvironment('SAVE_STEPS', defaultValue: 40);
const _base = int.fromEnvironment('SAVE_BASE');

const _grid = SourceInfo(600, 400);

/// What is saved for one photo.
typedef _Edits = (DevelopParams, int, ShotFlag);
const _Edits _none = (DevelopParams.neutral, 0, ShotFlag.none);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final delays = SidecarSyncNotifier.retryDelays;
    SidecarSyncNotifier.retryDelays = const [Duration(milliseconds: 2)];
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() {
      SidecarSyncNotifier.retryDelays = delays;
      SourceProbe.debugOverride = null;
    });
  });

  for (var group = 0; group < _groups; group++) {
    test('随机地走：第 ${group + 1} 组种子', () async {
      for (var seed = group; seed < _seeds; seed += _groups) {
        await _Walk(_base + seed).run();
      }
    }, timeout: const Timeout(Duration(minutes: 2 + _seeds ~/ 200)));
  }
}

class _Walk {
  _Walk(this.seed) : random = math.Random(seed);

  final int seed;
  final math.Random random;
  final log = <String>[];

  late final root = Directory.systemTemp.createTempSync('e4pix_autosave_random_');

  /// A drive that can be unplugged. While it is, its content is in [away].
  late final card = Directory(p.join(root.path, 'card'))..createSync();
  late final away = Directory(p.join(root.path, 'away'));
  bool gone = false;

  /// Photos whose edit file was last written or deleted by another program and not read by the app
  /// since.
  final unseen = <String>{};

  /// Imports that have not been awaited.
  final importing = <Future<void>>[];

  late final c = ProviderContainer(
    overrides: [
      activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
    ],
  );
  var _names = 0, _values = 0;

  bool chance(int percent) => random.nextInt(100) < percent;
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];

  /// A different number each time.
  double value() => ++_values / 1000;

  ShotsNotifier get shots => c.read(shotsNotifierProvider.notifier);
  DocumentNotifier get docs => c.read(documentProvider.notifier);
  SidecarSyncNotifier get sidecar => c.read(sidecarSyncProvider.notifier);
  List<String> get paths => [for (final s in c.read(shotsNotifierProvider)) s.path];
  bool get autosave => c.read(sidecarEnabledProvider);

  _Edits inMemory(String path) {
    final shot = shots.shotByPath(path)!;
    return (shot.document?.develop ?? DevelopParams.neutral, shot.rating, shot.flag);
  }

  // ---- Disk ----

  /// Where [path] really is at the moment.
  String _where(String path) => gone && p.isWithin(card.path, path) ? p.join(away.path, p.basename(path)) : path;
  File _sidecarOf(String path) => File(SidecarV2Io.sidecarPath(_where(path)));

  /// The app may be replacing or deleting the file. Windows cannot open it at that moment, so wait
  /// and read again.
  List<int>? _bytes(String path) {
    for (var tries = 0; ; tries++) {
      try {
        return _sidecarOf(path).readAsBytesSync();
      } on PathNotFoundException {
        return null;
      } on FileSystemException {
        if (tries == 50) rethrow;
        sleep(const Duration(milliseconds: 2));
      }
    }
  }

  Future<_Edits?> _onDisk(String path) async => switch (await SidecarV2Io.read(_where(path), source: _grid)) {
    SidecarV2Absent() => _none,
    SidecarV2Loaded(:final file) => (file.document.develop, file.rating, file.flag),
    SidecarV2Failed() => null,
  };

  /// Lets another program write an edit file: with edits, with only a rating, or damaged. The bytes
  /// differ each time.
  void _writeForeign(String path, {required bool broken}) {
    _sidecarOf(path).writeAsStringSync(
      broken
          ? '{"version": 1, "params": {"expo${value()}'
          : jsonEncode({
              'version': 1,
              'written': value(),
              'params': {if (chance(80)) 'exposure': value()},
              'rating': 1 + random.nextInt(5),
              'flag': 'none',
            }),
    );
    unseen.add(path);
  }

  /// Records that the app has read what is on disk now. Without a file, a photo that has not been
  /// read has nothing to protect.
  void _noteRead(Map<String, SidecarStatus> statuses) => unseen.removeWhere((path) {
    final bytes = _bytes(path);
    return switch (statuses[path]) {
      SidecarLoaded(:final fingerprint) => bytes != null && fingerprint == SidecarFingerprint.ofBytes(bytes),
      SidecarAbsent() || SidecarNotLoaded() || null => bytes == null,
      SidecarLoadFailed() || SidecarConflict() => false,
    };
  });

  /// Unplugs or reconnects the drive. Returns false when it cannot be unplugged because a file in
  /// it is open.
  bool _plug(bool out) {
    final done = out ? moveFolder(card.path, away.path, tries: 1) : moveFolder(away.path, card.path);
    if (done) gone = out;
    return done;
  }

  // ---- Walk ----

  Future<void> run() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    try {
      c.listen(documentProvider, (_, _) {});
      c.listen(sidecarSyncProvider, (_, now) => _noteRead(now));
      await c.read(preserveHistoryProvider.notifier).set(chance(50));
      if (chance(25)) await c.read(sidecarEnabledProvider.notifier).set(false);
      await _import(1 + random.nextInt(4));
      for (var i = 0; i < _steps; i++) {
        await _step();
      }
      await _checkEnd();
    } finally {
      if (gone) _plug(false);
      await Future.wait(importing);
      await sidecar.settle();
      c.dispose();
      root.deleteSync(recursive: true);
    }
  }

  Future<void> _import(int count) {
    final fresh = <String>[];
    for (var i = 0; i < count; i++) {
      final path = p.join(chance(65) && !gone ? card.path : root.path, 'p${++_names}.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      if (chance(35)) _writeForeign(path, broken: chance(15));
      fresh.add(path);
    }
    return shots.addFiles(fresh);
  }

  EditDocument _changed(EditDocument d) => d.copyWith(
    develop: chance(70) ? d.develop.copyWith(exposure: value()) : d.develop.copyWith(contrast: value()),
  );

  Future<void> _step() async {
    final before = {for (final path in paths) path: inMemory(path)};
    final status = {for (final path in paths) path: sidecar.statusOf(path)};
    final disk = {for (final path in paths) path: _bytes(path)};
    // Files the app must not touch: not read, unreadable or changed from outside.
    final guarded = {
      for (final path in paths)
        if (unseen.contains(path) || status[path]!.blocked) path,
    };
    final current = c.read(activeShotPathProvider);
    // Photos the user changed in this step, and photos whose file the test changed on disk.
    final touched = <String>{}, foreign = <String>{};
    final String what;
    switch (random.nextInt(100)) {
      case < 10:
        final path = pick(paths);
        what = '选 ${p.basename(path)}';
        c.read(selectShotProvider)(shots.shotByPath(path)!);
      case < 30:
        what = '改一下';
        if (current != null) touched.add(current);
        docs.apply(_changed);
      case < 36:
        what = '撤销';
        if (current != null) touched.add(current);
        docs.undo();
      case < 39:
        what = '重做';
        if (current != null) touched.add(current);
        docs.redo();
      case < 43:
        what = '重置';
        if (current != null) touched.add(current);
        docs.apply((d) => EditDocument.original(d.source));
      case < 48:
        final path = pick(paths), rating = random.nextInt(4);
        what = '${p.basename(path)} $rating 星';
        touched.add(path);
        shots.updateRating(path, rating);
      case < 51:
        final path = pick(paths), flag = pick(ShotFlag.values);
        what = '${p.basename(path)} 旗标 ${flag.name}';
        touched.add(path);
        shots.updateFlag(path, flag);
      case < 56:
        what = '过一会儿';
        await Future<void>.delayed(const Duration(milliseconds: 4));
      case < 63:
        what = '都写完';
        await sidecar.settle();
      case < 70:
        final saved = await sidecar.flushAll();
        what = '进后台，${saved ? '都存上了' : '有没存上的'}';
        if (saved && autosave) {
          for (final path in before.keys) {
            final now = sidecar.statusOf(path);
            if (now is SidecarNotLoaded) _fail('④ 说都存上了，${p.basename(path)} 还没有读');
            if (now is SidecarConflict && status[path] is! SidecarConflict) {
              _fail('④ 说都存上了，${p.basename(path)} 刚发现对不上');
            }
          }
          await _checkSaved('④ 说都存上了', before.keys, retrying: true);
        }
      case < 77:
        final out = !gone;
        what = '${out ? '盘断开' : '盘接回来'}${_plug(out) ? '' : '（没成）'}';
      case < 83:
        final path = pick(paths);
        await sidecar.settle();
        foreign.add(path);
        if (chance(30)) {
          what = '别的程序删 ${p.basename(path)}';
          try {
            _sidecarOf(path).deleteSync();
            unseen.add(path);
          } on FileSystemException {
            // There was none, or the app is reading it and Windows cannot delete it.
          }
        } else {
          what = '别的程序改 ${p.basename(path)}';
          _writeForeign(path, broken: chance(20));
        }
        _noteRead(c.read(sidecarSyncProvider));
      case < 89:
        // Sometimes toggled several times in a row.
        for (var times = chance(30) ? 2 + random.nextInt(2) : 1; times > 0; times--) {
          await c.read(sidecarEnabledProvider.notifier).set(!autosave);
          if (times > 1) await Future<void>.delayed(Duration(milliseconds: random.nextInt(4)));
        }
        what = '自动保存 $autosave';
        if (chance(60)) {
          await sidecar.settle();
          if (autosave) await _checkSaved('⑥ 打开自动保存', before.keys);
        }
      case < 94:
        // The UI offers a reload only for an unreadable or changed file. By the time it is tapped,
        // the file may be fine again.
        final read = paths.where((x) => sidecar.statusOf(x) is! SidecarNotLoaded).toList();
        final blocked = read.where((x) => sidecar.statusOf(x).blocked).toList();
        if (read.isEmpty) {
          what = '没有能重新读取的';
        } else {
          final path = pick(blocked.isNotEmpty && chance(80) ? blocked : read);
          what = '重新读取 ${p.basename(path)}';
          final reading = sidecar.reload(path);
          if (chance(30)) await sidecar.flushAll();
          await reading;
          if (autosave && !sidecar.statusOf(path).blocked) {
            touched.add(path);
            final onDisk = await _onDisk(path);
            if (inMemory(path) != onDisk) {
              _fail('⑤ 重新读取了 ${p.basename(path)}，磁盘上是 ${_show(onDisk)}，内存里是 ${_show(inMemory(path))}');
            }
          }
        }
      case < 95:
        final path = pick(paths);
        what = '放弃读不出的 ${p.basename(path)}';
        foreign.add(path);
        await sidecar.discardCorrupt(path);
        if (status[path] is SidecarLoadFailed && sidecar.statusOf(path) is SidecarAbsent) {
          await sidecar.settle();
          await _checkSaved('⑥ 放弃了读不出的', [path]);
        }
      case < 98:
        final targets = {
          for (final path in paths)
            if (chance(50)) path,
        };
        what = '批量同步 ${targets.map(p.basename)}';
        docs.commit();
        final source = c.read(documentProvider).doc;
        if (source != null) {
          touched.addAll(targets);
          await shots.syncToPaths(targets, source, {SyncItem.tone});
        }
      default:
        if (_names < 8) {
          final from = _names, import = _import(1 + random.nextInt(3));
          importing.add(import);
          what = '导入 p${from + 1} 到 p$_names';
          if (chance(50)) await import;
        } else {
          what = '不导入';
        }
    }
    await pumpEventQueue(times: 4);
    log.add('$what；当前 ${p.basename(c.read(activeShotPathProvider) ?? '')}');
    _check(before, status, disk, guarded, touched, foreign);
  }

  // ---- Checks ----

  Never _fail(String what) => fail(
    '种子 $seed：$what\n  ${log.join('\n  ')}\n'
    '${[
      for (final x in paths)
        '  ${p.basename(x)} ${sidecar.statusOf(x).runtimeType} 内存 ${_show(inMemory(x))}${unseen.contains(x) ? '，磁盘上是别的程序写的' : ''}',
    ].join('\n')}',
  );

  static String _show(_Edits? e) => switch (e) {
    null => '读不出',
    _none => '没有',
    (final develop, final rating, final flag) =>
      '曝光 ${develop.exposure} 对比度 ${develop.contrast} $rating 星 ${flag.name}',
  };

  void _check(
    Map<String, _Edits> before,
    Map<String, SidecarStatus> status,
    Map<String, List<int>?> disk,
    Set<String> guarded,
    Set<String> touched,
    Set<String> foreign,
  ) {
    for (final path in before.keys) {
      final name = p.basename(path);
      final old = status[path]!, now = sidecar.statusOf(path);
      if (!touched.contains(path) && inMemory(path) != before[path]) {
        // A file read after auto-save is switched on replaces only a photo without edits.
        final caughtUp = old is SidecarNotLoaded && now is! SidecarNotLoaded;
        if (!caughtUp || before[path] != _none) {
          _fail('① $name 内存里的变了：${_show(before[path])} → ${_show(inMemory(path))}');
        }
      }
      // A file that was read earlier in this step and then edited by the user may be written.
      final readThenEdited = touched.contains(path) && !old.blocked && !unseen.contains(path);
      if (guarded.contains(path) &&
          !foreign.contains(path) &&
          !readThenEdited &&
          !listEquals(disk[path], _bytes(path))) {
        _fail('② $name：磁盘上的被动了');
      }
      if (now is SidecarConflict && old is! SidecarConflict) {
        final real = now.kind == SidecarConflictKind.editedWhileOff
            ? inMemory(path) != _none && (disk[path] ?? _bytes(path)) != null
            : unseen.contains(path);
        if (!real) _fail('③ $name：没有别的程序动过，说对不上（${now.kind.name}）');
      }
    }
  }

  /// Checks that the files of the photos that can be saved match memory. A file changed from
  /// outside that the app has not noticed is left out: with nothing to write, the app does not
  /// look. While a retry is scheduled (a write started without the drive has failed), only
  /// [retrying] checks.
  Future<void> _checkSaved(String why, Iterable<String> which, {bool retrying = false}) async {
    if (sidecar.debugRetryScheduled && !retrying) return;
    for (final path in which) {
      if (sidecar.statusOf(path).expected == null || unseen.contains(path)) continue;
      final onDisk = await _onDisk(path);
      if (onDisk != inMemory(path)) {
        _fail('$why，${p.basename(path)} 磁盘上是 ${_show(onDisk)}，内存里是 ${_show(inMemory(path))}');
      }
    }
  }

  Future<void> _checkEnd() async {
    if (gone) expect(_plug(false), isTrue);
    await Future.wait(importing);
    if (!autosave) await c.read(sidecarEnabledProvider.notifier).set(true);
    // The first pass may still wait for a write started while the drive was gone. The second may
    // find new conflicts.
    await sidecar.flushAll();
    await sidecar.flushAll();
    if (!await sidecar.flushAll()) _fail('⑦ 盘好好的，还说没存上');
    await Future<void>.delayed(SidecarSyncNotifier.retryDelays.last * 3);
    if (sidecar.debugRetryScheduled) _fail('⑦ 都存上了还在重试');
    for (final path in paths) {
      if (sidecar.statusOf(path) is SidecarNotLoaded) _fail('⑦ ${p.basename(path)} 一直没有读，改了也不会存');
    }
    await _checkSaved('⑦ 走完了', paths);
  }
}
