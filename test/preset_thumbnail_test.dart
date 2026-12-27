// Preset thumbnails look like the applied preset. They include its curves (those of LUTs do not)
// and the exposure and white balance that the photo keeps. A batch is drawn one after another, and
// after a photo change the rest of the old batch is dropped. When the adjustments of the photo have
// changed, they are redrawn after the release.
//
// Follows the real path: ThumbnailRenderer draws with the real shaders.
// `DocRenderExecutor.debugStepDelay` makes each one take longer, and the number drawn at the same
// time is counted.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/rgb_curves.dart';
import 'package:e4pix/core/models/tone_curve.dart';
import 'package:e4pix/core/models/v1_document_interop.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/thumbnail_renderer.dart';
import 'package:e4pix/services/export/xmp_import.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/preset/preset_section.dart';

import 'helpers/m2_helpers.dart';
import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';
import 'helpers/wide_samples.dart';

/// The open photo, replaced by the test.
class _Photo extends ImageNotifier {
  _Photo(this.first);
  final DecodedImageState first;

  @override
  Future<DecodedImageState?> build() async => first;

  void show(DecodedImageState next) => state = AsyncData(next);
}

/// Document of the open photo ([path]), replaced by the test. [dragging]: the pointer is still
/// down.
class _Doc extends DocumentNotifier {
  @override
  DocumentState build() => const DocumentState();

  void show(AdjustmentParams global, {String path = 'a.jpg', bool dragging = false}) => state = DocumentState(
    path: path,
    doc: const EditDocument(source: SourceInfo(_w, _h)).withV1Global(global),
    inTransaction: dragging,
  );
}

/// Only records what the preset page asked for.
class _Asked extends ThumbnailRenderer {
  final asked = <String, AdjustmentParams Function(AdjustmentParams)>{};

  @override
  ThumbnailRenderState build() => const ThumbnailRenderState();

  @override
  void request(String id, AdjustmentParams Function(AdjustmentParams current) apply) => asked[id] = apply;
}

class _Presets extends PresetNotifier {
  @override
  Future<List<Preset>> build() async => const [_plain, _fixed];
}

const _w = 48, _h = 32;

DecodedImageState _decoded(String path, ui.Image image) => DecodedImageState(
  path: path,
  uiImage: image,
  width: _w,
  height: _h,
  bitsPerChannel: 8,
  decodeTime: Duration.zero,
  convertTime: Duration.zero,
);

