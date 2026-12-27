// Sync to the selected photos: photos whose edits cannot be saved are skipped and named, and every
// synced photo can be undone whether or not "keep edit history" is on.
//
// The photo list, documents and sidecar files are real. The test decides when decoding finishes and
// what size a probe finds.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/models/sync_options.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/tether/tether_watcher.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/translations.dart';

const _grid = SourceInfo(600, 400);

EditDocument _exposed(double v, {SourceInfo source = _grid}) =>
    EditDocument(source: source, develop: DevelopParams(exposure: v));

class _FakeSession extends TetherSessionNotifier {
  @override
  TetherSession? build() => null;
  void connect() => state = TetherSession(watcher: TetherWatcher('unused'), watchPath: 'unused');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;

  /// Photo size by file name. Files not listed have [_grid]. Null means the probe fails.
  late Map<String, SourceInfo?> grids;
  SourceInfo? gridOf(String path) => grids.containsKey(p.basename(path)) ? grids[p.basename(path)] : _grid;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    grids = {};
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (path) async => gridOf(path);
    dir = Directory.systemTemp.createTempSync('lightkiln_batch_sync_');
    c = ProviderContainer(
      overrides: [
        tetherSessionNotifierProvider.overrideWith(_FakeSession.new),
        activeSourceInfoProvider.overrideWith((ref) {
          final path = ref.watch(activeShotPathProvider);
          return path == null ? null : gridOf(path);
        }),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() async {
      await c.read(sidecarSyncProvider.notifier).settle();
      c.dispose();
      SourceProbe.debugOverride = null;
      dir.deleteSync(recursive: true);
    });
  });

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  DocumentNotifier docs() => c.read(documentProvider.notifier);
  DocumentState shown() => c.read(documentProvider);
  void select(String path) => c.read(selectShotProvider)(shots().shotByPath(path)!);
  void edit(double exposure) =>
      docs().apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: exposure)));
  Future<void> settle() => c.read(sidecarSyncProvider.notifier).settle();

  /// Starts a tethering session and turns sync mode on.
  void connect() {
    (c.read(tetherSessionNotifierProvider.notifier) as _FakeSession).connect();
    c.read(preserveParamsProvider.notifier).set(true);
  }

  String photo(String name) => (File(p.join(dir.path, name))..writeAsBytesSync([0, 1, 2, 3])).path;
  File sidecarOf(String path) => File(SidecarService.sidecarPath(path));

  /// Edits saved at an earlier time.
  void putSidecar(String path, double exposure, {SourceInfo source = _grid}) => sidecarOf(path).writeAsStringSync(
    jsonEncode(SidecarV2Codec.encodeEmbedded(SidecarV2(document: _exposed(exposure, source: source)))),
  );

  double? inMemory(String path) => shots().shotByPath(path)!.document?.develop.exposure;
  double? onDisk(String path) {
    if (!sidecarOf(path).existsSync()) return null;
    final json = jsonDecode(sidecarOf(path).readAsStringSync()) as Map;
    return ((json['document'] as Map)['develop'] as Map)['exposure'] as double?;
  }

  Future<SyncReport> sync(Iterable<String> paths, {double exposure = 0.5}) =>
      shots().syncToPaths(paths.toSet(), _exposed(exposure), {SyncItem.tone});

  group('photos whose edits cannot be saved are skipped', () {
    test('a photo whose edits failed to load is named in the result and unchanged in memory and on disk; the others are synced', () async {
      final [a, b, broken] = [photo('a.jpg'), photo('b.jpg'), photo('broken.jpg')];
      sidecarOf(broken).writeAsStringSync('{"version": 1, "params": {"expo');
      final before = sidecarOf(broken).readAsBytesSync();
      await shots().addFiles([a, b, broken]);

      final report = await sync([a, b, broken]);
      expect([report.synced, report.skipped, report.aspectDiffers], [2, [broken], 0]);
      await settle();
      expect([inMemory(a), inMemory(b), onDisk(a), onDisk(b)], [0.5, 0.5, 0.5, 0.5]);
      expect(inMemory(broken), isNull);
      expect(sidecarOf(broken).readAsBytesSync(), before);
    });

    test('a photo whose edit file was changed from outside', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      putSidecar(b, 1.0);
      await shots().addFiles([a, b]);
      putSidecar(b, 2.0); // Changed from outside.
      select(b);
      edit(0.1);
      await settle();
      expect(c.read(sidecarSyncProvider)[b], isA<SidecarConflict>());

      final report = await sync([a, b]);
      expect([report.synced, report.skipped], [1, [b]]);
      await settle();
      expect([inMemory(a), inMemory(b), onDisk(b)], [0.5, 0.1, 2.0]);
    });

    test('a photo whose source size does not match', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      putSidecar(b, 1.0, source: const SourceInfo(300, 200));
      await shots().addFiles([a, b]);

      final report = await sync([a, b]);
      expect([report.synced, report.skipped], [1, [b]]);
      await settle();
      expect([inMemory(b), onDisk(b)], [1.0, 1.0]);
    });

    test('a photo whose size cannot be probed', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      grids['b.jpg'] = null;
      await shots().addFiles([a, b]);

      final report = await sync([a, b]);
      expect([report.synced, report.skipped], [1, [b]]);
      expect(inMemory(b), isNull);
    });
  });

  test('a photo edited while the sizes are probed gets the sync on top of that edit', () async {
    final [a, slow] = [photo('a.jpg'), photo('slow.jpg')];
    await shots().addFiles([a, slow]);
    final probing = Completer<void>();
    SourceProbe.debugOverride = (path) async {
      if (path == slow) await probing.future;
      return _grid;
    };
    final done = sync([a, slow]);
    docs().apply((d) => d.copyWith(develop: d.develop.copyWith(saturation: 0.2)));
    probing.complete();
    expect((await done).synced, 2);
    final develop = shots().shotByPath(a)!.document!.develop;
    expect((develop.exposure, develop.saturation), (0.5, 0.2));
    docs().undo();
    expect((shown().doc!.develop.exposure, shown().doc!.develop.saturation), (0, 0.2));
  });

  group('undo', () {
    for (final preserve in [true, false]) {
      test('undo and redo after switching to it, also after leaving and coming back ("keep edit history" ${preserve ? 'on' : 'off'})', () async {
        await c.read(preserveHistoryProvider.notifier).set(preserve);
        final [a, b] = [photo('a.jpg'), photo('b.jpg')];
        putSidecar(b, 1.0);
        await shots().addFiles([a, b]);
        await sync([b]);

        select(b);
        expect([shown().history.length, shown().history.last.labelKeys], [2, ['sync']]);
        docs().undo();
        expect(inMemory(b), 1.0);
        docs().redo();
        expect(inMemory(b), 0.5);

        select(a);
        select(b);
        expect((shown().doc!.develop.exposure, shown().canUndo), (0.5, true));
        docs().undo();
        await settle();
        expect([inMemory(b), onDisk(b)], [1.0, 1.0]);
      });
    }

    test('undo on a photo that had no edits leaves none and removes the edit file', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      await sync([b]);
      await settle();
      expect(onDisk(b), 0.5);
      select(b);
      docs().undo();
      await settle();
      expect(shown().doc, EditDocument.original(_grid));
      expect(sidecarOf(b).existsSync(), isFalse);
    });

    test('with "keep edit history" on, an existing history continues after the current entry', () async {
      await c.read(preserveHistoryProvider.notifier).set(true);
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      select(b);
      edit(0.1);
      edit(0.2);
      edit(0.3);
      docs().undo();
      select(a);
      await sync([b]);

      select(b);
      expect([for (final e in shown().history) e.doc.develop.exposure], [0, 0.1, 0.2, 0.5]);
      docs().undo();
      expect(inMemory(b), 0.2);
      docs().undo();
      expect(inMemory(b), 0.1);
    });

    test('at most ${DocumentNotifier.maxHistory} entries', () async {
      await c.read(preserveHistoryProvider.notifier).set(true);
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      select(b);
      for (var i = 1; i <= DocumentNotifier.maxHistory; i++) {
        edit(i / 1000);
      }
      select(a);
      await sync([b]);
      await settle();
      select(b);
      expect((shown().history.length, shown().index), (DocumentNotifier.maxHistory, DocumentNotifier.maxHistory - 1));
      docs().undo();
      expect(inMemory(b), DocumentNotifier.maxHistory / 1000);
    });

    test('two syncs are two steps', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      await sync([b], exposure: 0.3);
      await sync([b], exposure: 0.6);
      select(b);
      docs().undo();
      expect(inMemory(b), 0.3);
      docs().undo();
      expect(inMemory(b), 0);
    });

    for (final reloaded in [false, true]) {
      test('the active photo among the targets can still be undone after leaving and coming back${reloaded ? ' (reloaded before)' : ''}', () async {
        final [a, b] = [photo('a.jpg'), photo('b.jpg')];
        putSidecar(a, 1.0);
        await shots().addFiles([a, b]);
        if (reloaded) {
          await c.read(sidecarSyncProvider.notifier).reload(a);
          expect(shown().history, hasLength(2));
        }
        await sync([a, b]);
        expect([shown().doc!.develop.exposure, shown().history.last.labelKeys], [0.5, ['sync']]);

        select(b);
        select(a);
        expect(shown().canUndo, isTrue);
        docs().undo();
        await settle();
        expect([inMemory(a), onDisk(a)], [1.0, 1.0]);
      });
    }

    test('the active photo can be undone even when it was still decoding during the sync', () async {
      final a = photo('a.jpg');
      grids['a.jpg'] = null;
      SourceProbe.debugOverride = (_) async => _grid;
      await shots().addFiles([a]);
      expect(shown().doc, isNull);
      await sync([a]);
      expect(shown().doc!.develop.exposure, 0.5);
      docs().undo();
      expect(shown().doc, EditDocument.original(_grid));
    });

    test('after clearing the history, leaving and coming back shows one entry', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      await sync([b]);
      select(b);
      docs().clearHistory();
      select(a);
      select(b);
      expect((shown().history.length, shown().doc!.develop.exposure), (1, 0.5));
    });
  });

  group('the source is among the targets', () {
    test('a photo the merge leaves unchanged keeps its document and history, and is counted', () async {
      final [a, b] = [photo('a.jpg'), photo('b.jpg')];
      await shots().addFiles([a, b]);
      select(a);
      docs().apply(
        (d) => d.copyWith(
          develop: d.develop.copyWith(exposure: 0.7, contrast: 12),
          geometry: const DocumentGeometry(
            orient: OrientGeometry(quarterTurns: 1, straighten: 1.7, flipH: true),
            crop: CropBox(x: 0.1, y: 0.13, width: 0.7, height: 0.61),
          ),
        ),
      );
      final before = shown();
      final report = await shots().syncToPaths({a, b}, before.doc!, SyncItem.values.toSet());
      expect([report.synced, report.skipped], [2, isEmpty]);
      expect(shown().doc, same(before.doc));
      expect(shots().shotByPath(a)!.document, same(before.doc));
      expect(shown().history, hasLength(before.history.length));
      expect(inMemory(b), 0.7);
    });

    test('in sync mode, later edits of the source still reach the others', () async {
      final [a, b, d] = [photo('a.jpg'), photo('b.jpg'), photo('d.jpg')];
      connect();
      await shots().addFiles([a, b, d]);
      edit(0.5);
      await pumpEventQueue();
      expect([a, b, d].map(inMemory), [0.5, 0.5, 0.5]);
      final report = await shots().syncToPaths({a, b}, shown().doc!, {SyncItem.tone});
      expect(report.synced, 2);
      edit(0.6);
      await settle();
      expect([a, b, d].map(inMemory), [0.6, 0.6, 0.6]);
      expect([a, b, d].map(onDisk), [0.6, 0.6, 0.6]);
    });
  });

  for (final active in [true, false]) {
    test('in sync mode, ${active ? 'the active photo' : 'another photo'} with its own edits that the merge leaves without edits does not join the group when opened, and can be undone', () async {
      final [y, a, b] = [photo('y.jpg'), photo('a.jpg'), photo('b.jpg')];
      putSidecar(y, 0.9);
      connect();
      await shots().addFiles([a, b, y]);
      edit(0.5);
      await pumpEventQueue();
      expect([a, b, y].map(inMemory), [0.5, 0.5, 0.9]);
      if (active) select(y);
      await sync([y], exposure: 0);
      await settle();
      select(a);
      select(y);
      expect(shown().doc?.develop.exposure, 0);
      expect([shots().shotByPath(y)!.hasEdits, sidecarOf(y).existsSync()], [false, false]);
      docs().undo();
      await settle();
      expect([a, b, y].map(inMemory), [0.5, 0.5, 0.9]);
      expect([a, b, y].map(onDisk), [0.5, 0.5, 0.9]);
    });
  }

  group('messages', () {
    String text(SyncReport r, String lang) {
      loadTranslations(lang);
      return r.describe((key, args) => tr(key, args: args), separator: lang == 'zh-CN' ? '、' : ', ');
    }

    final two = ['x/a.jpg', 'x/b.arw'], four = [for (var i = 0; i < 4; i++) 'x/$i.jpg'];
    for (final (name, report, zh, en) in [
      ('all synced', const SyncReport(synced: 3), '已同步到 3 张照片', 'Photos synced: 3'),
      (
        'two skipped, named',
        SyncReport(synced: 2, skipped: two),
        '已同步到 2 张照片。已跳过 a.jpg、b.arw：无法保存其编辑。',
        "Photos synced: 2. Skipped a.jpg, b.arw: their edits can't be saved right now.",
      ),
      (
        'four skipped, counted',
        SyncReport(synced: 2, skipped: four),
        '已同步到 2 张照片。已跳过 4 张照片：无法保存其编辑。',
        "Photos synced: 2. Skipped 4 photos: their edits can't be saved right now.",
      ),
    ]) {
      test(name, () {
        expect(text(report, 'zh-CN'), zh);
        expect(text(report, 'en-US'), en);
      });
    }

    test('different aspect ratios: one line when nothing was skipped, two lines otherwise', () {
      final warn = text(const SyncReport(synced: 3, aspectDiffers: 1), 'zh-CN');
      expect(warn, startsWith('已同步。1 张照片'));
      expect(
        text(SyncReport(synced: 2, skipped: two, aspectDiffers: 1), 'zh-CN'),
        '已同步到 2 张照片。已跳过 a.jpg、b.arw：无法保存其编辑。\n$warn',
      );
    });
  });
}
