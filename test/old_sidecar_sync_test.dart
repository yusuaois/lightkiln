// Photos with an edit file of version 2.x (`<photo>.e4pix.json`): import, edit, rate, reset, discard and
// remap. The edits appear as before, every change goes to the new file, and the old one stays as it is.
//
// Real files and the real call path, see sidecar_load_state_test. For reading and writing a single file
// see persistence/old_sidecar_test.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

const _grid = SourceInfo(600, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = await Directory.systemTemp.createTemp('lightkiln_old_sync_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() async {
      await c.read(sidecarSyncProvider.notifier).settle();
      c.dispose();
      SourceProbe.debugOverride = null;
      await dir.delete(recursive: true);
    });
  });

  String photo(String name) {
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    return path;
  }

  File oldOf(String path) => File('$path.e4pix.json');
  File newOf(String path) => File('$path.lightkiln.json');

  /// The file as 2.10.1 wrote it.
  List<int> putOld(String path, {double exposure = 1.0, int rating = 3, String flag = 'pick'}) {
    final params = AdjustmentParams(exposure: exposure).toJson();
    oldOf(path).writeAsStringSync(jsonEncode({'version': 1, 'params': params, 'rating': rating, 'flag': flag}));
    return oldOf(path).readAsBytesSync();
  }

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  SidecarSyncNotifier sync() => c.read(sidecarSyncProvider.notifier);
  TetheredShot shot(String path) => shots().shotByPath(path)!;
  void select(String path) => c.read(selectShotProvider)(shot(path));
  void edit(double exposure) => c
      .read(documentProvider.notifier)
      .apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: exposure)));

  Map<String, dynamic> saved(String path) => jsonDecode(newOf(path).readAsStringSync()) as Map<String, dynamic>;
  Object? savedExposure(String path) => ((saved(path)['document'] as Map)['develop'] as Map)['exposure'];
  List<String> files() => [for (final f in dir.listSync()) p.basename(f.path)]..sort();

  /// Edits, rating and flag of [path] in the list.
  (double?, int, ShotFlag) state(String path) {
    final s = shot(path);
    return (s.document?.develop.exposure, s.rating, s.flag);
  }

  /// Empties the list and imports [path] again, as after a restart.
  Future<void> reimport(String path) async {
    await sync().settle();
    shots().clear();
    await shots().addFiles([path]);
  }

  test('edits, rating and flag appear, and nothing is written until something changes', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    putOld(a);
    putOld(b, exposure: -0.5, rating: 1, flag: 'reject');
    final before = files();
    await shots().addFiles([a, b]);
    expect([state(a), state(b)], [(1.0, 3, ShotFlag.pick), (-0.5, 1, ShotFlag.reject)]);
    select(b);
    select(a);
    expect(await sync().flushAll(), isTrue, reason: 'nothing is unsaved');
    expect(files(), before);
  });

  test('an edit and a rating go to the new file, which is read from then on', () async {
    final a = photo('a.jpg');
    final original = putOld(a);
    await shots().addFiles([a]);
    edit(0.5);
    await sync().settle();
    expect((savedExposure(a), saved(a)['rating'], saved(a)['flag']), (0.5, 3, 'pick'));
    shots().updateRating(a, 5);
    await sync().settle();
    expect(saved(a)['rating'], 5);

    await reimport(a);
    expect(state(a), (0.5, 5, ShotFlag.pick));
    expect(oldOf(a).readAsBytesSync(), original);
    expect(files(), ['a.jpg', 'a.jpg.e4pix.json', 'a.jpg.lightkiln.json']);
  });

  test('everything back to the defaults: the old edits do not come back', () async {
    final a = photo('a.jpg');
    final original = putOld(a);
    await shots().addFiles([a]);
    edit(0);
    shots()
      ..updateRating(a, 0)
      ..updateFlag(a, ShotFlag.none);
    await sync().settle();
    expect(shot(a).hasEdits, isFalse);

    await reimport(a);
    expect((shot(a).hasEdits, shot(a).rating, shot(a).flag), (false, 0, ShotFlag.none));
    expect(sync().statusOf(a), isA<SidecarLoaded>());
    expect(oldOf(a).readAsBytesSync(), original);
  });

  test('a damaged old file: discarding renames it, and the photo can be edited and saved again', () async {
    final a = photo('a.jpg');
    oldOf(a).writeAsStringSync('{"version": 1, "params": ');
    await shots().addFiles([a]);
    expect((sync().statusOf(a) as SidecarLoadFailed).canDiscard, isTrue);
    shots().updateRating(a, 2);
    await sync().settle();
    expect(files(), ['a.jpg', 'a.jpg.e4pix.json'], reason: 'nothing is written before');

    await sync().discardCorrupt(a);
    await sync().settle();
    expect(oldOf(a).existsSync(), isFalse);
    expect(files().where((f) => f.startsWith('a.jpg.e4pix.json.corrupt-')), hasLength(1));
    expect(saved(a)['rating'], 2);
  });

  test('another recorded size: remapped into the new file, without a backup', () async {
    final a = photo('a.jpg');
    oldOf(a).writeAsBytesSync(
      SidecarV2Io.encodeEmbeddedBytes(
        SidecarV2(document: const EditDocument(source: SourceInfo(602, 400), develop: DevelopParams(exposure: 1))),
      ),
    );
    final original = oldOf(a).readAsBytesSync();
    await shots().addFiles([a]);
    expect((sync().statusOf(a) as SidecarLoaded).sourceMismatch, isTrue);
    expect(await sync().remapToSource(a, _grid), isNotNull);
    expect(((saved(a)['source'] as Map)['w'], savedExposure(a)), (600, 1));
    expect(oldOf(a).readAsBytesSync(), original);
    expect(files(), ['a.jpg', 'a.jpg.e4pix.json', 'a.jpg.lightkiln.json']);

    edit(0.5);
    await sync().settle();
    expect(savedExposure(a), 0.5);
  });

  test('imported with "Auto-save edits" off: read once it is turned on, and not mixed with new edits', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    putOld(a);
    final original = putOld(b);
    await c.read(sidecarEnabledProvider.notifier).set(false);
    await shots().addFiles([a, b]);
    expect(state(a), (null, 0, ShotFlag.none));
    shots().updateRating(b, 1);

    await c.read(sidecarEnabledProvider.notifier).set(true);
    await sync().settle();
    expect(state(a), (1.0, 3, ShotFlag.pick));
    expect((sync().statusOf(b) as SidecarConflict).kind, SidecarConflictKind.editedWhileOff);
    expect(oldOf(b).readAsBytesSync(), original);
    expect(newOf(b).existsSync(), isFalse);
  });
}
