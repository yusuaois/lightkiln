// With a filter on, only visible photos are touched: the selection keeps no hidden ones, a hidden
// active photo is left for a nearby one except on a reload, and an import selects a visible one.
// The photo list, filter and selection are real, the photos have fake content.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

const _grid = SourceInfo(600, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;

  Future<void> build({ImportMode mode = ImportMode.all}) async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = await Directory.systemTemp.createTemp('e4pix_filter_');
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

  group('多选里不留看不见的', () {
    test('改筛选条件', () async {
      await start(['a.jpg', 'c.jpg']);
      filter().reset();
      selectAll();
      filter().setFlag(FlagFilter.pickOnly);
      expect(selected(), ['a.jpg', 'c.jpg']);
    });

    test('选中的一张改得不合条件', () async {
      await start(['a.jpg', 'b.jpg', 'c.jpg']);
      c.read(exportSelectionNotifierProvider.notifier).selectAll([path('a.jpg'), path('b.jpg')]);
      shots().updateFlag(path('b.jpg'), ShotFlag.none);
      expect(selected(), ['a.jpg']);
      expect(active(), 'a.jpg');
    });

    test('「RAW 优先」里被 RAW 顶掉的 JPG', () async {
      await start(['a.jpg', 'b.jpg'], mode: ImportMode.rawPriority);
      c.read(exportSelectionNotifierProvider.notifier).selectAll([path('a.jpg'), path('b.jpg')]);
      await shots().onNewShot(File(photo('b.nef')));
      expect(selected(), ['a.jpg']);
    });
  });

  group('当前这张看不见了', () {
    test('改旗标、改星级：换到后面一张看得见的，后面没有就往前', () async {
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

    test('改筛选条件：当前这张本来就看不见，新的条件里有看得见的，也换', () async {
      await start(['a.jpg']);
      shots().updateFlag(path('a.jpg'), ShotFlag.reject);
      expect(active(), 'a.jpg', reason: '一张都看不见时不换');
      shots().updateRating(path('c.jpg'), 5);
      filter().setFlag(FlagFilter.rejectHidden);
      expect(active(), 'b.jpg');
      filter().setMinRating(5);
      expect(active(), 'c.jpg');
    });

    test('重新读取：不换，画面上还是它', () async {
      await start(['a.jpg', 'b.jpg']);
      shots().applySidecar(path('a.jpg'), null, 0, ShotFlag.none);
      expect(active(), 'a.jpg');
    });

    test('本来就看不见的一张上打星、写旗标：不换', () async {
      await start(['a.jpg', 'b.jpg']);
      shots().applySidecar(path('a.jpg'), null, 0, ShotFlag.none);
      shots().updateRating(path('a.jpg'), 4);
      expect(active(), 'a.jpg');
    });
  });

  group('导入', () {
    test('新加的都不合筛选：筛选清掉，选新加的第一张', () async {
      await start(['a.jpg']);
      await shots().addFiles([photo('f.jpg'), photo('g.jpg')]);
      expect(active(), 'f.jpg');
      expect(c.read(shotFilterProvider).flag, FlagFilter.all);
    });

    test('新旧混着给：在新加的里面挑，不因为旧的看得见就选旧的', () async {
      await start(['a.jpg', 'b.jpg']);
      await shots().addFiles([path('b.jpg'), photo('f.jpg')]);
      expect(active(), 'f.jpg');
      expect(c.read(shotFilterProvider).flag, FlagFilter.all);
    });

    test('给的都已经在列表里：选里面第一张看得见的，筛选不变；一张都看不见才清掉', () async {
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
