// Opening a photo makes it the current file at once, together with its document. Its LUT is read
// meanwhile, and one that is slow to read holds nothing back.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/render/cache/lut_texture_cache.dart';
import 'package:lightkiln/state/providers.dart';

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
    final dir = Directory.systemTemp.createTempSync('lightkiln_active_file_');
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
  void tap(String path) => c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);

  test('a photo whose LUT is still being read is the current file and document at once', () async {
    tap(plain);
    await pumpEventQueue();
    expect(shown(), plain);
    tap(slow);
    expect([shown(), c.read(documentProvider).path], [slow, slow]);
    expect(LutTextureCache.instance.peek(lutName), isNull);
    gate.complete();
    // Nothing renders here: the switch itself reads the LUT.
    while (LutTextureCache.instance.peek(lutName) == null) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect([shown(), c.read(documentProvider).path], [slow, slow]);
  });

  test('tapping several photos in a row ends on the one tapped last', () async {
    for (final path in [slow, plain, slow, plain]) {
      tap(path);
    }
    expect([shown(), c.read(documentProvider).path], [plain, plain]);
    gate.complete();
    await file().set(plain);
    await pumpEventQueue();
    expect([shown(), c.read(documentProvider).path], [plain, plain]);
  });

  test('clearing the active photo while a LUT is loading leaves none active', () async {
    final first = file().set(slow);
    unawaited(file().set(null));
    expect(shown(), isNull);
    gate.complete();
    await first;
    expect(shown(), isNull);
  });

  test('a LUT folder that cannot be listed does not keep the photo from opening', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => throw PlatformException(code: 'unavailable'),
    );
    final opened = file().set(slow);
    expect(shown(), slow);
    await opened;
    expect(shown(), slow);
    expect(LutTextureCache.instance.peek(lutName), isNull);
  });
}
