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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/sync_options.dart';
import 'package:e4pix/persistence/codec_v2/sidecar_v2.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/tether/tether_watcher.dart';
import 'package:e4pix/state/providers.dart';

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
    dir = Directory.systemTemp.createTempSync('e4pix_sync_mode_');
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

  test('没有编辑的跟着变，也存盘；有自己的编辑的、编辑读不出的，内存和磁盘都不变', () async {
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
    expect([inMemory(a), onDisk(a), onDisk(b)], [0.7, 0.7, 0.7], reason: '反过来也跟着变');

    expect(inMemory(own), 1.0);
    expect(inMemory(broken), isNull);
    for (final MapEntry(key: path, value: bytes) in before.entries) {
      expect(sidecarOf(path).readAsBytesSync(), bytes);
    }
    c.dispose();
  });

  test('改有自己的编辑的那一张：别的跟着变，它自己仍然不跟', () async {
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
    ('关掉同步模式', () => syncMode(false), () => syncMode(true)),
    ('断开联机', () => session().disconnect(), () => session().connect()),
  ]) {
    test('$how时单独改过的，回来之后不再跟着变', () async {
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

  test('单独调过的照片，改了别的之后重试过、又全部写过一遍：编辑文件逐字节不变', () async {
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
    expect(onDisk(stuck), 0.5, reason: '重试过了');
    expect(await c.read(sidecarSyncProvider.notifier).flushAll(), isTrue);
    for (final MapEntry(key: path, value: bytes) in before.entries) {
      expect(sidecarOf(path).readAsBytesSync(), bytes, reason: p.basename(path));
    }
    expect([inMemory(own), inMemory(tuned)], [1.0, 0.3]);
    c.dispose();
  });

  test('撤销到没有编辑：跟着变的也回到没有编辑，它们的编辑文件删掉', () async {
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

  test('批量同步过的、重新读取过的，之后不再跟着变', () async {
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

  test('对不上的、源图尺寸不符的不跟着变', () async {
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

  test('自动保存关着：照样跟着变，磁盘上不写', () async {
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

  test('尺寸不同的照片，换过去的文档是它自己的网格', () async {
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

  group('拖着滑块的时候换掉了文档：这一下丢掉，画面、列表、磁盘一样', () {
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

    test('重新读取', () async {
      putSidecar(y, 0.8);
      final bytes = sidecarOf(y).readAsBytesSync();
      await c.read(sidecarSyncProvider.notifier).reload(y);
      docs().commit();
      await settle();
      expect([shown(), inMemory(y)], [0.8, 0.8]);
      expect(sidecarOf(y).readAsBytesSync(), bytes);
      c.dispose();
    });

    test('批量同步', () async {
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

  group('联机来的新照片', () {
    test('沿用当前照片的调整，也存盘，之后继续跟着变；带着编辑文件来的用自己的', () async {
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

    test('正停在单独调过的一张上：沿用这一组的，不是眼前这张的', () async {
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

    test('读它的时候当前照片又改了：沿用改过之后的', () async {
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

  group('「RAW 优先」：同名的 JPG 先到，RAW 后到', () {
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

    test('RAW 沿用 JPG 的调整，JPG 不留编辑文件', () async {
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
      test('读 RAW 的时候在 JPG 上改了${dragging ? '，还没松手' : ''}：沿用改过之后的', () async {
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

    test('RAW 没有沿用它的：JPG 上单独改的照样存上', () async {
      await shots().onNewShot(File(jpg));
      syncMode(false);
      edit(jpg, 0.7);
      await shots().onNewShot(File(raw));
      await settle();
      expect(listed(), ['own.jpg', 'a.jpg', 'x.arw']);
      expect([inMemory(raw), onDisk(jpg)], [null, 0.7]);
      c.dispose();
    });

    test('JPG 是单独调过的：RAW 沿用这一组的，JPG 上改的照样存上', () async {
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

    test('JPG 是单独调过的，读 RAW 的时候换到了第三张单独调过的：RAW 沿用这一组的，JPG 上改的照样存上', () async {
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

    test('JPG 是单独调过的，刚从它重新开始跟：RAW 沿用它的，JPG 不留编辑文件', () async {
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
      test('两张前后脚到，${rawFirst ? 'RAW' : 'JPG'} 先读完：只留 RAW', () async {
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

  group('尺寸还不知道的照片', () {
    late Completer<void> probing;
    setUp(() {
      probing = Completer<void>();
      SourceProbe.debugOverride = (path) async {
        await probing.future;
        return gridOf(path);
      };
    });

    test('连着改两次：最后都是第二次的，也都存上', () async {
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

    test('排在后面等着探测时被批量同步的，轮到它时不再换', () async {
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

    test('切过去时换上、接着单独改过的，探测完不再换', () async {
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

    test('探测不出尺寸的：切过去、解码完就换上', () async {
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

    test('切过去的那一刻已经解码好了：马上看到换过来的', () async {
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
      test('马上切过去，${decodedFirst ? '先解码完' : '先探测完'}：看到的是换过来的，再改不会把前一张的改动盖掉', () async {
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

  group('还没有编辑的照片，打开时换上这一组现在的调整', () {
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

    test('导入一张再改：别的照片原来的调整还在', () async {
      final (a, b) = await group();
      final x = photo('x.jpg');
      await import(x);
      select(x);
      await tweakAndUndo([a, b, x]);
      c.dispose();
    });

    test('打开了什么都不改：也存上，之后跟着变；尺寸不同的，文档是它自己的网格', () async {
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

    test('没解码完就打开的，解码完换上', () async {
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

    test('只打过星的也换上，星级还在；有自己的编辑的用自己的', () async {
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
      ('打开同步模式', () => syncMode(false), () => syncMode(true)),
      ('连上相机', () => session().disconnect(), () => session().connect()),
    ]) {
      test('$how的那一刻，眼前这一张换上，不能撤销', () async {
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

      test('$how时正在拖滑块：松手时丢掉这一下，换上', () async {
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

      test('$how时按着滑块还没有拖：松手时换上', () async {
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

    test('编辑读不出的不换，在上面改也不带给别的；没改过就放弃它，马上换上', () async {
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

    test('有编辑的，磁盘上的编辑文件没了：重新读取换上，能撤销回原来的', () async {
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

    test('没有编辑的：重新读取换上，不能撤销', () async {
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

    test('这一组撤销到没有编辑，新照片沿用了单独调过的那一张：回来打开的跟着它，改了不会把它的换掉', () async {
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

    test('这一组每一张都单独改过了：没有可以换上的', () async {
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

    test('只有刚拍的那张跟着变：换上的是它沿用的那一份', () async {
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

  group('改自己单独调过的一张', () {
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

    test('撤销到没有编辑、重做：都只改它自己，再打开也不换上这一组的', () async {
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

    test('撤销到没有编辑之后再动一下：这一下留着', () async {
      final (x, a, b) = await tuned();
      select(x);
      docs().undo();
      edit(x, 0.1);
      await expectAll({x: 0.1, a: 0.5, b: 0.5});
      expect(c.read(documentProvider).doc?.develop.exposure, 0.1);
      c.dispose();
    });

    test('重置：别的不变，之后来的新照片还是沿用这一组的', () async {
      final (x, a, b) = await tuned();
      select(x);
      reset();
      await expectAll({x: null, a: 0.5, b: 0.5});
      final fresh = photo('fresh.jpg');
      await shots().onNewShot(File(fresh));
      await expectAll({x: null, a: 0.5, b: 0.5, fresh: 0.5});
      c.dispose();
    });

    test('改了：从它重新开始，没有编辑的和之后来的新照片跟它，原来跟着变的不动', () async {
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

    test('从它开始的，撤销也带给跟着变的；换了一张带之后，撤销只改它自己', () async {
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

    test('停在它上面来了新照片，还没有这一组：新照片沿用它的，再改它也跟着变', () async {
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

    test('不进历史的改写（污点修复写回源点）：只改它自己，别的还跟着原来那张', () async {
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

    test('改了它，别的都还在探测尺寸：这时导入并打开的也换上', () async {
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

  testWidgets('跟着变的三秒之后才写；这期间单独改了它，写的是单独改的', (tester) async {
    Future<void> step() async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }

    Future<void> until(bool Function() done) async {
      final sw = Stopwatch()..start();
      while (!done()) {
        if (sw.elapsed.inSeconds >= 10) fail('等不到');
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
