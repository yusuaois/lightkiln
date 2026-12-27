// Tiles of the preview area (ViewportRenderNotifier): results of old parameters must not be reused
// as current ones. Also the rules for showing tiles. For the base layer, preloading and scheduling
// see viewport_scheduling_test.dart.
//
// Real call path: ViewportRenderNotifier in a ProviderContainer, the document through the real
// renderDocument → debouncedDocument chain, and rendering by DocRenderExecutor
// (DocPurpose.viewport, real shaders, real retouch tools). Only the source image and the document
// are replaced. The zoom decides whether tiles are needed, since only levels finer than the base
// layer have them.
//
// - A new stroke is committed while a level renders: afterwards this level and other levels cached
//   before show it.
// - Parameters change while the base layer is fine enough, and zooming in within 2 s does not reuse
//   the old level.
// - Only tiles visible in the viewport are rendered, and a pan adds the newly visible ones. Only
//   visible tiles are on screen, and a pan back takes them from the render cache without rendering.
// - A document change does not evict: old tiles stay, only tiles with changed content are drawn
//   again, and they change together when the batch is complete. The same holds while a slider is
//   dragged. Only a change of the output geometry evicts all of them.
// - Documents with a history restore: the visible batch equals the cold render when it is complete,
//   also after the level shown changes. A live stroke opens a session as usual and equals the cold
//   render after the commit.
//
// The base layer is fixed to LOD 2 (preview edge 400, without matching the screen), and tiles have
// the levels 1 and 0. In the first two cases the whole image is in the viewport and no level
// exceeds 2048², so a level is a single tile (0, 0). The next two use a test hook for smaller
// tiles. Preloading is off, so that only the behavior of visible tiles counts.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/hi_res/hi_res_tiles.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';
import 'helpers/doc_v2_samples.dart' show historyRestoreDocs, kWideGain, sourceImageOf, strokeOf;
import 'helpers/live_strokes.dart' show placeInto, strokeCommitted, strokePrefix;
import 'helpers/viewport_harness.dart' show pumpFrame, slowRendersTo;
import 'helpers/wide_samples.dart' show wideSourceOf;

const int kW = 1600, kH = 1200;
const kDisplay = Size(100, 75);

class _Source extends HiResSourceNotifier {
  static ui.Image? image;
  @override
  ui.Image? build() => image;
}

class _Params extends Notifier<EditDocument?> {
  @override
  EditDocument? build() => null;
  void set(EditDocument p) => state = p;
}

final _testParams = NotifierProvider<_Params, EditDocument?>(_Params.new);

final _grid = kWideGain != null ? wideSourceOf(kW, kH) : const SourceInfo(kW, kH);

