// Opens a damaged edit file, edits the photo and switches away. The original bytes must survive, in
// place or in a backup, and whatever could be read must stay as it was apart from the edited value.
// Other photos in the folder open normally.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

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
    dir = await Directory.systemTemp.createTemp('lightkiln_damaged_sidecar_');
  });
  tearDown(() async {
    SourceProbe.debugOverride = null;
    await deleteTempDir(dir);
  });

  /// Opens [bytes] as an edit file, changes exposure and rating, and switches to another photo.
  /// Returns what went wrong, or null.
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
          return 'the other photo did not open normally: ${sync.statusOf(other)}';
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
      if (!loaded) return 'the original bytes are gone, status ${sync.statusOf(path)}';
      final json = jsonDecode(File(SidecarService.sidecarPath(path)).readAsStringSync()) as Map<String, Object?>;
      final saved = SidecarV2Codec.decode(json, pixels: AssetStore.loadEmbedded(json['assets']));
      final document = shown.document!;
      final edited = document.copyWith(develop: document.develop.copyWith(exposure: 0.77));
      final same = saved.document.sameContent(edited) && saved.rating == 4 && saved.flag == shown.flag;
      return same ? null : 'what was saved differs from the edit';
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
      if (what != null) wrong.add('file $i: $what');
      if (File(p.join(dir.path, '$i', 'b.jpg.e4pix.json')).existsSync()) readable++;
    }
    expect(wrong, isEmpty);
    expect(readable, greaterThan(0));
  }

  test('current format', () => check({utf8.encode(jsonEncode(SidecarV2Codec.encodeEmbedded(sampleFile()))): kSampleSource}));

  test('old format', () => check({for (final name in v1FixtureNames()) v1FixtureBytes(name): kFixtureSource}));
}
