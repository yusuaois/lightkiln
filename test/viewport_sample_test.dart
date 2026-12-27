// Sampling on the photo: the preview area reads the mean color of a small patch of the picture
// before the local adjustments (ViewportRenderNotifier.sampleDeveloped).
//
// It samples the visible level: that of the tiles when zoomed in, otherwise the base layer. While a
// slider drag shows coarser tiles it still uses the finer level. A photo change or the disposal of
// the preview area meanwhile throws nothing, and all images are released.
//
// For the mean itself, the choice of pixels and the use of the cache see
// render/v2/developed_sample_test.dart.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/patch_average.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/viewport_harness.dart';

const int _w = 480, _h = 320;

/// Display size: at zoom 1 the picture covers about 120×80 physical pixels, for which base layer
/// LOD 2 is just enough. Zoom 2 needs LOD 1 and zoom 4 needs LOD 0.
const _display = Size(40, 80 / 3);

typedef _Rgb = ({double r, double g, double b});

/// Waits until [ok] is true. Returns false on a timeout.
Future<bool> until(bool Function() ok, {int timeoutMs = 20000}) async {
  final sw = Stopwatch()..start();
  while (!ok()) {
    if (sw.elapsedMilliseconds > timeoutMs) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ui.Image image;
  late EditDocument doc;

  final coarseDefault = ViewportRenderNotifier.dragCoarserTiles;
  final maxTileMsDefault = ViewportRenderNotifier.prefetchMaxTileMs;

  setUpAll(() async {
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    doc = sampleDocs(_w, _h)['locals']!;
    ViewportRenderNotifier.debugWarmup = false;
  });
  tearDownAll(() {
    ViewportRenderNotifier.debugWarmup = true;
    image.dispose();
  });
  setUp(() {
    ViewportRenderNotifier.dragCoarserTiles = false;
    ViewportRenderNotifier.prefetchMaxTileMs = double.infinity;
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
    addTearDown(() {
      ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
  });

  Future<ViewportHarness> harness({ui.Image? source}) async {
    final h = await ViewportHarness.create(image: source ?? image, display: _display, idleEdge: 130, draggingEdge: 70);
    addTearDown(h.dispose);
    return h;
  }

  EditDocument exposed(EditDocument d, double v) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  /// The zoom that selects output LOD [lod]. It depends on the DPR of the test environment, so it
  /// cannot be a constant.
  double zoomFor(ViewportHarness h, EditDocument d, int lod) {
    for (var z = 1.0; z < 64; z *= 1.19) {
      if (h.displayLod(d, z) == lod) return z;
    }
    fail('找不到选中 LOD $lod 的缩放');
  }

  /// Computed separately without a cache: the mean of the patch around [at] at [zoom], on output
  /// LOD [lod] of [d].
  Future<_Rgb> cold(ViewportHarness h, EditDocument d, int lod, ui.Offset at, double zoom, {ui.Image? source}) async {
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.developedSample, lod);
    final side = ViewportRenderNotifier.sampleLogicalPixels * d.chain.outputSize.width / (_display.width * zoom);
    final got = await averageOverTiles(
      DocRenderExecutor(h.shaders),
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.developedSample,
        source: CanonicalSource(source ?? image, d.source),
        outputLod: lod,
      ),
      layer,
      ViewportRenderNotifier.samplePatch(at, side, lod, layer.bounds),
    );
    return got!;
  }

  const at = ui.Offset(250.3, 131.8);

  test('放大到有 tile 时取的是看得见的那一层；适应窗口时是基层', () async {
    final h = await harness();
    h.setDoc(doc);
    expect(h.notifier.baseLodFor(doc, dragging: false), 2);
    for (final lod in [0, 1]) {
      final z = zoomFor(h, doc, lod);
      h.view(z);
      await h.quiet(what: '放大到 LOD $lod');
      expect(h.state.levels, {lod});
      final got = await h.notifier.sampleDeveloped(at);
      expect(got, await cold(h, doc, lod, at, z), reason: 'LOD $lod');
      for (final other in [0, 1, 2].where((l) => l != lod)) {
        expect(got, isNot(await cold(h, doc, other, at, z)), reason: '用例里各层取到的数要不一样（LOD $lod / $other）');
      }
    }
    h.view(1);
    await h.quiet(what: '适应窗口');
    final fit = await h.notifier.sampleDeveloped(at);
    expect(fit, await cold(h, doc, 2, at, 1));
    for (final other in [0, 1]) {
      expect(fit, isNot(await cold(h, doc, other, at, 1)), reason: '用例里各层取到的数要不一样（LOD 2 / $other）');
    }
    // A point outside the photo takes the nearest pixel.
    expect(await h.notifier.sampleDeveloped(const ui.Offset(-40, 9999)), await cold(h, doc, 2, const ui.Offset(0, _h - 1), 1e9));
  });

  test('取到的亮度写进明亮度范围：蒙版在点的那一片是满的，在另一片是 0', () async {
    // The left half is black, the right half middle gray.
    final bytes = Uint8List(_w * _h * 4);
    for (var i = 0; i < _w * _h; i++) {
      final v = i % _w < _w ~/ 2 ? 0 : 128;
      bytes.setRange(i * 4, i * 4 + 4, [v, v, v, 255]);
    }
    final split = await sourceImageOf(bytes, _w, _h);
    addTearDown(split.dispose);

    const local = NodeId('l_range'), component = NodeId('c_lum');
    EditDocument docOf(MaskComponent c) => EditDocument(source: sourceOf(_w, _h), locals: [localOf(local.value, [c], {'exposure': 0.9})]);
    const before = LuminanceRangeComponent(id: component, op: MaskOp.add, curve: LumPresetCurve(LumPreset.shadows));
    final h = await harness(source: split);
    h.setDoc(docOf(before));
    await h.quiet(what: '左黑右灰');

    /// The mask of this local adjustment, in alpha.
    Future<Uint8List> maskOf(EditDocument d) async {
      final r = await DocRenderExecutor(h.shaders).render(
        DocRenderRequest(
          document: d,
          purpose: DocPurpose.maskView,
          maskLocal: local,
          source: CanonicalSource(split, d.source),
          outputLod: 0,
        ),
      );
      try {
        return await pixelsOf(r.image);
      } finally {
        r.dispose();
      }
    }

    final rgb = await h.notifier.sampleDeveloped(const ui.Offset(_w * 0.75, _h * 0.5));
    expect(rgb!.g, closeTo(128 / 255, 1.5 / 255));
    final after = applySampledColor(before, rgb) as LuminanceRangeComponent;
    expect(after.curve, const LumCustomCurve(lo: 0.4, hi: 0.6, feather: 0.10));

    final was = await maskOf(docOf(before)), now = await maskOf(docOf(after));
    int at(Uint8List px, int x, int y) => px[(y * _w + x) * 4 + 3];
    for (final y in [8, _h ~/ 2, _h - 8]) {
      for (final x in [_w ~/ 2 + 8, _w * 3 ~/ 4, _w - 8]) {
        expect(at(now, x, y), 255, reason: '灰的那一片（$x, $y）');
        expect(at(was, x, y), lessThan(255), reason: '取样之前（阴影那一档）灰的那一片不是满的');
      }
      for (final x in [8, _w ~/ 4, _w ~/ 2 - 8]) {
        expect(at(now, x, y), 0, reason: '黑的那一片（$x, $y）');
        expect(at(was, x, y), 255, reason: '取样之前黑的那一片是满的');
      }
    }
  });

  test('取到的颜色加进颜色范围：蒙版在点的那一片是满的，在另一片是 0；再取另一片，两片都是满的', () async {
    // The left half is red, the right half green.
    final bytes = Uint8List(_w * _h * 4);
    for (var i = 0; i < _w * _h; i++) {
      bytes.setRange(i * 4, i * 4 + 4, i % _w < _w ~/ 2 ? const [200, 40, 30, 255] : const [30, 170, 50, 255]);
    }
    final split = await sourceImageOf(bytes, _w, _h);
    addTearDown(split.dispose);

    const local = NodeId('l_range'), component = NodeId('c_color');
    EditDocument docOf(MaskComponent c) => EditDocument(source: sourceOf(_w, _h), locals: [localOf(local.value, [c], {'exposure': 0.9})]);
    const none = ColorRangeComponent(id: component, op: MaskOp.add);
    final h = await harness(source: split);
    h.setDoc(docOf(none));
    await h.quiet(what: '左红右绿');

    /// The mask of this local adjustment, in alpha.
    Future<Uint8List> maskOf(EditDocument d) async {
      final r = await DocRenderExecutor(h.shaders).render(
        DocRenderRequest(
          document: d,
          purpose: DocPurpose.maskView,
          maskLocal: local,
          source: CanonicalSource(split, d.source),
          outputLod: 0,
        ),
      );
      try {
        return await pixelsOf(r.image);
      } finally {
        r.dispose();
      }
    }

    int at(Uint8List px, int x, int y) => px[(y * _w + x) * 4 + 3];
    void expectHalves(Uint8List px, {required int left, required int right, required String what}) {
      for (final y in [8, _h ~/ 2, _h - 8]) {
        for (final x in [8, _w ~/ 4, _w ~/ 2 - 8]) {
          expect(at(px, x, y), left, reason: '$what：红的那一片（$x, $y）');
        }
        for (final x in [_w ~/ 2 + 8, _w * 3 ~/ 4, _w - 8]) {
          expect(at(px, x, y), right, reason: '$what：绿的那一片（$x, $y）');
        }
      }
    }

    // Without a color the local adjustment does not count, and the picture is the same as without
    // it.
    Future<Uint8List> pictureOf(EditDocument d) async {
      final r = await DocRenderExecutor(h.shaders).render(
        DocRenderRequest(
          document: d,
          purpose: DocPurpose.export,
          source: CanonicalSource(split, d.source),
        ),
      );
      try {
        return await pixelsOf(r.image);
      } finally {
        r.dispose();
      }
    }

    expect(await pictureOf(docOf(none)), await pictureOf(EditDocument(source: sourceOf(_w, _h))), reason: '没有颜色');

    final red = await h.notifier.sampleDeveloped(const ui.Offset(_w * 0.25, _h * 0.5));
    expect(red!.r, greaterThan(red.g + 0.3));
    final one = applySampledColor(none, red) as ColorRangeComponent;
    expect(one.samples, hasLength(1));
    for (final v in one.samples.single) {
      expect((v * 1e4).round() / 1e4, v);
    }
    h.setDoc(docOf(one));
    await h.quiet(what: '一个颜色');
    expectHalves(await maskOf(docOf(one)), left: 255, right: 0, what: '取了红的');

    final green = await h.notifier.sampleDeveloped(const ui.Offset(_w * 0.75, _h * 0.5));
    expect(green!.g, greaterThan(green.r + 0.3));
    final two = applySampledColor(one, green) as ColorRangeComponent;
    expect(two.samples, hasLength(2));
    expect(two.samples.first, one.samples.single);
    expectHalves(await maskOf(docOf(two)), left: 255, right: 255, what: '又取了绿的');
  });

  test('取的是现在的文档：改了调色跟着变', () async {
    final h = await harness();
    h.setDoc(doc);
    final z = zoomFor(h, doc, 0);
    h.view(z);
    await h.quiet(what: '放大');
    final a = await h.notifier.sampleDeveloped(at);
    final brighter = exposed(doc, doc.develop.exposure + 0.6);
    h.setDoc(brighter);
    await h.quiet(what: '改曝光');
    final b = await h.notifier.sampleDeveloped(at);
    expect(b, await cold(h, brighter, 0, at, z));
    expect(b!.g, greaterThan(a!.g + 0.02));
  });

  test('拖滑块途中 tile 粗一层：取的还是细的那一层', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    final h = await harness();
    h.setDoc(doc);
    final z = zoomFor(h, doc, 0);
    h.view(z);
    await h.quiet(what: '放大');
    expect(h.state.levels, {0});
    h.setDragging(true);
    EditDocument? last;
    for (var i = 1; i <= 5; i++) {
      last = exposed(doc, 0.1 * i);
      h.setDoc(last);
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    expect(await until(() => identical(h.state.shownDoc, last)), isTrue, reason: '拖动中的最后一个值上屏');
    expect(h.state.levels, {1}, reason: '拖动中画的是粗一层');
    final got = await h.notifier.sampleDeveloped(at);
    expect(got, await cold(h, last!, 0, at, z));
    expect(got, isNot(await cold(h, last, 1, at, z)));
    expect(h.state.levels, {1}, reason: '取样不把画面换回细的那一层');
    h.setDragging(false);
    await h.quiet(what: '松手之后');
    await h.expectShowsCurrent('松手之后');
  });

  test('途中换了照片、预览区没了：不抛错，图都释放', () async {
    final a = await photoLikeSource(_w, _h, seed: 5), b = await photoLikeSource(_w, _h, seed: 9);
    addTearDown(b.dispose);
    // Run once first, so that what the process shares and never frees does not count as a leak.
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(doc);
    warm.view(2);
    await warm.quiet(what: '预热');
    await warm.notifier.sampleDeveloped(at);
    await warm.dispose();

    final live = LiveImages();
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns;
    for (final zoomed in [true, false]) {
      final where = zoomed ? '放大' : '适应窗口';
      final h = await ViewportHarness.create(image: zoomed ? image : b, display: _display, idleEdge: 130, draggingEdge: 70);
      h.setDoc(doc);
      final z = zoomed ? zoomFor(h, doc, 0) : 1.0;
      h.view(z);
      await h.quiet(what: where);
      if (zoomed) {
        // Photo change: the source is replaced in the middle of sampling and the old one released.
        h.setImage(a);
        await h.quiet(what: '$where：换成 a');
        final pending = [
          h.notifier.sampleDeveloped(at),
          h.notifier.sampleDeveloped(const ui.Offset(40, 40)),
        ];
        h.setImage(b);
        a.dispose();
        for (final f in pending) {
          final got = await f;
          expect(got == null || got.r.isFinite, isTrue, reason: where);
        }
        await h.quiet(what: '$where：换成 b');
        expect(await h.notifier.sampleDeveloped(at), await cold(h, doc, 0, at, z, source: b), reason: '换了照片之后照常取');
      }
      // The preview area is gone, in the middle of sampling and before it.
      final notifier = h.notifier, scheduler = h.scheduler, cache = h.container.read(renderCacheProvider);
      final pending = [notifier.sampleDeveloped(at), notifier.sampleDeveloped(const ui.Offset(400, 300))];
      await h.dispose();
      for (final f in pending) {
        final got = await f;
        expect(got == null || got.r.isFinite, isTrue, reason: where);
      }
      expect(await notifier.sampleDeveloped(at), isNull, reason: '$where：预览区没了之后');
      for (var i = 0; i < 2000 && DocRenderExecutor.debugLiveRuns != runs0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(DocRenderExecutor.debugLiveRuns, runs0, reason: '$where：还有没结束的渲染');
      cache.clear();
      expect(scheduler.debugActiveTasks, 0, reason: '$where：调度器里还有任务');
      for (var i = 0; i < 3; i++) {
        await pumpFrame();
      }
      for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await live.settle();
      expect(live.count, 0, reason: '$where：还有 ${live.count} 个图句柄没有释放 ${live.describe()}');
    }
  });
}
