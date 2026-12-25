// 联机拍摄的同步模式：改一张，没单独调过的照片都跟着变，也都存盘；自己单独调过的不变
//
// 真实的照片列表、文档、sidecar 读写；联机会话、「解码完成」和尺寸的探测由测试给

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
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

/// 还没解码完的照片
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

  /// 文件名 → 尺寸，没有写的都是 [_grid]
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

  /// 等着的保存全部写完
  Future<void> settle() => c.read(sidecarSyncProvider.notifier).settle();

  File sidecarOf(String path) => File(SidecarService.sidecarPath(path));
  String photo(String name) => (File(p.join(dir.path, name))..writeAsBytesSync([0, 1, 2, 3])).path;

  /// 别的时候存过的编辑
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
    await pumpEventQueue(); // 第一次改时别的照片要先探测尺寸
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
      await pumpEventQueue(); // 第一次改时别的照片要先探测尺寸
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

    // 编辑文件的位置上是文件夹：这一张存不上，要等重试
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

    /// 每次列表变了之后，当前照片在不在里面（界面上不在时会改选第一张）
    late List<bool> activeListed;

    /// 列表第一张是单独调过的；停在跟着变的 a 上，它是 0.5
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

    test('探测途中单独改过的，不再换', () async {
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