Future<Uint8List> _rgba(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer
        .asUint8List();

/// Mean absolute difference over RGB.
Future<double> _diff(ui.Image a, ui.Image b) async {
  expect((a.width, a.height), (b.width, b.height));
  final pa = await _rgba(a), pb = await _rgba(b);
  var s = 0;
  for (var i = 0; i < pa.length; i += 4) {
    s += (pa[i] - pb[i]).abs() +
        (pa[i + 1] - pb[i + 1]).abs() +
        (pa[i + 2] - pb[i + 2]).abs();
  }
  return s / (pa.length / 4 * 3);
}

/// Clone: copies the bright block at (0.3, 0.3), relative to the source, to [target] in the dark.
/// One stroke with one point (C pixels).
RetouchStroke _clone(Offset target, String id) {
  final t = Vec2(target.dx * kW, target.dy * kH);
  return RetouchStroke(
    stroke: Stroke(
      id: NodeId(id),
      radius: 0.04 * kW,
      hardness: 1,
      points: StrokePoints.fromVecs([t]),
    ),
    toolId: 'clone',
    toolVersion: 1,
    data: OffsetToolData(Vec2(0.3 * kW - t.x, 0.3 * kH - t.y)),
  );
}

EditDocument _withClones(EditDocument d, List<RetouchStroke> s) => d.copyWith(
  retouch: RetouchStack(
    layers: [RetouchLayer(id: const NodeId('r_test'), strokes: s)],
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late bool coarseDefault;
  late EditDocument p0, p1, p2;
  late Map<int, double> zoomFor; // level → zoom that selects it

  setUpAll(() async {
    // Dark gray with a bright block at the clone source.
    final px = Uint8List(kW * kH * 4);
    for (var y = 0; y < kH; y++) {
      for (var x = 0; x < kW; x++) {
        final o = (y * kW + x) * 4;
        final bright = (x - 0.3 * kW).abs() < 70 && (y - 0.3 * kH).abs() < 70;
        final v = bright ? 240 : 40 + (x * 7 + y * 3) % 30;
        px[o] = v;
        px[o + 1] = v;
        px[o + 2] = v;
        px[o + 3] = 255;
      }
    }
    _Source.image = await sourceImageOf(px, kW, kH);

    // Lens correction plus a local adjustment with a SAM raster. A level then takes seconds to
    // render on flutter_tester, long enough to commit a new stroke meanwhile.
    const bw = 512, bh = 384;
    final base = Uint8List(bw * bh);
    for (var y = 0; y < bh; y++) {
      for (var x = 0; x < bw ~/ 2; x++) {
        base[y * bw + x] = 255;
      }
    }
    final asset = MaskAsset(base, bw, bh);
    p0 = EditDocument(
      source: _grid,
      geometry: const DocumentGeometry(
        lens: LensCorrectionParams(
          enabled: true,
          distortionEnabled: true,
          distortionK1: 0.1,
        ),
      ),
      locals: [
        LocalAdjustment(
          id: const NodeId('l_sam'),
          components: [
            RasterComponent(
              id: const NodeId('c_sam'),
              asset: AssetRef(asset.id, bw, bh, base),
              frame: RasterFrame.covering(kW.toDouble(), kH.toDouble(), bw, bh),
            ),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
        ),
      ],
    );
    final a = _clone(const Offset(0.65, 0.3), 's_a');
    final b = _clone(const Offset(0.65, 0.7), 's_bb');
    p1 = _withClones(p0, [a]);
    p2 = _withClones(p0, [a, b]);

    // Find the zoom that selects each level with the DPR of the test environment.
    final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
    final out = p0.chain.outputSize;
    final view = ViewTransform(
      outputSize: Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: kDisplay,
    );
    zoomFor = {};
    for (var z = 0.25; z <= 64; z *= 1.25) {
      zoomFor.putIfAbsent(view.displayLod(zoom: z, dpr: dpr), () => z);
    }
    expect(zoomFor.keys, containsAll([0, 1, 2]));
    ViewportRenderNotifier.debugPrefetch = false;
    // These cases are about tiles of the same level that stay and follow. For coarser tiles during
    // a drag, the default on Android, see viewport_scheduling_test.
    coarseDefault = ViewportRenderNotifier.dragCoarserTiles;
    ViewportRenderNotifier.dragCoarserTiles = false;
  });
  tearDownAll(() {
    ViewportRenderNotifier.debugPrefetch = true;
    ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
  });

  // A new container (with a new HiResRenderNotifier) for every case. The old one is not disposed:
  // level images are released by frame callbacks, and tests have no frames.
  setUp(() async {
    container = ProviderContainer(
      overrides: [
        hiResSourceProvider.overrideWith(_Source.new),
        previewSourceProvider.overrideWith((ref) => _Source.image),
        renderDocumentProvider.overrideWith((ref) => ref.watch(_testParams)),
      ],
    );
    await container.read(shaderRegistryProvider.future);
    container.listen(viewportRenderProvider, (_, _) {});
    // Fix the base layer to LOD 2 (1600 / 4 = 400).
    container.read(previewEdgesProvider.notifier).set((idle: 400, dragging: 200, matchScreen: false));
    container.read(hiResDisplaySizeProvider.notifier).set(kDisplay);
  });

  Future<ui.Image> direct(EditDocument p, int level) async {
    final r = await DocRenderExecutor(
      container.read(shaderRegistryProvider).value!,
    ).render(
      DocRenderRequest(
        document: p,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(_Source.image!, p.source),
        outputLod: level,
      ),
    );
    return r.image;
  }

  /// Waits until all visible tiles of level [level] are rendered and the tiles have not changed for
  /// 0.6 s.
  Future<Map<TileId, ui.Image>> settledTiles(int level) async {
    var last = '';
    var stable = 0;
    for (var i = 0; i < 600; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final st = container.read(viewportRenderProvider);
      final now = st.tiles.entries
          .map((e) => '${e.key}:${identityHashCode(e.value)}')
          .join(',');
      stable = now == last ? stable + 1 : 0;
      last = now;
      if (stable >= 6 && st.complete && st.levels.contains(level)) {
        return {
          for (final e in st.tiles.entries)
            if (e.key.lod == level) e.key: e.value,
        };
      }
    }
    fail('level $level was not rendered within 60 s');
  }

  /// The image of level [level], when the whole image is visible and a level is one tile.
  Future<ui.Image> settled(int level) async {
    final tiles = await settledTiles(level);
    expect(tiles.keys, [TileId(TileSpace.output, level, 0, 0)]);
    return tiles.values.single;
  }

  void zoomTo(int level) =>
      container.read(zoomScaleProvider.notifier).set(zoomFor[level]!);

  /// Zooms out until the base layer is fine enough (tiles are not needed).
  void zoomOut() => zoomTo(2);

  /// The image of the level must equal a direct render with [want] and visibly differ from
  /// [notWant] (the new stroke is there).
  Future<void> expectShows(
    ui.Image shown,
    int level,
    EditDocument want,
    EditDocument notWant,
    String what,
  ) async {
    final w = await direct(want, level);
    final n = await direct(notWant, level);
    try {
      expect(await _diff(w, n), greaterThan(0.3), reason: '$what: the renders of the two parameter sets must differ');
      expect(await _diff(shown, w), lessThan(0.01), reason: '$what: not the result of the current parameters');
    } finally {
      w.dispose();
      n.dispose();
    }
  }

  test('a new stroke during a render: the current level and other cached levels show it', () async {
    // Levels 1 and 0 are rendered with p0 and cached.
    container.read(_testParams.notifier).set(p0);
    zoomTo(1);
    await settled(1);
    zoomTo(0);
    await settled(0);
    // Only tiles of the current level are on screen. Those of level 1 are in the render cache, with
    // the content of p0.
    expect(container.read(viewportRenderProvider).levels, {0});

    // The render of level 0 must take long enough for a stroke to be committed meanwhile, so slow
    // it down (GPU backends are fast).
    addTearDown(() => DocRenderExecutor.debugStepDelay = null);
    final renderMs = await slowRendersTo(150, () async => (await direct(p1, 0)).dispose());
    expect(renderMs, greaterThanOrEqualTo(150), reason: 'the render is too fast ($renderMs ms) to test the race');

    // Stroke A starts to render level 0 at once, without waiting for a debounce. Paint stroke B
    // after a third of the render.
    container.read(_testParams.notifier).set(p1);
    await Future<void>.delayed(Duration(milliseconds: renderMs ~/ 3));
    container.read(_testParams.notifier).set(p2);

    await expectShows(await settled(0), 0, p2, p1, 'current level 0');
    zoomTo(1);
    await expectShows(await settled(1), 1, p2, p0, 'level 1, cached before');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('parameters change while the base layer is fine enough, then zoomed in: the old level is not reused', () async {
    container.read(_testParams.notifier).set(p1);
    zoomTo(1);
    await settled(1);

    // Zoomed out: tiles are kept for another 2 s. Paint stroke B meanwhile and zoom in again.
    zoomOut();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(container.read(viewportRenderProvider).tiles, isNotEmpty, reason: 'kept during the grace period');
    container.read(_testParams.notifier).set(p2);
    // Tiles are not needed now: nothing will replace them, so old content must not cover the base
    // layer.
    expect(container.read(viewportRenderProvider).tiles, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    zoomTo(1);

    await expectShows(await settled(1), 1, p2, p1, 'level 1');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('only tiles visible in the viewport are rendered; a pan adds the newly visible ones and keeps the others', () async {
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 256;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    const level = 1;
    final out = p0.chain.outputSize;
    final full = Size(out.width.toDouble(), out.height.toDouble());
    final layer = DocRenderExecutor.outputLayer(p0, DocPurpose.viewport, level);
    expect(layer.isSingle, isFalse);

    // The viewport is as large as the display area and shows the top left corner at 3×, so only
    // some tiles are visible.
    Matrix4 view(Offset pan) => Matrix4.identity()
      ..translateByDouble(-pan.dx, -pan.dy, 0, 1)
      ..scaleByDouble(3, 3, 1, 1);
    List<TileId> visibleAt(Offset pan) => visibleTiles(
      layer: layer,
      fullOutSize: full,
      displaySize: kDisplay,
      viewportSize: kDisplay,
      viewerMatrix: view(pan),
    );
    final first = visibleAt(Offset.zero).toSet();
    expect(first, isNotEmpty);
    expect(first.length, lessThan(layer.tiles.length), reason: 'only some tiles must be visible');

    container.read(_testParams.notifier).set(p0);
    container.read(hiResViewportSizeProvider.notifier).set(kDisplay);
    container.read(viewportTransformProvider.notifier).set(view(Offset.zero));
    zoomTo(level);
    final t1 = await settledTiles(level);
    expect(t1.keys.toSet(), first, reason: 'only visible tiles are rendered');

    // Every tile equals the render of the whole image at its place.
    final whole = await direct(p0, level);
    final wholeBytes = await _rgba(whole);
    for (final e in t1.entries) {
      final r = layer.rectOf(e.key);
      final tb = await _rgba(e.value);
      expect((e.value.width, e.value.height), (r.width, r.height));
      for (var y = 0; y < r.height; y += 7) {
        for (var x = 0; x < r.width; x += 5) {
          final a = ((r.top + y) * whole.width + r.left + x) * 4, b = (y * r.width + x) * 4;
          expect(tb.sublist(b, b + 4), wholeBytes.sublist(a, a + 4), reason: '${e.key} ($x, $y)');
        }
      }
    }
    whole.dispose();

    // Pan to the bottom right: newly visible tiles are added, tiles that stay visible keep the same
    // image, and the others leave the screen but stay in the cache.
    final pan = Offset(kDisplay.width * 0.8, kDisplay.height * 0.8);
    final second = visibleAt(pan).toSet();
    expect(second.difference(first), isNotEmpty);
    expect(second.intersection(first), isNotEmpty);
    expect(first.difference(second), isNotEmpty);
    container.read(viewportTransformProvider.notifier).set(view(pan));
    final t2 = await settledTiles(level);
    expect(t2.keys.toSet(), second);
    for (final id in first.intersection(second)) {
      expect(identical(t2[id], t1[id]), isTrue, reason: '$id must not be rendered again');
    }

    // Pan back: tiles seen before come from the cache with the same content, without a debounce or
    // a render.
    final cache = container.read(renderCacheProvider);
    final hits = cache.hitsOf(CacheKind.finalTile), puts = cache.putsOf(CacheKind.finalTile);
    final back = <TileId, Uint8List>{
      for (final id in first.difference(second)) id: await _rgba(t1[id]!),
    };
    container.read(viewportTransformProvider.notifier).set(view(Offset.zero));
    final t3 = await settledTiles(level);
    expect(t3.keys.toSet(), first);
    expect(cache.hitsOf(CacheKind.finalTile) - hits, first.difference(second).length);
    expect(cache.putsOf(CacheKind.finalTile), puts, reason: 'no tile was rendered again');
    for (final e in back.entries) {
      expect(await _rgba(t3[e.key]!), e.value, reason: '${e.key}');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  group('a document change does not evict', () {
    const level = 1;
    setUp(() {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 256;
      addTearDown(() {
        TileLayer.debugTileEdge = null;
        TileLayer.debugSingleTileMaxEdge = null;
      });
    });

    /// The whole image is in the viewport, with several tiles.
    Future<Map<TileId, ui.Image>> showAll(EditDocument p) async {
      container.read(_testParams.notifier).set(p);
      container.read(hiResViewportSizeProvider.notifier).set(kDisplay);
      zoomTo(level);
      return settledTiles(level);
    }

    test('a stroke: old tiles stay until the new ones are ready, and only the tiles it touches change', () async {
      final t1 = await showAll(p1);
      expect(t1.length, greaterThan(4));

      // Record every later state: the tiles on screen are always complete.
      final seen = <ViewportRenderState>[];
      final sub = container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      container.read(_testParams.notifier).set(p2);
      expect(container.read(viewportRenderProvider).tiles.keys.toSet(), t1.keys.toSet(), reason: 'a document change does not evict');
      expect(container.read(viewportRenderProvider).complete, isFalse);
      final t2 = await settledTiles(level);
      for (final st in seen) {
        expect(st.tiles.keys.toSet(), t1.keys.toSet(), reason: 'no tile is missing in between');
      }
      final swapped = {for (final id in t1.keys) if (!identical(t1[id], t2[id])) id};
      expect(swapped, isNotEmpty);
      expect(swapped.length, lessThan(t1.length), reason: 'the new stroke touches only some tiles: $swapped');
      // The tiles of a batch change together: in every state they are either all old or all new.
      for (final st in seen) {
        final news = swapped.where((id) => identical(st.tiles[id], t2[id])).length;
        expect(news == 0 || news == swapped.length, isTrue, reason: 'mix of old and new: $news / ${swapped.length}');
      }
      // Every tile equals the direct render of p2 at its place.
      final layer = DocRenderExecutor.outputLayer(p2, DocPurpose.viewport, level);
      final whole = await direct(p2, level);
      final wholeBytes = await _rgba(whole);
      for (final e in t2.entries) {
        final r = layer.rectOf(e.key);
        final tb = await _rgba(e.value);
        for (var y = 0; y < r.height; y += 9) {
          for (var x = 0; x < r.width; x += 7) {
            final a = ((r.top + y) * whole.width + r.left + x) * 4, b = (y * r.width + x) * 4;
            expect(tb.sublist(b, b + 4), wholeBytes.sublist(a, a + 4), reason: '${e.key} ($x, $y)');
          }
        }
      }
      whole.dispose();

      // Undo: back to content rendered before, taken from the cache.
      final cache = container.read(renderCacheProvider);
      final puts = cache.putsOf(CacheKind.finalTile);
      container.read(_testParams.notifier).set(p1);
      final t3 = await settledTiles(level);
      expect(cache.putsOf(CacheKind.finalTile), puts, reason: 'the undo renders nothing');
      for (final id in swapped) {
        expect(await _rgba(t3[id]!), await _rgba(t1[id]!), reason: '$id');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('slider drag: old tiles stay and follow, with the last value after the release', () async {
      final t1 = await showAll(p1);
      final seen = <ViewportRenderState>[];
      final sub = container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      EditDocument exposed(double v) => p1.copyWith(develop: p1.develop.copyWith(exposure: v));

      container.read(isUserDraggingSliderProvider.notifier).set(true);
      for (var i = 1; i <= 6; i++) {
        container.read(_testParams.notifier).set(exposed(0.1 * i));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      container.read(isUserDraggingSliderProvider.notifier).set(false);
      final last = exposed(0.6);
      container.read(_testParams.notifier).set(last);
      final t2 = await settledTiles(level);
      for (final st in seen) {
        expect(st.tiles.keys.toSet(), t1.keys.toSet(), reason: 'no tile is missing during the drag');
      }
      final whole = await direct(last, level);
      final layer = DocRenderExecutor.outputLayer(last, DocPurpose.viewport, level);
      final wholeBytes = await _rgba(whole);
      for (final e in t2.entries) {
        final r = layer.rectOf(e.key);
        final tb = await _rgba(e.value);
        final a = ((r.top + 3) * whole.width + r.left + 3) * 4, b = (3 * r.width + 3) * 4;
        expect(tb.sublist(b, b + 4), wholeBytes.sublist(a, a + 4), reason: '${e.key}');
      }
      whole.dispose();
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('zoomed out with outdated tiles: evicted at once, without the grace period of 2 s', () async {
      await showAll(p1);
      container.read(_testParams.notifier).set(p2);
      expect(container.read(viewportRenderProvider).tiles, isNotEmpty, reason: 'the old ones stay until the new ones arrive');
      zoomOut();
      expect(container.read(viewportRenderProvider).tiles, isEmpty);
      // Zoomed out with current content: kept for the grace period.
      zoomTo(level);
      await settledTiles(level);
      zoomOut();
      expect(container.read(viewportRenderProvider).tiles, isNotEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('when tiles cover the visible area and a batch is being drawn, coveringBatch gives that batch, for which the preview waits', () async {
      final n = container.read(viewportRenderProvider.notifier);
      await showAll(p1);
      expect(n.coveringBatch, isNull, reason: 'nothing is being drawn');
      container.read(_testParams.notifier).set(p2);
      expect(container.read(viewportRenderProvider).complete, isFalse);
      final batch = n.coveringBatch;
      expect(batch, isNotNull, reason: 'old tiles cover the area while the new batch is drawn');
      await batch;
      await settledTiles(level);
      expect(n.coveringBatch, isNull);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('the output geometry changes: tiles no longer match their places, so all are evicted at once', () async {
      await showAll(p1);
      final cropped = p1.copyWith(
        geometry: p1.geometry.copyWith(crop: const CropBox(x: 0.1, y: 0.1, width: 0.7, height: 0.7)),
      );
      container.read(_testParams.notifier).set(cropped);
      expect(container.read(viewportRenderProvider).tiles, isEmpty);
      final t = await settledTiles(level);
      expect(t, isNotEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('with a history restore', () {
    setUp(() {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 256;
      addTearDown(() {
        TileLayer.debugTileEdge = null;
        TileLayer.debugSingleTileMaxEdge = null;
      });
    });

    /// The zoom that selects output level [level] of [d].
    double zoomOf(EditDocument d, int level) {
      final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
      final out = d.chain.outputSize;
      final view = ViewTransform(outputSize: Size(out.width.toDouble(), out.height.toDouble()), displaySize: kDisplay);
      for (var z = 0.25; z <= 64; z *= 1.25) {
        if (view.displayLod(zoom: z, dpr: dpr) == level) return z;
      }
      fail('no zoom selects LOD $level');
    }

    Future<Map<TileId, ui.Image>> show(EditDocument d, int level) async {
      container.read(_testParams.notifier).set(d);
      container.read(hiResViewportSizeProvider.notifier).set(kDisplay);
      container.read(zoomScaleProvider.notifier).set(zoomOf(d, level));
      return settledTiles(level);
    }

    /// Every tile equals, pixel by pixel, the cold render of the whole level of [d] at its place.
    Future<void> expectCold(Map<TileId, ui.Image> tiles, EditDocument d, int level, String what) async {
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, level);
      final whole = await direct(d, level);
      try {
        final wb = await _rgba(whole);
        for (final e in tiles.entries) {
          final r = layer.rectOf(e.key);
          final tb = await _rgba(e.value);
          var differing = 0;
          for (var y = 0; y < r.height; y++) {
            for (var x = 0; x < r.width; x++) {
              final a = ((r.top + y) * whole.width + r.left + x) * 4, b = (y * r.width + x) * 4;
              if (tb[b] != wb[a] || tb[b + 1] != wb[a + 1] || tb[b + 2] != wb[a + 2]) differing++;
            }
          }
          expect(differing, 0, reason: '$what: ${e.key}');
        }
      } finally {
        whole.dispose();
      }
    }

    test('the visible batch equals the cold render when it is complete, also after the level shown changes', () async {
      final d = historyRestoreDocs(kW, kH)['restore']!;
      for (final level in [1, 0]) {
        final t = await show(d, level);
        expect(t.length, greaterThan(1));
        await expectCold(t, d, level, 'LOD $level');
      }
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('a live stroke opens a session as usual (at the pointer down) and equals the cold render after the commit', () async {
      final d = historyRestoreDocs(kW, kH)['nested']!;
      const level = 1;
      await show(d, level);
      final n = container.read(viewportRenderProvider.notifier);
      final p = n.liveStart(LiveBrushIntent(placeInto(const NodeId('l_hr_a'), const NodeId('c_hr_a'))));
      final s = strokeOf('s_live', const [Vec2(500, 400), Vec2(700, 520), Vec2(900, 560), Vec2(1100, 600)], radius: 60);
      for (var k = 1; k <= s.points.length; k++) {
        // Pass display coordinates too, like the overlay. The trace is drawn in them, and its
        // position does not matter here.
        final part = strokePrefix(s, k);
        const c2d = 0.05;
        n.liveUpdate(
          part,
          display: [for (var j = 0; j < part.points.length; j++) Offset(part.points[j].x * c2d, part.points[j].y * c2d)],
          displayWidth: 2 * part.radius * c2d,
        );
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      for (var i = 0; i < 100 && n.debugLiveSession == null; i++) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(n.debugLiveSession, isNotNull, reason: 'an active history restore: a session opens as usual');
      final fin = strokeCommitted(s);
      n.liveCommit(fin);
      final committed = p.apply(d, fin);
      container.read(_testParams.notifier).set(committed);
      final t = await settledTiles(level);
      for (var i = 0; i < 100 && container.read(viewportRenderProvider).liveTraces.isNotEmpty; i++) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(container.read(viewportRenderProvider).liveTraces, isEmpty, reason: 'the document on screen has the stroke, and the trace is gone');
      expect(identical(container.read(viewportRenderProvider).shownDoc, committed), isTrue);
      await expectCold(t, committed, level, 'after the commit');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}
