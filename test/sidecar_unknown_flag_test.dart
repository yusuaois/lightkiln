// A flag with an unknown value, added by a later version: the edits are still read, the value is
// written back verbatim, and only a flag set by the user replaces it.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/sync_options.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

const _grid = SourceInfo(600, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;
  late String path;
  late File sidecar;

  EditDocument exposed(EditDocument d, double v) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_unknown_flag_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      c.dispose();
      SourceProbe.debugOverride = null;
      dir.deleteSync(recursive: true);
    });

    path = (File(p.join(dir.path, 'a.jpg'))..writeAsBytesSync([0, 1, 2, 3])).path;
    sidecar = File(SidecarService.sidecarPath(path));
    final json = SidecarV2Codec.encodeEmbedded(SidecarV2(document: exposed(EditDocument.original(_grid), 0.5)));
    sidecar.writeAsStringSync(jsonEncode({...json, 'flag': 'green'}));
    await c.read(shotsNotifierProvider.notifier).addFiles([path]);
  });

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  Future<Map> saved() async {
    await c.read(sidecarSyncProvider.notifier).settle();
    return jsonDecode(sidecar.readAsStringSync()) as Map;
  }

  test('readable with all edits; the value survives a new rating and a batch sync', () async {
    final shot = shots().shotByPath(path)!;
    expect((shot.document?.develop.exposure, shot.flag), (0.5, ShotFlag.none));
    shots().updateRating(path, 4);
    var file = await saved();
    expect((file['rating'], file['flag']), (4, 'green'));

    await shots().syncToPaths({path}, exposed(EditDocument.original(_grid), 0.8), SyncItem.values.toSet());
    file = await saved();
    expect((((file['document'] as Map)['develop'] as Map)['exposure'], file['flag']), (0.8, 'green'));
  });

  test('reset all: the file stays, and so does the value', () async {
    c.read(documentProvider.notifier).apply((d) => EditDocument.original(d.source));
    expect((await saved())['flag'], 'green');
  });

  test('still there after a failed write and a successful one', () async {
    final bytes = sidecar.readAsBytesSync();
    sidecar.deleteSync();
    final blocked = Directory(sidecar.path)..createSync();
    c.read(documentProvider.notifier).apply((d) => exposed(d, 0.7));
    final sync = c.read(sidecarSyncProvider.notifier);
    expect(await sync.flushAll(), isFalse);
    blocked.deleteSync();
    sidecar.writeAsBytesSync(bytes);
    expect(await sync.flushAll(), isTrue);
    final file = await saved();
    expect((((file['document'] as Map)['develop'] as Map)['exposure'], file['flag']), (0.7, 'green'));
  });

  test('still there after remapping to the new size', () async {
    const other = SourceInfo(300, 200);
    final b = (File(p.join(dir.path, 'b.jpg'))..writeAsBytesSync([0, 1, 2, 3])).path;
    final json = SidecarV2Codec.encodeEmbedded(SidecarV2(document: exposed(EditDocument.original(other), 0.5)));
    final file = File(SidecarService.sidecarPath(b))..writeAsStringSync(jsonEncode({...json, 'flag': 'green'}));
    await shots().addFiles([b]);
    expect(await c.read(sidecarSyncProvider.notifier).remapToSource(b, _grid), isNotNull);
    expect((jsonDecode(file.readAsStringSync()) as Map)['flag'], 'green');
  });

  test('a flag set by the user replaces it, and removing that one leaves no flag', () async {
    shots().updateFlag(path, ShotFlag.pick);
    expect((await saved())['flag'], 'pick');
    shots().updateFlag(path, ShotFlag.none);
    expect((await saved())['flag'], 'none');
  });
}
