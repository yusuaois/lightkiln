// Sync mode while tethering: after a change to one photo, all photos that were not adjusted on
// their own follow it and are saved, and those that were stay as they are.
//
// The photo list, documents and sidecar files are real. The test provides the tether session, the
// end of decoding and the size probe.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/sync_options.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/tether/tether_watcher.dart';
import 'package:lightkiln/state/providers.dart';

const _grid = SourceInfo(600, 400);

class _FakeSession extends TetherSessionNotifier {
  @override
  TetherSession? build() => _session;

  static final _session = TetherSession(watcher: TetherWatcher('unused'), watchPath: 'unused');
  void connect() => state = _session;
  void disconnect() => state = null;
}

/// Photos that are not decoded yet.
class _Decoding extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};
  void start(String path) => state = {...state, path};
  void finish(String path) => state = {...state}..remove(path);
}

final _decoding = NotifierProvider<_Decoding, Set<String>>(_Decoding.new);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;

  /// File name → size. Photos not listed have [_grid].
  late Map<String, SourceInfo> grids;
  SourceInfo gridOf(String path) => grids[p.basename(path)] ?? _grid;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    grids = {};
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (path) async => gridOf(path);
    dir = Directory.systemTemp.createTempSync('lightkiln_sync_mode_');
    c = ProviderContainer(
      overrides: [
        tetherSessionNotifierProvider.overrideWith(_FakeSession.new),
        activeSourceInfoProvider.overrideWith((ref) {
          final path = ref.watch(activeShotPathProvider);
          return path == null || ref.watch(_decoding).contains(path) ? null : gridOf(path);
        }),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.read(preserveParamsProvider.notifier).set(true);
    addTearDown(() {
      SourceProbe.debugOverride = null;
      dir.deleteSync(recursive: true);
    });
  });

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  DocumentNotifier docs() => c.read(documentProvider.notifier);
  _FakeSession session() => c.read(tetherSessionNotifierProvider.notifier) as _FakeSession;
  void syncMode(bool on) => c.read(preserveParamsProvider.notifier).set(on);
  void select(String path) => c.read(selectShotProvider)(shots().shotByPath(path)!);
  void edit(String path, double exposure) {
    select(path);
    docs().apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: exposure)));
  }

  /// Lets all pending saves finish.
  Future<void> settle() => c.read(sidecarSyncProvider.notifier).settle();

  File sidecarOf(String path) => File(SidecarService.sidecarPath(path));
  String photo(String name) => (File(p.join(dir.path, name))..writeAsBytesSync([0, 1, 2, 3])).path;

  /// Edits saved at an earlier time.
  void putSidecar(String path, double exposure) => sidecarOf(path).writeAsStringSync(
    jsonEncode({
      'version': 1,
      'params': {'exposure': exposure},
      'rating': 3,
      'flag': 'none',
    }),
  );

  double? inMemory(String path) => shots().shotByPath(path)!.document?.develop.exposure;
  double? onDisk(String path) {
    try {
      final json = jsonDecode(sidecarOf(path).readAsStringSync()) as Map;
      return ((json['document'] as Map)['develop'] as Map)['exposure'] as double?;
    } on FileSystemException catch (_) {
      return null;
    } on FormatException catch (_) {
      return null;
    }
  }

  test('photos without edits follow and are saved; those with their own or unreadable edits are unchanged in memory and on disk', () async {
    final [a, b, own, broken] = [photo('a.jpg'), photo('b.jpg'), photo('own.jpg'), photo('broken.jpg')];
    putSidecar(own, 1.0);
    sidecarOf(broken).writeAsStringSync('{"version": 1, "params": {"expo');
    final before = {for (final path in [own, broken]) path: sidecarOf(path).readAsBytesSync()};
    await shots().addFiles([a, b, own, broken]);

    edit(a, 0.5);
    await settle();
    expect([inMemory(b), onDisk(a), onDisk(b)], [0.5, 0.5, 0.5]);
    edit(b, 0.7);
    await settle();
    expect([inMemory(a), onDisk(a), onDisk(b)], [0.7, 0.7, 0.7], reason: 'follows the other way round too');

    expect(inMemory(own), 1.0);
    expect(inMemory(broken), isNull);
    for (final MapEntry(key: path, value: bytes) in before.entries) {
      expect(sidecarOf(path).readAsBytesSync(), bytes);
    }
    c.dispose();
  });

  test('changing a photo with its own edits: the others follow, and it still follows none', () async {
    final [a, b, own] = [photo('a.jpg'), photo('b.jpg'), photo('own.jpg')];
    putSidecar(own, 1.0);
    await shots().addFiles([a, b, own]);
    edit(own, 0.2);
    await pumpEventQueue(); // at the first change the sizes of the other photos are probed first
    expect([inMemory(a), inMemory(b)], [0.2, 0.2]);
    edit(a, 0.9);
    await settle();
    expect([inMemory(b), inMemory(own)], [0.9, 0.2]);
    expect([onDisk(b), onDisk(own)], [0.9, 0.2]);
    c.dispose();
  });

  for (final (how, off, on) in [
    ('sync mode turned off', () => syncMode(false), () => syncMode(true)),
    ('tether disconnected', () => session().disconnect(), () => session().connect()),
  ]) {
    test('$how: a photo adjusted on its own meanwhile no longer follows afterwards', () async {
      final [a, b, d] = [photo('a.jpg'), photo('b.jpg'), photo('d.jpg')];
      await shots().addFiles([a, b, d]);
      edit(a, 0.5);
      await pumpEventQueue(); // at the first change the sizes of the other photos are probed first
      off();
      edit(b, 0.3);
      expect([inMemory(a), inMemory(d)], [0.5, 0.5]);
      on();
      edit(a, 0.8);
      await settle();
      expect([inMemory(b), inMemory(d)], [0.3, 0.8]);
      expect([onDisk(b), onDisk(d)], [0.3, 0.8]);
      c.dispose();
    });
  }

  test('a photo adjusted on its own keeps a byte-identical edit file after changes to others, retries and another full write', () async {
    final delays = SidecarSyncNotifier.retryDelays;
    SidecarSyncNotifier.retryDelays = const [Duration(milliseconds: 20)];
    addTearDown(() => SidecarSyncNotifier.retryDelays = delays);
    final [a, own, tuned, stuck] = [photo('a.jpg'), photo('own.jpg'), photo('tuned.jpg'), photo('stuck.jpg')];
    putSidecar(own, 1.0);
    await shots().addFiles([a, own, tuned, stuck]);
    syncMode(false);
    edit(tuned, 0.3);
    await settle();
    syncMode(true);
    final before = {for (final path in [own, tuned]) path: sidecarOf(path).readAsBytesSync()};

    // A folder is in the place of the edit file, so this photo cannot be saved and waits for a
    // retry.
    final blocked = Directory(SidecarService.sidecarPath(stuck))..createSync();
    edit(a, 0.5);
    await pumpEventQueue();
    await settle();
    expect(onDisk(a), 0.5);
    blocked.deleteSync();
    for (var i = 0; i < 500 && onDisk(stuck) == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(onDisk(stuck), 0.5, reason: 'was tried again');
    expect(await c.read(sidecarSyncProvider.notifier).flushAll(), isTrue);
    for (final MapEntry(key: path, value: bytes) in before.entries) {
      expect(sidecarOf(path).readAsBytesSync(), bytes, reason: p.basename(path));
    }
    expect([inMemory(own), inMemory(tuned)], [1.0, 0.3]);
    c.dispose();
  });

  test('undo back to no edits: the followers have no edits again, and their edit files are deleted', () async {
    final [a, b] = [photo('a.jpg'), photo('b.jpg')];
    await shots().addFiles([a, b]);
    edit(a, 0.5);
    await settle();
    expect(sidecarOf(b).existsSync(), isTrue);
    docs().undo();
    await settle();
    expect(shots().shotByPath(b)!.hasEdits, isFalse);
    expect([sidecarOf(a).existsSync(), sidecarOf(b).existsSync()], [false, false]);
    edit(a, 0.6);
    expect(inMemory(b), 0.6);
    await settle();
    c.dispose();
  });

  test('photos that were batch synced or read again no longer follow', () async {
    final [a, b, d, e] = [photo('a.jpg'), photo('b.jpg'), photo('d.jpg'), photo('e.jpg')];
    await shots().addFiles([a, b, d, e]);
    edit(a, 0.5);
    await pumpEventQueue();
    await settle();
    final src = EditDocument.original(_grid);
    await shots().syncToPaths({b}, src.copyWith(develop: src.develop.copyWith(exposure: 0.3)), {SyncItem.tone});
    await c.read(sidecarSyncProvider.notifier).reload(d);
    edit(a, 0.6);
    await settle();
    expect([b, d, e].map(inMemory), [0.3, 0.5, 0.6]);
    expect([b, d, e].map(onDisk), [0.3, 0.5, 0.6]);
    c.dispose();
  });

  test('photos with a mismatch or another source size do not follow', () async {
    final [a, b, other] = [photo('a.jpg'), photo('b.jpg'), photo('other.jpg')];
    // Only rated, with a recorded size that is not the one of this photo.
    final mismatched = SidecarV2(document: EditDocument.original(const SourceInfo(300, 200)), rating: 3);
    sidecarOf(other).writeAsStringSync(jsonEncode(SidecarV2Codec.encodeEmbedded(mismatched)));
    await shots().addFiles([a, b, other]);
    edit(a, 0.5);
    await pumpEventQueue();
    await settle();
    putSidecar(b, 1.0); // another program changed its edit file
    final before = {for (final path in [b, other]) path: sidecarOf(path).readAsBytesSync()};
    edit(a, 0.6);
    await settle();
    expect(c.read(sidecarSyncProvider)[b], isA<SidecarConflict>());
    edit(a, 0.7);
    await settle();
    expect([inMemory(b), inMemory(other)], [0.6, 0.0]);
    for (final MapEntry(key: path, value: bytes) in before.entries) {
      expect(sidecarOf(path).readAsBytesSync(), bytes, reason: p.basename(path));
    }
    c.dispose();
  });

  test('auto-save off: photos follow as usual, and nothing is written to disk', () async {
    await c.read(sidecarEnabledProvider.notifier).set(false);
    final [a, b] = [photo('a.jpg'), photo('b.jpg')];
    await shots().addFiles([a, b]);
    edit(a, 0.5);
    await pumpEventQueue();
    edit(a, 0.6);
    await settle();
    expect(inMemory(b), 0.6);
    expect([sidecarOf(a).existsSync(), sidecarOf(b).existsSync()], [false, false]);
    c.dispose();
  });

  test('a photo of another size gets a document with its own grid', () async {
    grids['b.jpg'] = const SourceInfo(300, 200);
    final [a, b] = [photo('a.jpg'), photo('b.jpg')];
    await shots().addFiles([a, b]);
    edit(a, 0.5);
    await settle();
    await pumpEventQueue();
    await settle();
    final doc = shots().shotByPath(b)!.document!;
    expect((doc.source.width, doc.source.height, doc.develop.exposure), (300, 200, 0.5));
    expect(onDisk(b), 0.5);
    c.dispose();
  });

  group('the document is replaced while a slider is dragged: this change is dropped, and screen, list and disk agree', () {
    late String y;
    double? shown() => c.read(documentProvider).doc?.develop.exposure;

    setUp(() async {
      syncMode(false);
      y = photo('y.jpg');
      putSidecar(y, 1.0);
      await shots().addFiles([y]);
      docs().begin();
      docs().preview((d) => d.copyWith(develop: d.develop.copyWith(exposure: 1.5)));
      expect(shown(), 1.5);
    });

    test('reload', () async {
      putSidecar(y, 0.8);
      final bytes = sidecarOf(y).readAsBytesSync();
      await c.read(sidecarSyncProvider.notifier).reload(y);
      docs().commit();
      await settle();
      expect([shown(), inMemory(y)], [0.8, 0.8]);
      expect(sidecarOf(y).readAsBytesSync(), bytes);
      c.dispose();
    });

    test('batch sync', () async {
      final src = EditDocument.original(_grid);
      await shots().syncToPaths(
        {y},
        src.copyWith(develop: src.develop.copyWith(exposure: 0.3)),
        SyncItem.values.toSet(),
      );
      docs().commit();
      await settle();
      expect([shown(), inMemory(y), onDisk(y)], [0.3, 0.3, 0.3]);
      c.dispose();
    });
  });

  group('new tethered photo', () {
    test('inherits the adjustments of the current photo, is saved and keeps following; one that comes with an edit file uses its own', () async {
      final [a, fresh, own] = [photo('a.jpg'), photo('fresh.jpg'), photo('own.jpg')];
      putSidecar(own, 1.0);
      await shots().addFiles([a]);
      edit(a, 0.5);
      await shots().onNewShot(File(fresh));
      select(a);
      await shots().onNewShot(File(own));
      await settle();
      expect([inMemory(fresh), onDisk(fresh)], [0.5, 0.5]);
      expect(inMemory(own), 1.0);
      edit(a, 0.6);
      await settle();
      expect([inMemory(fresh), onDisk(fresh), inMemory(own)], [0.6, 0.6, 1.0]);
      c.dispose();
    });

    test('the current photo was adjusted on its own: the new one inherits from the group, not from the photo on screen', () async {
      final [a, b, y, fresh] = [photo('a.jpg'), photo('b.jpg'), photo('y.jpg'), photo('fresh.jpg')];
      putSidecar(y, -1.0);
      await shots().addFiles([a, b, y]);
      edit(a, 0.5);
      await pumpEventQueue();
      select(y);
      await shots().onNewShot(File(fresh));
      expect([inMemory(fresh), c.read(documentProvider).doc?.develop.exposure], [0.5, 0.5]);
      docs().apply((d) => d.copyWith(develop: d.develop.copyWith(contrast: 20)));
      await settle();
      for (final path in [a, b, fresh]) {
        expect([inMemory(path), onDisk(path)], [0.5, 0.5], reason: p.basename(path));
      }
      expect(inMemory(y), -1.0);
      c.dispose();
    });

    test('the current photo changes while the new one is read: it inherits the latest values', () async {
      final [a, fresh] = [photo('a.jpg'), photo('fresh.jpg')];
      await shots().addFiles([a]);
      edit(a, 0.5);
      final probe = Completer<SourceInfo?>();
      SourceProbe.debugOverride = (path) => path == fresh ? probe.future : Future.value(_grid);
      final arrived = shots().onNewShot(File(fresh));
      await pumpEventQueue();
      edit(a, 0.6);
      probe.complete(_grid);
      await arrived;
      await settle();
      expect([inMemory(fresh), onDisk(fresh)], [0.6, 0.6]);
      c.dispose();
    });
  });

  group('"RAW first": the JPG arrives first, the RAW of the same name later', () {
    late String own, a, jpg, raw;

    /// After every change of the list, whether the current photo is in it. When it is not, the UI
    /// chooses the first one.
    late List<bool> activeListed;

    /// The first photo in the list was adjusted on its own. The current one is the follower a, at
    /// 0.5.
    setUp(() async {
      [own, a, jpg, raw] = [photo('own.jpg'), photo('a.jpg'), photo('x.jpg'), photo('x.arw')];
      putSidecar(own, 1.0);
      await shots().addFiles([own, a]);
      edit(a, 0.5);
      await pumpEventQueue();
      activeListed = [];
      c.listen(filteredShotsProvider, (_, next) {
        activeListed.add(next.any((s) => s.path == c.read(activeShotPathProvider)));
      });
    });

    List<String> listed() => [for (final s in c.read(shotsNotifierProvider)) p.basename(s.path)];

    test('the RAW inherits the adjustments of the JPG, and the JPG leaves no edit file', () async {
      await shots().onNewShot(File(jpg));
      expect(inMemory(jpg), 0.5);
      await shots().onNewShot(File(raw));
      await settle();
      expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
      expect(c.read(activeShotPathProvider), raw);
      expect([inMemory(raw), onDisk(raw), sidecarOf(jpg).existsSync()], [0.5, 0.5, false]);
      expect(activeListed, everyElement(isTrue));
      c.dispose();
    });

    for (final dragging in [false, true]) {
      test('the JPG changes while the RAW is read${dragging ? ', still dragging' : ''}: the RAW inherits the latest values', () async {
        await shots().onNewShot(File(jpg));
        final probe = Completer<SourceInfo?>();
        SourceProbe.debugOverride = (path) => path == raw ? probe.future : Future.value(gridOf(path));
        final arriving = shots().onNewShot(File(raw));
        await pumpEventQueue();
        expect(listed(), ['own.jpg', 'a.jpg', 'x.jpg']);
        if (dragging) {
          docs().begin();
          docs().preview((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.7)));
        } else {
          edit(jpg, 0.7);
        }
        probe.complete(_grid);
        await arriving;
        await settle();
        expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
        expect([inMemory(raw), onDisk(raw)], [0.7, 0.7]);
        expect(c.read(documentProvider).doc?.develop.exposure, 0.7);
        expect(activeListed, everyElement(isTrue));
        c.dispose();
      });
    }

    test('the RAW does not inherit from it: own changes to the JPG are still saved', () async {
      await shots().onNewShot(File(jpg));
      syncMode(false);
      edit(jpg, 0.7);
      await shots().onNewShot(File(raw));
      await settle();
      expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
      expect([inMemory(raw), onDisk(jpg)], [null, 0.7]);
      c.dispose();
    });

    test('the JPG was adjusted on its own: the RAW inherits from the group, and changes to the JPG are still saved', () async {
      syncMode(false);
      await shots().onNewShot(File(jpg));
      edit(jpg, 0.7);
      syncMode(true);
      await shots().onNewShot(File(raw));
      await settle();
      expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
      expect([inMemory(raw), onDisk(raw), onDisk(jpg)], [0.5, 0.5, 0.7]);
      expect(activeListed, everyElement(isTrue));
      c.dispose();
    });

    test('the JPG was adjusted on its own, and a third such photo is chosen while the RAW is read: the RAW inherits from the group, and changes to the JPG are still saved', () async {
      syncMode(false);
      await shots().onNewShot(File(jpg));
      edit(jpg, 0.7);
      syncMode(true);
      final probe = Completer<SourceInfo?>();
      SourceProbe.debugOverride = (path) => path == raw ? probe.future : Future.value(gridOf(path));
      final arriving = shots().onNewShot(File(raw));
      await pumpEventQueue();
      select(own);
      probe.complete(_grid);
      await arriving;
      await settle();
      expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
      expect([inMemory(raw), onDisk(raw), onDisk(jpg), onDisk(a)], [0.5, 0.5, 0.7, 0.5]);
      c.dispose();
    });

    test('the JPG was adjusted on its own and the group has just restarted from it: the RAW inherits from it, and the JPG leaves no edit file', () async {
      syncMode(false);
      await shots().onNewShot(File(jpg));
      syncMode(true);
      edit(own, 0.8);
      edit(jpg, 0.7);
      await shots().onNewShot(File(raw));
      await settle();
      expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
      expect([inMemory(raw), onDisk(raw), sidecarOf(jpg).existsSync()], [0.7, 0.7, false]);
      expect([onDisk(own), onDisk(a)], [0.8, 0.5]);
      c.dispose();
    });

    for (final rawFirst in [true, false]) {
      test('both arrive close together and the ${rawFirst ? 'RAW' : 'JPG'} is read first: only the RAW stays', () async {
        final probes = {for (final path in [jpg, raw]) path: Completer<SourceInfo?>()};
        SourceProbe.debugOverride = (path) => probes[path]?.future ?? Future.value(gridOf(path));
        final arriving = [shots().onNewShot(File(jpg)), shots().onNewShot(File(raw))];
        await pumpEventQueue();
        for (final path in rawFirst ? [raw, jpg] : [jpg, raw]) {
          probes[path]!.complete(_grid);
          await pumpEventQueue();
          expect(listed(), isNot(contains('x.jpg')));
        }
        await arriving.wait;
        expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
        expect(c.read(activeShotPathProvider), raw);
        expect(activeListed, everyElement(isTrue));
        c.dispose();
      });
    }
  });

  group('photos of unknown size', () {
    late Completer<void> probing;
    setUp(() {
      probing = Completer<void>();
      SourceProbe.debugOverride = (path) async {
        await probing.future;
        return gridOf(path);
      };
    });

    test('two changes in a row: all end up with the second one, and are saved', () async {
      final paths = [photo('a.jpg'), photo('b.jpg'), photo('d.jpg'), photo('e.jpg')];
      await shots().addFiles(paths);
      edit(paths.first, 0.5);
      await pumpEventQueue();
      edit(paths.first, 0.6);
      probing.complete();
      await pumpEventQueue();
      await settle();
      expect(paths.map(inMemory), everyElement(0.6));
      expect(paths.map(onDisk), everyElement(0.6));
      c.dispose();
    });

    test('a photo batch synced while queued for its probe is not replaced when its turn comes', () async {
      final [a, slow, b] = [photo('a.jpg'), photo('slow.jpg'), photo('b.jpg')];
      SourceProbe.debugOverride = (path) async {
        if (path == slow) await probing.future;
        return gridOf(path);
      };
      await shots().addFiles([a, slow, b]);
      edit(a, 0.5);
      final src = EditDocument.original(_grid);
      await shots().syncToPaths({b}, src.copyWith(develop: src.develop.copyWith(exposure: 0.3)), {SyncItem.tone});
      probing.complete();
      await pumpEventQueue();
      await settle();
      expect([inMemory(slow), inMemory(b), onDisk(b)], [0.5, 0.3, 0.3]);
      c.dispose();
    });

    test('a photo replaced when it was opened and then changed on its own is not replaced again after its probe', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      edit(a, 0.5);
      syncMode(false);
      edit(b, 0.3);
      probing.complete();
      await pumpEventQueue();
      await settle();
      expect([inMemory(b), onDisk(b)], [0.3, 0.3]);
      c.dispose();
    });

    test('size cannot be probed: replaced once the photo is opened and decoded', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      SourceProbe.debugOverride = (_) async => null;
      c.read(_decoding.notifier).start(b);
      edit(a, 0.5);
      await pumpEventQueue();
      expect(inMemory(b), isNull);
      select(b);
      c.read(_decoding.notifier).finish(b);
      await pumpEventQueue();
      expect(c.read(documentProvider).doc?.develop.exposure, 0.5);
      await settle();
      expect(onDisk(b), 0.5);
      c.dispose();
    });

    test('already decoded when it is opened: shows the inherited values at once', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      edit(a, 0.5);
      select(b);
      expect(c.read(documentProvider).doc?.develop.exposure, 0.5);
      probing.complete();
      await settle();
      expect([inMemory(a), onDisk(b)], [0.5, 0.5]);
      c.dispose();
    });

    for (final decodedFirst in [true, false]) {
      test('opened right away, ${decodedFirst ? 'decoded first' : 'probed first'}: shows the inherited values, and another change does not lose those of the previous photo', () async {
        final [a, b] = [photo('a.jpg'), photo('b.jpg')];
        await shots().addFiles([a, b]);
        c.read(_decoding.notifier).start(b);
        edit(a, 0.5);
        select(b);
        expect(c.read(documentProvider).doc, isNull);
        final steps = [
          () => c.read(_decoding.notifier).finish(b),
          probing.complete,
        ];
        for (final step in decodedFirst ? steps : steps.reversed) {
          step();
          await pumpEventQueue();
          expect(c.read(documentProvider).doc?.develop.exposure, 0.5);
        }
        expect(c.read(documentProvider).history, hasLength(1));
        docs().apply((d) => d.copyWith(develop: d.develop.copyWith(contrast: 0.2)));
        await settle();
        expect([inMemory(a), onDisk(a), onDisk(b)], [0.5, 0.5, 0.5]);
        c.dispose();
      });
    }
  });

  group('a photo without edits gets the current adjustments of the group when it is opened', () {
    void contrast(double v) => docs().apply((d) => d.copyWith(develop: d.develop.copyWith(contrast: v)));
    (double?, double?) shown() {
      final develop = c.read(documentProvider).doc?.develop;
      return (develop?.exposure, develop?.contrast);
    }

    (double?, double?) memory(String path) {
      final develop = shots().shotByPath(path)!.document?.develop;
      return (develop?.exposure, develop?.contrast);
    }

    (double?, double?) disk(String path) {
      final develop = ((jsonDecode(sidecarOf(path).readAsStringSync()) as Map)['document'] as Map)['develop'] as Map;
      return (develop['exposure'] as double?, develop['contrast'] as double?);
    }

    int historyLength() => c.read(documentProvider).history.length;

    /// Sets a to 0.5, and b follows.
    Future<(String, String)> group() async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      edit(a, 0.5);
      await settle();
      expect([inMemory(a), inMemory(b)], [0.5, 0.5]);
      return (a, b);
    }

    /// Imports [path] while another photo is current: in the list it has no edits yet.
    Future<void> import(String path) async {
      final other = photo('other.jpg');
      putSidecar(other, 2.0);
      await shots().addFiles([other, path]);
      expect(SidecarV2.isDefaultDocument(shots().shotByPath(path)!.document), isTrue);
    }

    /// Changes the contrast of x and undoes it: the exposure stays all the time.
    Future<void> tweakAndUndo(List<String> all) async {
      expect(shown(), (0.5, 0.0));
      expect([historyLength(), c.read(documentProvider).canUndo], [1, false]);
      contrast(20);
      await settle();
      expect([for (final path in all) memory(path)], everyElement((0.5, 20.0)));
      expect([for (final path in all) disk(path)], everyElement((0.5, 20.0)));
      docs().undo();
      await settle();
      expect([for (final path in all) memory(path)], everyElement((0.5, 0.0)));
      expect([for (final path in all) onDisk(path)], everyElement(0.5));
    }

    test('import a photo and change it: the adjustments of the others stay', () async {
      final (a, b) = await group();
      final x = photo('x.jpg');
      await import(x);
      select(x);
      await tweakAndUndo([a, b, x]);
      c.dispose();
    });

    test('opened without any change: saved too, and follows from then on; a photo of another size gets a document with its own grid', () async {
      final (a, _) = await group();
      grids['x.jpg'] = const SourceInfo(300, 200);
      final x = photo('x.jpg');
      await import(x);
      select(x);
      await settle();
      expect([memory(x), disk(x)], everyElement((0.5, 0.0)));
      final state = c.read(documentProvider);
      expect((state.doc!.source.width, state.doc!.source.height, state.readOnly), (300, 200, false));
      edit(a, 0.6);
      await settle();
      expect([inMemory(x), onDisk(x)], [0.6, 0.6]);
      c.dispose();
    });

    test('opened before it is decoded: replaced once it is decoded', () async {
      final (a, b) = await group();
      final x = photo('x.jpg');
      c.read(_decoding.notifier).start(x);
      await shots().addFiles([x]);
      expect(c.read(documentProvider).doc, isNull);
      c.read(_decoding.notifier).finish(x);
      await pumpEventQueue();
      await tweakAndUndo([a, b, x]);
      c.dispose();
    });

    test('a photo with only a rating gets them too and keeps its rating; one with its own edits uses those', () async {
      final (a, b) = await group();
      final [x, own] = [photo('x.jpg'), photo('own.jpg')];
      sidecarOf(x).writeAsStringSync(
        jsonEncode({'version': 1, 'params': <String, dynamic>{}, 'rating': 4, 'flag': 'none'}),
      );
      putSidecar(own, 1.0);
      await shots().addFiles([x]);
      await tweakAndUndo([a, b, x]);
      expect(shots().shotByPath(x)!.rating, 4);
      expect((jsonDecode(sidecarOf(x).readAsStringSync()) as Map)['rating'], 4);

      await shots().addFiles([own]);
      expect(shown(), (1.0, 0.0));
      edit(a, 0.6);
      await settle();
      expect([inMemory(x), inMemory(own)], [0.6, 1.0]);
      c.dispose();
    });

    for (final (how, off, on) in [
      ('sync mode turned on', () => syncMode(false), () => syncMode(true)),
      ('camera connected', () => session().disconnect(), () => session().connect()),
    ]) {
      test('$how: the photo on screen gets them at that moment, and it cannot be undone', () async {
        final (a, b) = await group();
        off();
        final x = photo('x.jpg');
        await shots().addFiles([x]);
        expect(shown(), (0.0, 0.0));
        edit(x, 0.9);
        docs().undo();
        on();
        await pumpEventQueue();
        await tweakAndUndo([a, b, x]);
        c.dispose();
      });

      test('$how while a slider is dragged: the release drops the change and applies them', () async {
        final (a, b) = await group();
        off();
        final x = photo('x.jpg');
        await shots().addFiles([x]);
        void drag(double v) => docs().edit((d) => d.copyWith(develop: d.develop.copyWith(contrast: v)));
        final dragging = c.read(isUserDraggingSliderProvider.notifier)..set(true);
        drag(10);
        on();
        await pumpEventQueue();
        drag(20);
        expect(shown(), (0.0, 20.0));
        dragging.set(false);
        expect(shown(), (0.5, 0.0));
        await tweakAndUndo([a, b, x]);
        c.dispose();
      });

      test('$how while a slider is held but not dragged: applied at the release', () async {
        final (a, b) = await group();
        off();
        final x = photo('x.jpg');
        await shots().addFiles([x]);
        final dragging = c.read(isUserDraggingSliderProvider.notifier)..set(true);
        on();
        await pumpEventQueue();
        expect(shown(), (0.0, 0.0));
        dragging.set(false);
        await tweakAndUndo([a, b, x]);
        c.dispose();
      });
    }

    test('a photo with unreadable edits is not replaced, and changes to it do not reach the others; discarding the file without changes applies them at once', () async {
      final (a, b) = await group();
      final x = photo('x.jpg');
      sidecarOf(x).writeAsStringSync('{"version": 1, "params": {"expo');
      final bytes = sidecarOf(x).readAsBytesSync();
      await import(x);
      select(x);
      expect(shown(), (0.0, 0.0));
      contrast(20);
      await settle();
      expect([memory(a), memory(b), disk(a), disk(b)], everyElement((0.5, 0.0)));
      expect(sidecarOf(x).readAsBytesSync(), bytes);
      docs().undo();
      await c.read(sidecarSyncProvider.notifier).discardCorrupt(x);
      await tweakAndUndo([a, b, x]);
      c.dispose();
    });

    test('a photo with edits whose edit file is gone from the disk: reading again applies them, and an undo brings the old ones back', () async {
      final (a, b) = await group();
      final x = photo('x.jpg');
      putSidecar(x, 0.9);
      await shots().addFiles([x]);
      expect(shown(), (0.9, 0.0));
      sidecarOf(x).deleteSync();
      await c.read(sidecarSyncProvider.notifier).reload(x);
      expect([shown(), memory(x)], everyElement((0.5, 0.0)));
      await settle();
      expect(disk(x), (0.5, 0.0));
      docs().undo();
      expect(shown(), (0.9, 0.0));
      await settle();
      expect([a, b].map(inMemory), [0.5, 0.5]);
      expect([a, b].map(onDisk), [0.5, 0.5]);
      c.dispose();
    });

    test('a photo without edits: reading again applies them, without an undo', () async {
      final (a, b) = await group();
      final x = photo('x.jpg');
      sidecarOf(x).writeAsStringSync('{"version": 1, "params": {"expo');
      await shots().addFiles([x]);
      expect(shown(), (0.0, 0.0));
      sidecarOf(x).deleteSync();
      await c.read(sidecarSyncProvider.notifier).reload(x);
      await tweakAndUndo([a, b, x]);
      c.dispose();
    });

    test('the group was undone to no edits and a new photo inherited from one adjusted on its own: a photo opened afterwards follows the new one, and a change does not replace the latter', () async {
      final (a, b) = await group();
      docs().undo();
      final y = photo('y.jpg');
      putSidecar(y, -1.0);
      await shots().addFiles([y]);
      final n = photo('n.jpg');
      await shots().onNewShot(File(n));
      expect(inMemory(n), -1.0);
      select(a);
      expect([shown(), memory(a)], everyElement((-1.0, 0.0)));
      contrast(20);
      await settle();
      expect([for (final path in [a, b, n]) memory(path)], everyElement((-1.0, 20.0)));
      expect(memory(y), (-1.0, 0.0));
      c.dispose();
    });

    test('every photo of the group was changed on its own: there is nothing to apply', () async {
      final (a, b) = await group();
      syncMode(false);
      edit(a, 0.6);
      edit(b, 0.7);
      syncMode(true);
      final x = photo('x.jpg');
      await shots().addFiles([x]);
      await pumpEventQueue();
      expect(shown(), (0.0, 0.0));
      expect(SidecarV2.isDefaultDocument(shots().shotByPath(x)!.document), isTrue);
      c.dispose();
    });

    test('only the photo just taken follows: what is applied is what it inherited', () async {
      final [y, n, x] = [photo('y.jpg'), photo('n.jpg'), photo('x.jpg')];
      putSidecar(y, 0.5);
      await shots().addFiles([y]);
      await shots().onNewShot(File(n));
      expect(inMemory(n), 0.5);
      await shots().addFiles([x]);
      expect(shown(), (0.5, 0.0));
      contrast(20);
      await settle();
      expect([memory(n), memory(y)], [(0.5, 20.0), (0.5, 0.0)]);
      c.dispose();
    });
  });

  group('changing a photo that was adjusted on its own', () {
    /// Memory and disk both equal [want] (path → exposure, where null means no edits and no edit
    /// file).
    Future<void> expectAll(Map<String, double?> want) async {
      await pumpEventQueue();
      await settle();
      expect({
        for (final path in want.keys) path: shots().shotByPath(path)!.hasEdits ? inMemory(path) : null,
      }, want);
      expect({for (final path in want.keys) path: onDisk(path)}, want);
    }

    /// With sync mode off sets x to 0.9. After turning it on sets a to 0.5, and b follows.
    Future<(String, String, String)> tuned() async {
      final [x, a, b] = [photo('x.jpg'), photo('a.jpg'), photo('b.jpg')];
      syncMode(false);
      await shots().addFiles([x, a, b]);
      edit(x, 0.9);
      syncMode(true);
      edit(a, 0.5);
      await expectAll({x: 0.9, a: 0.5, b: 0.5});
      return (x, a, b);
    }

    /// Imports [path] without opening it.
    Future<void> importUnopened(String path) async {
      final other = photo('other.jpg');
      putSidecar(other, 2.0);
      await shots().addFiles([other, path]);
    }

    void reset() => docs().apply((d) => EditDocument.original(d.source));

    test('undo back to no edits and redo change only this photo, and opening it again does not apply those of the group', () async {
      final (x, a, b) = await tuned();
      select(x);
      docs().undo();
      await expectAll({x: null, a: 0.5, b: 0.5});
      edit(a, 0.6);
      await expectAll({x: null, a: 0.6, b: 0.6});
      select(x);
      await expectAll({x: null, a: 0.6, b: 0.6});
      docs().redo();
      await expectAll({x: 0.9, a: 0.6, b: 0.6});
      c.dispose();
    });

    test('another change after undoing back to no edits: it stays', () async {
      final (x, a, b) = await tuned();
      select(x);
      docs().undo();
      edit(x, 0.1);
      await expectAll({x: 0.1, a: 0.5, b: 0.5});
      expect(c.read(documentProvider).doc?.develop.exposure, 0.1);
      c.dispose();
    });

    test('reset: the others are unchanged, and later photos still inherit from the group', () async {
      final (x, a, b) = await tuned();
      select(x);
      reset();
      await expectAll({x: null, a: 0.5, b: 0.5});
      final fresh = photo('fresh.jpg');
      await shots().onNewShot(File(fresh));
      await expectAll({x: null, a: 0.5, b: 0.5, fresh: 0.5});
      c.dispose();
    });

    test('changed: the group restarts from it, and photos without edits and later ones follow it, while earlier followers stay', () async {
      final (x, a, b) = await tuned();
      final u = photo('u.jpg');
      await importUnopened(u);
      edit(x, 0.8);
      await expectAll({x: 0.8, a: 0.5, b: 0.5, u: 0.8});
      final fresh = photo('fresh.jpg');
      await shots().onNewShot(File(fresh));
      await expectAll({x: 0.8, a: 0.5, b: 0.5, u: 0.8, fresh: 0.8});
      edit(a, 0.7);
      await expectAll({x: 0.8, a: 0.7, b: 0.5, u: 0.8, fresh: 0.8});
      c.dispose();
    });

    test('an undo after the restart reaches the followers too; once another photo leads, an undo changes only this photo', () async {
      final [y, a, b] = [photo('y.jpg'), photo('a.jpg'), photo('b.jpg')];
      syncMode(false);
      await shots().addFiles([y, a, b]);
      edit(y, 0.9);
      syncMode(true);
      edit(y, 0.3);
      await expectAll({y: 0.3, a: 0.3, b: 0.3});
      edit(y, 0.4);
      await expectAll({y: 0.4, a: 0.4, b: 0.4});
      docs().undo();
      await expectAll({y: 0.3, a: 0.3, b: 0.3});
      edit(a, 0.6);
      await expectAll({y: 0.3, a: 0.6, b: 0.6});
      select(y);
      docs().undo();
      await expectAll({y: 0.9, a: 0.6, b: 0.6});
      c.dispose();
    });

    test('a new photo arrives while it is current and there is no group yet: the new one inherits from it and follows later changes', () async {
      final [y, n] = [photo('y.jpg'), photo('n.jpg')];
      syncMode(false);
      await shots().addFiles([y]);
      edit(y, 0.9);
      syncMode(true);
      await shots().onNewShot(File(n));
      await expectAll({y: 0.9, n: 0.9});
      edit(y, 0.8);
      await expectAll({y: 0.8, n: 0.8});
      c.dispose();
    });

    test('a rewrite that is not in the history (the source of a spot heal) changes only this photo, and the others still follow the previous one', () async {
      final (x, a, b) = await tuned();
      select(x);
      final ok = docs().rewriteHistory(
        (d) => d.develop.exposure == 0.9 ? d.copyWith(develop: d.develop.copyWith(contrast: 10)) : d,
      );
      expect([ok, shots().shotByPath(x)!.document?.develop.contrast], [true, 10.0]);
      await expectAll({x: 0.9, a: 0.5, b: 0.5});
      edit(a, 0.6);
      await expectAll({x: 0.9, a: 0.6, b: 0.6});
      c.dispose();
    });

    test('it changes while the sizes of all others are being probed: a photo imported and opened meanwhile gets the values too', () async {
      final [x, a, b, u] = [photo('x.jpg'), photo('a.jpg'), photo('b.jpg'), photo('u.jpg')];
      putSidecar(x, 0.9);
      await shots().addFiles([x, a, b]);
      final probe = Completer<SourceInfo?>();
      SourceProbe.debugOverride = (path) => path == a ? probe.future : Future.value(gridOf(path));
      edit(x, 0.3);
      await pumpEventQueue();
      expect([a, b].map(inMemory), [null, null]);
      await shots().addFiles([u]);
      expect(c.read(documentProvider).doc?.develop.exposure, 0.3);
      probe.complete(_grid);
      await expectAll({x: 0.3, a: 0.3, b: 0.3, u: 0.3});
      c.dispose();
    });
  });

  testWidgets('followers are written only after three seconds; when one is changed on its own meanwhile, its own values are written', (tester) async {
    Future<void> step() async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    Future<void> until(bool Function() done) async {
      final sw = Stopwatch()..start();
      while (!done()) {
        if (sw.elapsed.inSeconds >= 10) fail('timed out');
        await step();
      }
    }

    final [a, b, d] = [photo('a.jpg'), photo('b.jpg'), photo('d.jpg')];
    await tester.runAsync(() async {
      await shots().addFiles([a, b, d]);
      for (final path in [a, b, d]) {
        await SourceProbe.of(path);
      }
    });
    edit(a, 0.5);
    await tester.pump(const Duration(seconds: 1));
    await until(() => onDisk(a) == 0.5);
    syncMode(false);
    edit(b, 0.3);
    await tester.pump(const Duration(seconds: 1));
    await until(() => onDisk(b) == 0.3);
    expect(onDisk(d), isNull);
    await tester.pump(const Duration(seconds: 1));
    await until(() => onDisk(d) == 0.5);
    await tester.pump(const Duration(seconds: 3));
    for (var i = 0; i < 10; i++) {
      await step();
    }
    expect(onDisk(b), 0.3);
    c.dispose();
  });
}