Future<DecodedImageState> _photo(String path, int gray) async {
  final px = Uint8List(_w * _h * 4);
  for (var i = 0; i < px.length; i += 4) {
    px[i] = px[i + 1] = px[i + 2] = gray;
    px[i + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, _w, _h, ui.PixelFormat.rgba8888, done.complete);
  final image = await done.future;
  addTearDown(image.dispose);
  return _decoded(path, image);
}

/// A preset without any corrections, and one that sets exposure and white balance (all 0).
const _plain = Preset(id: 'plain', name: 'plain', params: AdjustmentParams.neutral);
const _fixed = Preset(
  id: 'fixed',
  name: 'fixed',
  params: AdjustmentParams.neutral,
  corrections: {PhotoCorrection.exposure, PhotoCorrection.whiteBalance},
);

/// A preset with only a curve that lifts black to 40.
final _lifted = AdjustmentParams.neutral.copyWith(
  curves: const RgbCurves(master: ToneCurve([Offset2(0, 40 / 255), Offset2(1, 1)])),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  late ProviderContainer c;
  late _Photo photo;
  late _Doc document;
  late ThumbnailRenderer renderer;

  /// The thumbnails drawn (replaced by a new one), in order.
  late List<String> drawn;

  setUpAll(() async => shaders = await loadShaderRegistry());
  setUp(() => SharedPreferences.setMockInitialValues({'sidecar_enabled': false}));
  tearDown(() => DocRenderExecutor.debugStepDelay = null);

  Future<void> open(DecodedImageState first) async {
    photo = _Photo(first);
    document = _Doc();
    drawn = [];
    // The container is not disposed: ThumbnailRenderer reads state in onDispose, which Riverpod
    // forbids in debug mode.
    c = ProviderContainer(
      overrides: [
        imageNotifierProvider.overrideWith(() => photo),
        documentProvider.overrideWith(() => document),
        shaderRegistryProvider.overrideWith((ref) async => shaders),
      ],
    );
    await c.read(imageNotifierProvider.future);
    await c.read(shaderRegistryProvider.future);
    c.read(documentProvider);
    c.listen(thumbnailRendererProvider, (before, now) {
      for (final MapEntry(:key, :value) in now.thumbs.entries) {
        if (!identical(before?.thumbs[key], value)) drawn.add(key);
      }
    });
    renderer = c.read(thumbnailRendererProvider.notifier);
  }

  Map<String, ui.Image> thumbs() => c.read(thumbnailRendererProvider).thumbs;

  void ask(Preset preset) => renderer.request(preset.id, preset.applyTo);

  /// R, G and B of the top left corner of the thumbnail.
  Future<List<int>> pixel(Preset preset) async =>
      (await readback(thumbs()['preset:${preset.id}']!)).px.sublist(0, 3);

  /// Waits until everything due would long have been drawn.
  Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 400));

  Future<void> until(bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done()) {
      if (waited.elapsed > const Duration(seconds: 20)) fail('等不到');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  test('只有曲线的预设：缩略图里纯黑的地方抬起来了', () async {
    await open(await _photo('a.jpg', 0));
    renderer.request('lifted', (_) => _lifted);
    await until(() => thumbs().containsKey('preset:lifted'));
    final out = await readback(thumbs()['preset:lifted']!);
    for (final v in out.px.take(3)) {
      expect(v, closeTo(40, 1));
    }
  });

  test('预设的带着曲线，LUT 的不带；锐化、降噪都不画', () {
    final develop = _lifted.copyWith(contrast: 20, sharpenAmount: 40, denoiseLuma: 30, denoiseColor: 30).toDevelop();
    const source = SourceInfo(_w, _h);
    final preset = ThumbnailRenderer.swatchDocument(source, develop).develop;
    final lut = ThumbnailRenderer.swatchDocument(source, develop, lutNameA: 'film').develop;
    expect(preset.curves, develop.curves);
    expect(lut.curves, RgbCurves.identity);
    for (final d in [preset, lut]) {
      expect(d.contrast, 20);
      expect([d.sharpenAmount, d.denoiseLuma, d.denoiseColor], [0, 0, 0]);
    }
  });

  test('一批 20 个：同一时刻最多一张在画；换了照片，旧的一批不再往下画，新的一批画齐', () async {
    var drawing = 0, most = 0, steps = 0;
    DocRenderExecutor.debugStepDelay = () async {
      steps++;
      most = math.max(most, ++drawing);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      drawing--;
    };
    void requestAll() {
      for (var i = 0; i < 20; i++) {
        renderer.request('p$i', (_) => AdjustmentParams.neutral.copyWith(contrast: i + 1.0));
      }
    }

    await open(await _photo('a.jpg', 60));
    requestAll();
    await until(() => thumbs().length >= 3);
    expect(most, 1);

    photo.show(await _photo('b.jpg', 200));
    await pumpFrame();
    // The one being drawn finishes, the later ones are not drawn.
    await until(() => drawing == 0);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final settled = steps;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(steps, settled);
    expect(thumbs(), isEmpty);

    requestAll();
    await until(() => thumbs().length == 20);
    expect(most, 1);
    for (final image in thumbs().values) {
      expect((await readback(image)).px[0], greaterThan(128), reason: '画的是换过来的那一张');
    }
    expect(c.read(thumbnailRendererProvider).rendering, isEmpty);
  });

  test('预设没写的曝光、白平衡，缩略图带着照片的；写了的用预设的', () async {
    await open(await _photo('a.jpg', 60));
    document.show(AdjustmentParams.neutral);
    ask(_plain);
    ask(_fixed);
    await until(() => thumbs().length == 2);
    final flat = await pixel(_plain);
    expect(await pixel(_fixed), flat);

    document.show(AdjustmentParams.neutral.copyWith(exposure: 1.5, temperature: 7500));
    ask(_plain);
    ask(_fixed);
    await until(() => drawn.length == 3);
    await quiet();
    expect(drawn, ['preset:plain', 'preset:fixed', 'preset:plain']);
    final kept = await pixel(_plain);
    expect(kept[1], greaterThan(flat[1] + 30), reason: '带着照片的曝光');
    expect(kept[0], greaterThan(kept[2] + 10), reason: '带着照片的白平衡');
    expect(await pixel(_fixed), flat);
  });

  test('宽照片：曝光压下来，比白亮的地方分得出层次', () async {
    final image = await wideShown(
      shaders,
      wideBytes(_w, _h, (x, y) => x < _w ~/ 2 ? (2, 2, 2) : (1.3, 1.3, 1.3)),
      _w,
      _h,
    );
    addTearDown(() {
      SourcePixels.of(image)?.release();
      image.dispose();
    });
    await open(_decoded('a.jpg', image));
    document.show(AdjustmentParams.neutral.copyWith(exposure: -2.5));
    ask(_plain);
    await until(() => thumbs().length == 1);
    final out = await readback(thumbs()['preset:plain']!);
    expect(out.px[0], greaterThan(out.px[(out.w - 1) * 4] + 40));
  });

  test('照片还没有文档时照预设自己的画；文档来了、调色一样，不重画', () async {
    await open(await _photo('a.jpg', 60));
    ask(_plain);
    await until(() => thumbs().length == 1);
    document.show(AdjustmentParams.neutral);
    ask(_plain);
    await quiet();
    expect(drawn, ['preset:plain']);
  });

  test('再要一遍：照片的调色没变不重画，只变了缩略图里看不出的不重画，拖动中不画，松手之后才画', () async {
    await open(await _photo('a.jpg', 60));
    document.show(AdjustmentParams.neutral);
    ask(_plain);
    await until(() => thumbs().length == 1);
    final flat = await pixel(_plain);

    ask(_plain);
    await quiet();
    expect(drawn, hasLength(1));

    document.show(AdjustmentParams.neutral.copyWith(sharpenAmount: 60, denoiseLuma: 40, lutNameB: 'film'));
    ask(_plain);
    await quiet();
    expect(drawn, hasLength(1));

    document.show(AdjustmentParams.neutral.copyWith(exposure: 0.7), dragging: true);
    ask(_plain);
    await quiet();
    expect(drawn, hasLength(1));
    expect(await pixel(_plain), flat);

    document.show(AdjustmentParams.neutral.copyWith(exposure: 1.5));
    ask(_plain);
    await until(() => drawn.length == 2);
    expect((await pixel(_plain))[1], greaterThan(flat[1] + 30));
    await quiet();
    expect(drawn, hasLength(2));
    expect(c.read(thumbnailRendererProvider).rendering, isEmpty);
  });

  test('一批还没画完，照片的曝光变了：没画的只画新的一份，还是一张接一张', () async {
    var drawing = 0, most = 0;
    DocRenderExecutor.debugStepDelay = () async {
      most = math.max(most, ++drawing);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      drawing--;
    };
    final presets = [for (var i = 0; i < 20; i++) Preset(id: 'p$i', name: 'p$i', params: AdjustmentParams.neutral)];
    await open(await _photo('a.jpg', 60));
    document.show(AdjustmentParams.neutral);
    presets.forEach(ask);
    await until(() => drawn.length >= 3);
    final flat = (await pixel(presets.first))[1];

    document.show(AdjustmentParams.neutral.copyWith(exposure: 1.5));
    presets.forEach(ask);
    final early = drawn.length;
    await until(() => c.read(thumbnailRendererProvider).rendering.isEmpty && drawn.length >= 20);
    await quiet();
    expect(most, 1);
    // Those drawn before the change are drawn once more, and the one in progress is computed at
    // most once more.
    expect(drawn.length, inInclusiveRange(20 + early, 21 + early));
    for (final preset in presets) {
      expect((await pixel(preset))[1], greaterThan(flat + 30), reason: '${preset.id} 带着改过的曝光');
    }
  });

  test('预设的缩略图整个清掉之后再要：重画', () async {
    await open(await _photo('a.jpg', 60));
    ask(_plain);
    await until(() => thumbs().length == 1);
    renderer.removeNamespace('preset');
    expect(thumbs(), isEmpty);
    ask(_plain);
    await until(() => thumbs().length == 1);
  });

  test('文档已经换成下一张的、图还是上一张：不画；图到了再要才画，带着这一张的曝光', () async {
    await open(await _photo('a.jpg', 60));
    document.show(AdjustmentParams.neutral);
    ask(_plain);
    await until(() => thumbs().length == 1);
    final flat = await pixel(_plain);

    document.show(AdjustmentParams.neutral.copyWith(exposure: 1.5), path: 'b.jpg');
    ask(_plain);
    await quiet();
    expect(drawn, hasLength(1));

    photo.show(await _photo('b.jpg', 60));
    await pumpFrame();
    expect(thumbs(), isEmpty);
    ask(_plain);
    await until(() => thumbs().length == 1);
    expect((await pixel(_plain))[1], greaterThan(flat[1] + 30));
  });

  test('源图已经释放：这一批放掉，不卡住；换了照片照样画', () async {
    final shown = await _photo('a.jpg', 60);
    await open(_decoded('a.jpg', shown.uiImage.clone()..dispose()));
    document.show(AdjustmentParams.neutral);
    final presets = [for (var i = 0; i < 3; i++) Preset(id: 'p$i', name: 'p$i', params: AdjustmentParams.neutral)];
    presets.forEach(ask);
    await until(() => c.read(thumbnailRendererProvider).rendering.isNotEmpty);
    await until(() => c.read(thumbnailRendererProvider).rendering.isEmpty);
    expect(thumbs(), isEmpty);

    photo.show(await _photo('b.jpg', 200));
    document.show(AdjustmentParams.neutral, path: 'b.jpg');
    await pumpFrame();
    presets.forEach(ask);
    await until(() => thumbs().length == 3);
    expect(c.read(thumbnailRendererProvider).rendering, isEmpty);
  });

  testWidgets('预设页开着：照片的调色在松手之后变了、图换了，每个预设再要一遍；拖动中每动一下不再要', (tester) async {
    final renderer = _Asked();
    final document = _Doc();
    final photo = _Photo((await tester.runAsync(() => _photo('a.jpg', 60)))!);
    final next = (await tester.runAsync(() => _photo('b.jpg', 60)))!;
    final container = ProviderContainer(
      overrides: [
        thumbnailRendererProvider.overrideWith(() => renderer),
        documentProvider.overrideWith(() => document),
        imageNotifierProvider.overrideWith(() => photo),
        presetNotifierProvider.overrideWith(_Presets.new),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: PresetGrid())),
      ),
    );
    await tester.pump();
    expect(renderer.asked.keys, ['plain', 'fixed']);
    // Requests the preset as applied to the photo: unset exposure comes from the photo, set
    // exposure from the preset.
    final brighter = AdjustmentParams.neutral.copyWith(exposure: 2);
    expect(renderer.asked['plain']!(brighter).exposure, 2);
    expect(renderer.asked['fixed']!(brighter).exposure, 0);

    document.show(AdjustmentParams.neutral.copyWith(exposure: 0.2), dragging: true);
    await tester.pump();
    renderer.asked.clear();
    for (final exposure in [0.4, 0.6, 0.8]) {
      document.show(AdjustmentParams.neutral.copyWith(exposure: exposure), dragging: true);
      await tester.pump();
    }
    expect(renderer.asked, isEmpty);

    document.show(AdjustmentParams.neutral.copyWith(exposure: 0.8));
    await tester.pump();
    expect(renderer.asked.keys, ['plain', 'fixed']);

    // Adjustments unchanged (only cropping and the like): not requested again.
    renderer.asked.clear();
    document.show(AdjustmentParams.neutral.copyWith(exposure: 0.8, srEnabled: true));
    await tester.pump();
    expect(renderer.asked, isEmpty);

    photo.show(next);
    await tester.pump();
    expect(renderer.asked.keys, ['plain', 'fixed']);
  });
}
