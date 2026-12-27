// 改坏的编辑文件走一遍打开、修改、切走：原来的字节还在（没有动，或者有一份备份）；读得出来的，改过的那一项之外都和
// 打开时一样。同一个文件夹里别的照片照常打开
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/damage.dart';
import 'helpers/document_samples.dart';
import 'helpers/sidecar_v2_helpers.dart';
import 'helpers/temp_dir.dart';

const _cases = int.fromEnvironment('DAMAGED_SIDECARS', defaultValue: 40);
const _seed = int.fromEnvironment('DAMAGED_SIDECAR_SEED', defaultValue: 1);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('e4pix_damaged_sidecar_');
  });
  tearDown(() async {
    SourceProbe.debugOverride = null;
    await deleteTempDir(dir);
  });

  /// 打开 [bytes] 这份编辑文件，改曝光和星级，切到别的照片。回哪里不对，没有就是 null
  Future<String?> open(Uint8List bytes, SourceInfo grid, int i) async {
    final folder = await Directory(p.join(dir.path, '$i')).create();
    String photo(String name, List<int> sidecar) {
      final path = p.join(folder.path, name);
      File(path).writeAsBytesSync(const [0, 1, 2, 3]);
      File(SidecarService.sidecarPath(path)).writeAsBytesSync(sidecar);
      return path;
    }

    final good = utf8.encode(
      jsonEncode(
        SidecarV2Codec.encodeEmbedded(
          SidecarV2(
            document: EditDocument(source: grid, develop: const DevelopParams(exposure: 0.5)),
            rating: 2,
          ),
        ),
      ),
    );
    final others = [photo('a.jpg', good), photo('c.jpg', good)];
    final path = photo('b.jpg', bytes);

    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => grid;
    final c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : grid),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    try {
      final shots = c.read(shotsNotifierProvider.notifier), sync = c.read(sidecarSyncProvider.notifier);
      await shots.addFiles([others.first, path, others.last]);
      for (final other in others) {
        final shot = shots.shotByPath(other)!;
        if (sync.statusOf(other) is! SidecarLoaded || shot.document?.develop.exposure != 0.5 || shot.rating != 2) {
          return '别的照片没有照常打开：${sync.statusOf(other)}';
        }
      }
      final shown = shots.shotByPath(path)!;
      final loaded = sync.statusOf(path) is SidecarLoaded;
      c.read(selectShotProvider)(shown);
      c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.77)));
      shots.updateRating(path, 4);
      c.read(selectShotProvider)(shots.shotByPath(others.first)!);
      await sync.settle();

      for (final f in folder.listSync().whereType<File>()) {
        if (p.basename(f.path).startsWith('b.') && listEquals(f.readAsBytesSync(), bytes)) return null;
      }
      if (!loaded) return '原来的字节没有了，状态是 ${sync.statusOf(path)}';
      final json = jsonDecode(File(SidecarService.sidecarPath(path)).readAsStringSync()) as Map<String, Object?>;
      final saved = SidecarV2Codec.decode(json, pixels: AssetStore.loadEmbedded(json['assets']));
      final document = shown.document!;
      final edited = document.copyWith(develop: document.develop.copyWith(exposure: 0.77));
      final same = saved.document.sameContent(edited) && saved.rating == 4 && saved.flag == shown.flag;
      return same ? null : '存下来的和改的不一样';
    } finally {
      c.dispose();
    }
  }

  Future<void> check(Map<Uint8List, SourceInfo> files) async {
    final random = math.Random(_seed);
    final all = files.keys.toList(), wrong = <String>[];
    var readable = 0;
    for (var i = 0; i < _cases; i++) {
      final file = all[i % all.length];
      final bytes = random.nextBool() ? damaged(random, file) : utf8.encode(damagedText(random, utf8.decode(file)));
      final what = await open(bytes, files[file]!, i);
      if (what != null) wrong.add('第 $i 个：$what');
      if (File(p.join(dir.path, '$i', 'b.jpg.e4pix.json')).existsSync()) readable++;
    }
    expect(wrong, isEmpty);
    expect(readable, greaterThan(0));
  }

  test('现在的格式', () => check({utf8.encode(jsonEncode(SidecarV2Codec.encodeEmbedded(sampleFile()))): kSampleSource}));

  test('旧的格式', () => check({for (final name in v1FixtureNames()) v1FixtureBytes(name): kFixtureSource}));
}
