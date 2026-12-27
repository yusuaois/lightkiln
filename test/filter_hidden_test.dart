// With a filter on, only visible photos are touched: the selection keeps no hidden ones, a hidden
// active photo is left for a nearby one except on a reload, and an import selects a visible one.
// The photo list, filter and selection are real, the photos have fake content.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

const _grid = SourceInfo(600, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;

  Future<void> build({ImportMode mode = ImportMode.all}) async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = await Directory.systemTemp.createTemp('lightkiln_filter_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        importModeProvider.overrideWithBuild((_, _) => mode),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.listen(filteredShotsProvider, (_, _) {});
    addTearDown(() async {
      SourceProbe.debugOverride = null;
      await pumpEventQueue();
      c.dispose();
      await dir.delete(recursive: true);
    });
  }

  ShotsNotifier shots() => c.read(shotsNotifierProvider.notifier);
  ShotFilterNotifier filter() => c.read(shotFilterProvider.notifier);
  String path(String name) => p.join(dir.path, name);
  String photo(String name) {
    File(path(name)).writeAsBytesSync([0, 1, 2, 3]);
    return path(name);
  }

  String active() => p.basename(c.read(activeShotPathProvider)!);
  void select(String name) => c.read(selectShotProvider)(shots().shotByPath(path(name))!);
  List<String> selected() =>
      c.read(exportSelectionNotifierProvider).selectedPaths.map(p.basename).toList()..sort();
  void pick(List<String> names) {
    for (final n in names) {
      shots().updateFlag(path(n), ShotFlag.pick);
    }
  }

  /// The list has a–e with a active, those in [picked] are flagged as picks, and the filter shows
  /// picks only.
  Future<void> start(List<String> picked, {ImportMode mode = ImportMode.all}) async {
    await build(mode: mode);
    await shots().addFiles([for (final n in ['a', 'b', 'c', 'd', 'e']) photo('$n.jpg')]);
    pick(picked);
    select(picked.first);
    filter().setFlag(FlagFilter.pickOnly);
  }

  void selectAll() => c
      .read(exportSelectionNotifierProvider.notifier)
      .selectAll([for (final s in c.read(shotsNotifierProvider)) s.path]);

  group('the selection keeps no hidden photos', () {
    test('changing the filter', () async {
      await start(['a.jpg', 'c.jpg']);
      filter().reset();
      selectAll();
      filter().setFlag(FlagFilter.pickOnly);
      expect(selected(), ['a.jpg', 'c.jpg']);
    });

    test('a selected photo that no longer matches', () async {
      await start(['a.jpg', 'b.jpg', 'c.jpg']);
      c.read(exportSelectionNotifierProvider.notifier).selectAll([path('a.jpg'), path('b.jpg')]);
      shots().updateFlag(path('b.jpg'), ShotFlag.none);
      expect(selected(), ['a.jpg']);
      expect(active(), 'a.jpg');
    });

    test('a JPG hidden by its RAW with "RAW first"', () async {
      await start(['a.jpg', 'b.jpg'], mode: ImportMode.rawPriority);
      c.read(exportSelectionNotifierProvider.notifier).selectAll([path('a.jpg'), path('b.jpg')]);
      await shots().onNewShot(File(photo('b.nef')));
      expect(selected(), ['a.jpg']);
    });
  });

  group('the active photo becomes hidden', () {
    test('changing its flag or rating moves to the next visible photo, or to the previous one when there is none after it', () async {
      await start(['a.jpg', 'b.jpg', 'd.jpg']);
      select('b.jpg');
      shots().updateFlag(path('b.jpg'), ShotFlag.none);
      expect(active(), 'd.jpg');
      filter().setMinRating(0);
      shots().updateRating(path('a.jpg'), 3);
      shots().updateRating(path('d.jpg'), 3);
      filter().setMinRating(3);
      shots().updateRating(path('d.jpg'), 1);
      expect(active(), 'a.jpg');
    });

    test('changing the filter while the active photo is already hidden also moves when the new filter shows something', () async {
      await start(['a.jpg']);
      shots().updateFlag(path('a.jpg'), ShotFlag.reject);
      expect(active(), 'a.jpg', reason: 'no change when nothing is visible');
      shots().updateRating(path('c.jpg'), 5);
      filter().setFlag(FlagFilter.rejectHidden);
      expect(active(), 'b.jpg');
      filter().setMinRating(5);
      expect(active(), 'c.jpg');
    });

    test('a reload stays on the photo on screen', () async {
      await start(['a.jpg', 'b.jpg']);
      shots().applySidecar(path('a.jpg'), null, 0, ShotFlag.none);
      expect(active(), 'a.jpg');
    });

    test('rating or flagging a photo that was already hidden stays on it', () async {
      await start(['a.jpg', 'b.jpg']);
      shots().applySidecar(path('a.jpg'), null, 0, ShotFlag.none);
      shots().updateRating(path('a.jpg'), 4);
      expect(active(), 'a.jpg');
    });
  });

  group('import', () {
    test('when no new photo matches, the filter is cleared and the first new one selected', () async {
      await start(['a.jpg']);
      await shots().addFiles([photo('f.jpg'), photo('g.jpg')]);
      expect(active(), 'f.jpg');
      expect(c.read(shotFilterProvider).flag, FlagFilter.all);
    });

    test('with new and existing photos mixed, one of the new ones is selected even if an existing one is visible', () async {
      await start(['a.jpg', 'b.jpg']);
      await shots().addFiles([path('b.jpg'), photo('f.jpg')]);
      expect(active(), 'f.jpg');
      expect(c.read(shotFilterProvider).flag, FlagFilter.all);
    });

    test('when all are already listed, the first visible one is selected and the filter stays; it is cleared only if none is visible', () async {
      await start(['a.jpg', 'd.jpg']);
      await shots().addFiles([path('b.jpg'), path('d.jpg')]);
      expect(active(), 'd.jpg');
      expect(c.read(shotFilterProvider).flag, FlagFilter.pickOnly);
      await shots().addFiles([path('c.jpg'), path('b.jpg')]);
      expect(active(), 'c.jpg');
      expect(c.read(shotFilterProvider).flag, FlagFilter.all);
    });
  });
}
