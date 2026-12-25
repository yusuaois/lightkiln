// 预设的缩略图：和套上去的结果一样带着曲线（LUT 的不带）；一批一张接一张画，换了照片旧的一批不再往下画
//
// 走真实的路径：ThumbnailRenderer 用真的 shader 画。`DocRenderExecutor.debugStepDelay` 把每一张拉长，数同时在画的有几张

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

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
import 'package:e4pix/render/thumbnail_renderer.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/m2_helpers.dart';
import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';

/// 开着的照片，由测试换
class _Photo extends ImageNotifier {
  _Photo(this.first);
  final DecodedImageState first;

  @override
  Future<DecodedImageState?> build() async => first;

  void show(DecodedImageState next) => state = AsyncData(next);
}

const _w = 48, _h = 32;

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
  return DecodedImageState(
    path: path,
    uiImage: image,
    width: _w,
    height: _h,
    bitsPerChannel: 8,
    decodeTime: Duration.zero,
    convertTime: Duration.zero,
  );
}

/// 只有一条曲线的预设：黑抬到 40
final _lifted = AdjustmentParams.neutral.copyWith(
  curves: const RgbCurves(master: ToneCurve([Offset2(0, 40 / 255), Offset2(1, 1)])),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  late ProviderContainer c;
  late _Photo photo;
  late ThumbnailRenderer renderer;

  setUpAll(() async => shaders = await loadShaderRegistry());
  setUp(() => SharedPreferences.setMockInitialValues({'sidecar_enabled': false}));
  tearDown(() => DocRenderExecutor.debugStepDelay = null);

  Future<void> open(DecodedImageState first) async {
    photo = _Photo(first);
    // 不 dispose 容器：ThumbnailRenderer 的 onDispose 里读 state，Riverpod 在调试模式下不允许
    c = ProviderContainer(
      overrides: [
        imageNotifierProvider.overrideWith(() => photo),
        shaderRegistryProvider.overrideWith((ref) async => shaders),
      ],
    );
    await c.read(imageNotifierProvider.future);
    await c.read(shaderRegistryProvider.future);
    c.listen(thumbnailRendererProvider, (_, _) {});
    renderer = c.read(thumbnailRendererProvider.notifier);
  }

  Map<String, ui.Image> thumbs() => c.read(thumbnailRendererProvider).thumbs;

  Future<void> until(bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done()) {
      if (waited.elapsed > const Duration(seconds: 20)) fail('等不到');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  test('只有曲线的预设：缩略图里纯黑的地方抬起来了', () async {
    await open(await _photo('a.jpg', 0));
    renderer.request('lifted', _lifted);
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
        renderer.request('p$i', AdjustmentParams.neutral.copyWith(contrast: i + 1.0));
      }
    }

    await open(await _photo('a.jpg', 60));
    requestAll();
    await until(() => thumbs().length >= 3);
    expect(most, 1);

    photo.show(await _photo('b.jpg', 200));
    await pumpFrame();
    // 正在画的那一张做完，后面的不画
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
}
