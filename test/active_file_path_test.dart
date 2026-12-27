// Opening several photos in quick succession ends on the last one. A photo's LUT is read before the
// switch, and one that is slow to read must not replace a photo opened later.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/render/cache/lut_texture_cache.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/temp_dir.dart';
import 'helpers/test_lut.dart';

const _grid = SourceInfo(800, 600);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer c;
  late Completer<void> gate;
  late String slow, plain, lutName;

  /// [slow] uses a LUT that can be read only after [gate] opens. [plain] uses none.
  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    final lut = await TestLut.create();
    lutName = lut.name;
    final support = (await getApplicationSupportDirectory()).path;
    gate = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async {
        await gate.future;
        return support;
      },
    );
    final dir = Directory.systemTemp.createTempSync('e4pix_active_file_');
    addTearDown(() => deleteTempDir(dir));
    c = ProviderContainer();
    addTearDown(c.dispose);
    slow = p.join(dir.path, 'slow.jpg');
    plain = p.join(dir.path, 'plain.jpg');
    for (final path in [slow, plain]) {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
    }
    final shots = c.read(shotsNotifierProvider.notifier);
    await shots.addFiles([slow, plain]);
    shots.commitDocument(
      slow,
      EditDocument(source: _grid, develop: DevelopParams(lutNameA: lut.name)),
    );
    await pumpEventQueue();
  });

  String? shown() => c.read(activeFilePathProvider);
  ActiveFilePathNotifier file() => c.read(activeFilePathProvider.notifier);

  test("tapping the second photo while the first one's LUT is loading ends on the second", () async {
    final first = file().set(slow), second = file().set(plain);
    await second;
    expect(shown(), plain);
    gate.complete();
    await first;
    expect(shown(), plain);
  });

  test('clearing the active photo while a LUT is loading leaves none active', () async {
    await file().set(plain);
    final first = file().set(slow);
    unawaited(file().set(null));
    expect(shown(), isNull);
    gate.complete();
    await first;
    expect(shown(), isNull);
  });

  test('tapping away and back ends on the photo tapped last', () async {
    final requests = [file().set(slow), file().set(plain), file().set(slow)];
    await requests[1];
    gate.complete();
    await Future.wait(requests);
    expect(shown(), slow);
  });

  test('tapping two photos in a row in the strip leaves the image and the document on the same photo', () async {
    final shots = c.read(shotsNotifierProvider.notifier);
    c.read(selectShotProvider)(shots.shotByPath(slow)!);
    c.read(selectShotProvider)(shots.shotByPath(plain)!);
    gate.complete();
    // The switch to the first photo can finish only once its LUT has been read.
    while (LutTextureCache.instance.peek(lutName) == null) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await pumpEventQueue();
    expect(shown(), plain);
    expect(c.read(documentProvider).path, plain);
  });
}
