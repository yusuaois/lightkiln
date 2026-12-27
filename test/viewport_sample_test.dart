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

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/patch_average.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';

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
    fail('no zoom selects LOD $lod');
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

  test('samples the visible level when zoomed in to tiles, and the base layer at fit', () async {
    final h = await harness();
    h.setDoc(doc);
    expect(h.notifier.baseLodFor(doc, dragging: false), 2);
    for (final lod in [0, 1]) {
      final z = zoomFor(h, doc, lod);
      h.view(z);
      await h.quiet(what: 'zoomed in to LOD $lod');
      expect(h.state.levels, {lod});
      final got = await h.notifier.sampleDeveloped(at);
      expect(got, await cold(h, doc, lod, at, z), reason: 'LOD $lod');
      for (final other in [0, 1, 2].where((l) => l != lod)) {
        expect(got, isNot(await cold(h, doc, other, at, z)), reason: 'the levels must give different values in this case (LOD $lod / $other)');
      }
    }
    h.view(1);
    await h.quiet(what: 'fit');
    final fit = await h.notifier.sampleDeveloped(at);
    expect(fit, await cold(h, doc, 2, at, 1));
    for (final other in [0, 1]) {
      expect(fit, isNot(await cold(h, doc, other, at, 1)), reason: 'the levels must give different values in this case (LOD 2 / $other)');
    }
    // A point outside the photo takes the nearest pixel.
    expect(await h.notifier.sampleDeveloped(const ui.Offset(-40, 9999)), await cold(h, doc, 2, const ui.Offset(0, _h - 1), 1e9));
  });

  test('the sampled luminance goes into the luminance range: the mask is full in the area of the click and 0 in the other', () async {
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
    await h.quiet(what: 'black left, gray right');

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
        expect(at(now, x, y), 255, reason: 'gray area ($x, $y)');
        expect(at(was, x, y), lessThan(255), reason: 'before sampling (shadows preset) the gray area is not full');
      }
      for (final x in [8, _w ~/ 4, _w ~/ 2 - 8]) {
        expect(at(now, x, y), 0, reason: 'black area ($x, $y)');
        expect(at(was, x, y), 255, reason: 'before sampling the black area is full');
      }
    }
  });

  test('the sampled color goes into the color range: the mask is full in the area of the click and 0 in the other; after sampling the other one too, both are full', () async {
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
    await h.quiet(what: 'red left, green right');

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
          expect(at(px, x, y), left, reason: '$what: red area ($x, $y)');
        }
        for (final x in [_w ~/ 2 + 8, _w * 3 ~/ 4, _w - 8]) {
          expect(at(px, x, y), right, reason: '$what: green area ($x, $y)');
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

    expect(await pictureOf(docOf(none)), await pictureOf(EditDocument(source: sourceOf(_w, _h))), reason: 'no color');

    final red = await h.notifier.sampleDeveloped(const ui.Offset(_w * 0.25, _h * 0.5));
    expect(red!.r, greaterThan(red.g + 0.3));
    final one = applySampledColor(none, red) as ColorRangeComponent;
    expect(one.samples, hasLength(1));
    for (final v in one.samples.single) {
      expect((v * 1e4).round() / 1e4, v);
    }
    h.setDoc(docOf(one));
    await h.quiet(what: 'one color');
    expectHalves(await maskOf(docOf(one)), left: 255, right: 0, what: 'sampled red');

    final green = await h.notifier.sampleDeveloped(const ui.Offset(_w * 0.75, _h * 0.5));
    expect(green!.g, greaterThan(green.r + 0.3));
    final two = applySampledColor(one, green) as ColorRangeComponent;
    expect(two.samples, hasLength(2));
    expect(two.samples.first, one.samples.single);
    expectHalves(await maskOf(docOf(two)), left: 255, right: 255, what: 'sampled green too');
  });

  test('samples the current document and follows a change of the adjustments', () async {
    final h = await harness();
    h.setDoc(doc);
    final z = zoomFor(h, doc, 0);
    h.view(z);
    await h.quiet(what: 'zoom in');
    final a = await h.notifier.sampleDeveloped(at);
    final brighter = exposed(doc, doc.develop.exposure + 0.6);
    h.setDoc(brighter);
    await h.quiet(what: 'change the exposure');
    final b = await h.notifier.sampleDeveloped(at);
    expect(b, await cold(h, brighter, 0, at, z));
    expect(b!.g, greaterThan(a!.g + 0.02));
  });

  test('a slider drag shows coarser tiles: still samples the finer level', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    final h = await harness();
    h.setDoc(doc);
    final z = zoomFor(h, doc, 0);
    h.view(z);
    await h.quiet(what: 'zoom in');
    expect(h.state.levels, {0});
    h.setDragging(true);
    EditDocument? last;
    for (var i = 1; i <= 5; i++) {
      last = exposed(doc, 0.1 * i);
      h.setDoc(last);
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    expect(await until(() => identical(h.state.shownDoc, last)), isTrue, reason: 'the last value of the drag is on screen');
    expect(h.state.levels, {1}, reason: 'the drag draws a coarser level');
    final got = await h.notifier.sampleDeveloped(at);
    expect(got, await cold(h, last!, 0, at, z));
    expect(got, isNot(await cold(h, last, 1, at, z)));
    expect(h.state.levels, {1}, reason: 'sampling does not change the picture back to the finer level');
    h.setDragging(false);
    await h.quiet(what: 'after the release');
    await h.expectShowsCurrent('after the release');
  });

  test('photo changed or preview area disposed meanwhile: throws nothing, and all images are released', () async {
    final a = await photoLikeSource(_w, _h, seed: 5), b = await photoLikeSource(_w, _h, seed: 9);
    addTearDown(b.dispose);
    // Run once first, so that what the process shares and never frees does not count as a leak.
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(doc);
    warm.view(2);
    await warm.quiet(what: 'warmup');
    await warm.notifier.sampleDeveloped(at);
    await warm.dispose();

    final live = LiveImages();
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns;
    for (final zoomed in [true, false]) {
      final where = zoomed ? 'zoom in' : 'fit';
      final h = await ViewportHarness.create(image: zoomed ? image : b, display: _display, idleEdge: 130, draggingEdge: 70);
      h.setDoc(doc);
      final z = zoomed ? zoomFor(h, doc, 0) : 1.0;
      h.view(z);
      await h.quiet(what: where);
      if (zoomed) {
        // Photo change: the source is replaced in the middle of sampling and the old one released.
        h.setImage(a);
        await h.quiet(what: '$where: changed to a');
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
        await h.quiet(what: '$where: changed to b');
        expect(await h.notifier.sampleDeveloped(at), await cold(h, doc, 0, at, z, source: b), reason: 'samples as usual after the photo change');
      }
      // The preview area is gone, in the middle of sampling and before it.
      final notifier = h.notifier, scheduler = h.scheduler, cache = h.container.read(renderCacheProvider);
      final pending = [notifier.sampleDeveloped(at), notifier.sampleDeveloped(const ui.Offset(400, 300))];
      await h.dispose();
      for (final f in pending) {
        final got = await f;
        expect(got == null || got.r.isFinite, isTrue, reason: where);
      }
      expect(await notifier.sampleDeveloped(at), isNull, reason: '$where: after the preview area is gone');
      for (var i = 0; i < 2000 && DocRenderExecutor.debugLiveRuns != runs0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(DocRenderExecutor.debugLiveRuns, runs0, reason: '$where: there are unfinished renders');
      cache.clear();
      expect(scheduler.debugActiveTasks, 0, reason: '$where: the scheduler still has tasks');
      for (var i = 0; i < 3; i++) {
        await pumpFrame();
      }
      for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await live.settle();
      expect(live.count, 0, reason: '$where: ${live.count} image handles were not released ${live.describe()}');
    }
  });
}
