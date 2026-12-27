// Opening a photo whose LUT is not read yet: the previous picture goes at once, the preview stays
// empty until the LUT is there, and the first picture already has it.
//
// The photo list, documents, viewport, executor, shaders and LUT cache are real. The test provides
// the decoded images and decides when the LUT folder can be read.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/render_helpers.dart';
import 'helpers/temp_dir.dart';
import 'helpers/test_lut.dart';

const _w = 96, _h = 64;
const _grid = SourceInfo(_w, _h);

class _Image extends ImageNotifier {
  @override
  Future<DecodedImageState?> build() async => null;

  void show(String path, ui.Image image) => state = AsyncData(
    DecodedImageState(
      path: path,
      uiImage: image,
      width: image.width,
      height: image.height,
      bitsPerChannel: 8,
      decodeTime: Duration.zero,
      convertTime: Duration.zero,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ShaderRegistry shaders;
  late ui.Image reddish;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    final px = Uint8List(_w * _h * 4);
    for (var i = 0; i < px.length; i += 4) {
      px.setRange(i, i + 4, const [200, 100, 50, 255]);
    }
    reddish = await sourceImageOf(px, _w, _h);
  });

  tearDownAll(() => reddish.dispose());

  test('the preview of a photo whose LUT is still being read is empty, then shows it with the LUT', () async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    // Swaps red and blue, so a picture with it is bluish and one without it reddish.
    final lut = await TestLut.create();
    final support = (await getApplicationSupportDirectory()).path;
    final gate = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async {
        await gate.future;
        return support;
      },
    );
    final dir = Directory.systemTemp.createTempSync('lightkiln_switch_lut_');
    addTearDown(() => deleteTempDir(dir));
    final c = ProviderContainer(
      overrides: [
        shaderRegistryProvider.overrideWith((ref) => shaders),
        imageNotifierProvider.overrideWith(_Image.new),
      ],
    );
    addTearDown(c.dispose);
    c.listen(documentProvider, (_, _) {});
    await c.read(shaderRegistryProvider.future);
    await c.read(imageNotifierProvider.future);
    final plain = p.join(dir.path, 'plain.jpg'), filmed = p.join(dir.path, 'filmed.jpg');
    for (final path in [plain, filmed]) {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
    }
    final shots = c.read(shotsNotifierProvider.notifier);
    await shots.addFiles([plain, filmed]);
    shots.commitDocument(filmed, EditDocument(source: _grid, develop: DevelopParams(lutNameA: lut.name)));

    final viewport = c.read(viewportRenderProvider.notifier);
    ui.Image? base() => c.read(viewportRenderProvider).base;
    Future<void> until(bool Function() done, String what) async {
      final watch = Stopwatch()..start();
      while (!done()) {
        if (watch.elapsed > const Duration(seconds: 20)) fail('waited too long for $what');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    void tap(String path) => c.read(selectShotProvider)(shots.shotByPath(path)!);
    void decoded(String path) => (c.read(imageNotifierProvider.notifier) as _Image).show(path, reddish);

    tap(plain);
    decoded(plain);
    c.read(previewEdgesProvider.notifier).set((idle: 2400, dragging: 800, matchScreen: false));
    c.read(hiResDisplaySizeProvider.notifier).set(const ui.Size(_w * 1.0, _h * 1.0));
    c.read(hiResViewportSizeProvider.notifier).set(const ui.Size(_w * 1.0, _h * 1.0));
    viewport.attachBase();
    addTearDown(viewport.detachBase);
    await until(() => base() != null, 'the picture of the first photo');

    // Every picture the preview shows from here on.
    final shown = <ui.Image>[];
    addTearDown(() {
      for (final image in shown) {
        image.dispose();
      }
    });
    c.listen(viewportRenderProvider.select((s) => s.base), (_, image) {
      if (image != null) shown.add(image.clone());
    });

    tap(filmed);
    expect(base(), isNull, reason: 'the previous photo must not stay while the LUT is read');
    decoded(filmed);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(shown, isEmpty, reason: 'nothing can be shown before the LUT is read');
    expect(lut.loaded, isFalse);

    gate.complete();
    await until(() => base() != null, 'the picture with the LUT');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(shown, isNotEmpty);
    for (final image in shown) {
      final px = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final center = ((image.height ~/ 2) * image.width + image.width ~/ 2) * 4;
      expect(px.getUint8(center + 2), greaterThan(px.getUint8(center) + 40), reason: 'every picture shown has the LUT');
    }
  });
}
