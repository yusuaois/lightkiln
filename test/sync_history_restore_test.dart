// Syncing settings and history restore: its snapshot belongs to the source photo and does not go
// along. It is included only when its snapshot works in the target, which means that the target is
// the same photo. Other local adjustments and other synced items are unaffected, and no item in
// another photo points to a snapshot that does not exist.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/sync_options.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

const _grid = SourceInfo(800, 600);
const _a = NodeId('h_a'), _u = NodeId('h_u');

LocalAdjustment _restore(String id, NodeId snapshot) => LocalAdjustment(
  id: NodeId(id),
  components: [BrushComponent(id: NodeId('c_$id'))],
  effect: HistoryRestoreEffect(snapshot),
);

LocalAdjustment _params(String id) => LocalAdjustment(
  id: NodeId(id),
  components: [BrushComponent(id: NodeId('c_$id'))],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

HistorySnapshot _snap() => HistorySnapshot(label: 'exposure', at: DateTime.utc(2026), fromRevision: 1);

EditDocument _source(SourceInfo grid) => EditDocument(
  source: grid,
  develop: const DevelopParams(exposure: 0.5),
  locals: [_params('l_1'), _restore('l_2', _a), _restore('l_u', _u), _params('l_3')],
  snapshots: {_a: _snap(), _u: UnknownSnapshot(RawJson(const {'v': 9}))},
);

List<String> _ids(EditDocument d) => [for (final l in d.locals) l.id.value];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('mergeDocument', () {
    for (final (name, grid) in [('same grid', _grid), ('different grid', const SourceInfo(1600, 1200))]) {
      test('another photo ($name): history restore is left out, other local adjustments are included in the same order, and no snapshot is written', () {
        final target = EditDocument(source: grid, locals: [_params('l_old')]);
        final out = mergeDocument(target, _source(_grid), {SyncItem.locals});
        expect(_ids(out), ['l_1', 'l_3']);
        expect(out.snapshots, isEmpty);
        expect(out.develop, target.develop);
      });
    }

    test('included only when its snapshot works in the target: on the same photo working ones stay and unreadable ones are left out', () {
      final src = _source(_grid);
      final out = mergeDocument(src, src, {SyncItem.locals});
      expect(_ids(out), ['l_1', 'l_2', 'l_3']);
      expect(out.snapshots, src.snapshots);
    });

    test('local adjustments not selected: those of the target are unchanged, including its own history restore', () {
      final target = EditDocument(source: _grid, locals: [_restore('l_t', _a)], snapshots: {_a: _snap()});
      final out = mergeDocument(target, _source(_grid), {SyncItem.tone});
      expect(_ids(out), ['l_t']);
      expect(out.snapshots.keys, [_a]);
      expect(out.develop.exposure, 0.5);
    });
  });

  test('syncing to selected photos: the current photo keeps its item when it is among the targets, another one does not get it', () async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    final dir = Directory.systemTemp.createTempSync('lightkiln_sync_restore_');
    final c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
      ],
    );
    addTearDown(() {
      SourceProbe.debugOverride = null;
      c.dispose();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
    c.listen(documentProvider, (_, _) {});
    final paths = [
      for (final n in ['a.jpg', 'b.jpg']) p.join(dir.path, n),
    ];
    for (final path in paths) {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
    }
    final shots = c.read(shotsNotifierProvider.notifier);
    await shots.addFiles(paths);
    final active = c.read(activeShotPathProvider)!;
    final other = paths.firstWhere((e) => e != active);
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(locals: [_params('l_1'), _restore('l_2', _a)], snapshots: {_a: _snap()}),
    );

    await shots.syncToPaths(paths.toSet(), c.read(documentProvider).doc!, {SyncItem.locals});
    expect(_ids(c.read(documentProvider).doc!), ['l_1', 'l_2']);
    expect(c.read(documentProvider).doc!.snapshots.keys, [_a]);
    final synced = c.read(shotsNotifierProvider).firstWhere((s) => s.path == other).document!;
    expect(_ids(synced), ['l_1']);
    expect(synced.snapshots, isEmpty);
  });
}
