// Brush coverage in the render cache: stored by region, looked up by content. Every step matches an
// executor without a cache byte for byte. The cache group of
// test/device/render_v2_device_suite.dart applies the same criteria on devices.
// - The rasterizer continues from the result of the first k strokes (base) and matches painting
//   from scratch.
// - Whole-image renders paint only the strokes they need: 0 when nothing changed, 1 for an appended
//   stroke, fewer than 16 from an anchor after an undo to a state never rendered. A changed stroke
//   redraws only the rectangle it reaches, many changed strokes start from scratch.
// - Tile renders add only the new stroke when a cached region contains the wanted one. For a stroke
//   across an old and a new region after a pan, they paint only the uncovered strip and the new
//   stroke.
// - When the cache has turned over several times, the coverage of the component being painted is
//   still there. That of other components is evicted first, since their masks are cached.
// - Brush components of several local adjustments do not displace each other's coverage on the same
//   rectangle: the version limit and the removal of contained regions apply per component.
// - A region stored after adding a stroke has the same key and pixels as one painted from scratch.
// - History restore: a snapshot component with the same id but another stroke count does not take
//   the place of the one being painted. Its coverage is recorded under the snapshot id.
// - With an old whole-layer version and a newer small region in the cache, the render continues
//   from whichever needs fewer strokes.
// - While an earlier stroke is dragged, every update after the first paints only that stroke and
//   the later ones that touch it.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/render/tiles/tile_key.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return bd!.buffer.asUint8List();
}

/// Random strokes from a fixed seed: random walks with varying hardness, flow, opacity and erasing.
List<Stroke> randomStrokes(int n, {int seed = 7, String prefix = 's', double step = 30}) {
  final rnd = math.Random(seed);
  return [
    for (var i = 0; i < n; i++)
      () {
        var x = rnd.nextDouble() * kW, y = rnd.nextDouble() * kH;
        final pts = <Vec2>[];
        for (var k = 0, m = 3 + rnd.nextInt(40); k < m; k++) {
          pts.add(Vec2(x, y));
          x = (x + (rnd.nextDouble() - 0.5) * step).clamp(0, kW.toDouble());
          y = (y + (rnd.nextDouble() - 0.5) * step).clamp(0, kH.toDouble());
        }
        return strokeOf(
          '${prefix}_$i',
          pts,
          radius: 4 + rnd.nextDouble() * 24,
          hardness: rnd.nextDouble(),
          flow: rnd.nextBool() ? 1 : 0.2 + rnd.nextDouble() * 0.7,
          opacity: rnd.nextInt(4) == 0 ? 0.5 : 1,
          mode: rnd.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
        );
      }(),
  ];
}

void main() {
  late ShaderRegistry shaders;
  late StrokeRasterizer raster;
  late ui.Image image;
  late CanonicalSource source;
  const frame = RasterFrame(ui.Rect.fromLTWH(0, 0, kW * 1.0, kH * 1.0), kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    raster = StrokeRasterizer(shaders);
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
  });
  tearDownAll(() => image.dispose());

  EditDocument docWith(List<Stroke> s, {DocumentGeometry geometry = DocumentGeometry.identity}) => EditDocument(
    source: sourceOf(kW, kH),
    geometry: geometry,
    locals: [
      localOf('l_a', [BrushComponent(id: const NodeId('c_a'), strokes: s)], const {'exposure': 1.2}),
    ],
  );
  DocRenderRequest req(EditDocument d, {int lod = 0}) =>
      DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: source, outputLod: lod);

  test('continuing from the first k strokes matches painting from scratch, byte for byte', () async {
    final strokes = randomStrokes(30);
    final whole = await raster.rasterize(frame, strokes);
    final all = await _pixels(whole);
    whole.dispose();
    for (final k in [1, 7, 16, 29]) {
      final head = await raster.rasterize(frame, strokes.sublist(0, k));
      final rest = await raster.rasterize(frame, strokes.sublist(k), base: head);
      expect(await _pixels(rest), all, reason: 'k = $k');
      head.dispose();
      rest.dispose();
    }
  });

  test('whole-image renders paint only the strokes they need and match an executor without a cache', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    final all = randomStrokes(45);

    /// Renders with the cache, compares with an executor without one, and returns the number of
    /// strokes painted onto coverage canvases.
    Future<int> step(List<Stroke> strokes, {int lod = 0}) async {
      final before = ex.debugStrokesDrawn;
      final a = await ex.render(req(docWith(strokes), lod: lod));
      final b = await DocRenderExecutor(shaders).render(req(docWith(strokes), lod: lod));
      try {
        expect(await _pixels(a.image), await _pixels(b.image), reason: '${strokes.length} strokes');
      } finally {
        a.dispose();
        b.dispose();
      }
      return ex.debugStrokesDrawn - before;
    }

    expect(await step(all.sublist(0, 40)), 40, reason: 'the first time paints from scratch and stores anchor 32 on the way');
    expect(await step(all.sublist(0, 40)), 0, reason: 'nothing changed: the final result hits');
    expect(await step(all.sublist(0, 41)), 1, reason: 'one stroke');
    expect(await step(all.sublist(0, 40)), 0, reason: 'undo to a state that was rendered');
    expect(await step(all.sublist(0, 38)), 6, reason: 'undo to a state never rendered: continues from anchor 32');
    expect(await step(all.sublist(0, 37)), 1, reason: 'undoing another stroke: on the version with 38 strokes, redraws only the rectangle that stroke reaches');
    expect(await step(all.sublist(0, 38)), 0, reason: 'redo to a state that was rendered');
    expect(await step(all.sublist(0, 39)), 1, reason: 'redo to a state never rendered: continues from 38 strokes');
    expect(await step(all.sublist(0, 31)), 4, reason: 'undo to one stroke before anchor 32: on the anchor, redraws only the rectangle that stroke reaches');
    expect(await step(all.sublist(0, 24)), 24, reason: 'many strokes differ and all kept versions are longer: from scratch, storing anchor 16 on the way');
    expect(await step(all.sublist(0, 27)), 3, reason: 'redoing a few strokes: continues from 24');

    // One changed stroke in the middle: redraws only the strokes in the rectangle it reaches.
    final edited = [...all.sublist(0, 27)]..[10] = all[10].copyWith(hardness: 0.1);
    expect(await step(edited), 5);
    // Many changed strokes, early ones among them: nothing can be reused.
    final early = [for (var i = 0; i < 27; i++) i.isEven ? all[i].copyWith(radius: 5) : all[i]];
    expect(await step(early), 27);
    // Equal strokes in other objects, as in a document read again, are recognized by fingerprint
    // and not painted.
    final reloaded = [for (final s in early) s.copyWith()];
    expect(identical(reloaded.first, early.first), isFalse);
    expect(await step(reloaded), 0);
    // Another LOD has another canonical layer, whose coverage is not shared.
    expect(await step(all.sublist(0, 30), lod: 1), 30);

    // The number of versions per rectangle is limited.
    expect(
      ex.cache!.countOf(CacheKind.coverage),
      lessThanOrEqualTo(2 * (TileCache.coverageRecent + TileCache.coverageAnchors)),
    );
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('tiles: a contained region adds one stroke, and a stroke across an old and a new region paints only the strip and itself, not every intersecting stroke', () async {
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 64;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    // With straighten the input regions of the warp are not aligned to a grid: those of neighboring
    // tiles overlap and their bounding box is irregular.
    const geometry = DocumentGeometry(orient: OrientGeometry(straighten: 2));
    final strokes = randomStrokes(60, seed: 11, step: 18);
    final doc = docWith(strokes, geometry: geometry);
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor e, EditDocument d, List<TileId> ids) async {
      final out = <TileId, Uint8List>{};
      final images = <TileId, ui.Image>{};
      await e.renderTiles(req(d), ids, (id, img) => images[id] = img);
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<int> step(String what, EditDocument d, List<TileId> ids) async {
      final before = ex.debugStrokesDrawn;
      final a = await tiles(ex, d, ids);
      final drawn = ex.debugStrokesDrawn - before;
      final b = await tiles(DocRenderExecutor(shaders), d, ids);
      for (final id in ids) {
        expect(a[id], b[id], reason: '$what: $id');
      }
      return drawn;
    }

    List<TileId> block(int ix0, int iy0) => [
      for (var iy = iy0; iy < iy0 + 2; iy++)
        for (var ix = ix0; ix < ix0 + 2; ix++) TileId(TileSpace.output, 0, ix, iy),
    ];
    final v0 = block(1, 1), v1 = block(2, 1);
    final fresh = [for (final t in v1) if (!v0.contains(t)) t];
    expect(layer.tiles.toSet().containsAll({...v0, ...v1}), isTrue);

    final cold = await step('cold', doc, v0);
    expect(cold, greaterThan(5), reason: 'the visible region needs a good number of strokes to make the comparisons below meaningful');
    final pan = await step('pan', doc, fresh);
    expect(pan, greaterThan(0));

    // A short stroke in the middle of a tile of V0: only this tile is drawn again. Its region lies
    // in the first cached region, so only the stroke is added.
    final r0 = layer.rectOf(v0.first);
    final c0 = doc.chain.toCanonical(Vec2((r0.left + r0.right) / 2, (r0.top + r0.bottom) / 2))!;
    final short = strokeOf('short', [c0, Vec2(c0.x + 3, c0.y + 2)], radius: 5);
    final withShort = docWith([...strokes, short], geometry: geometry);
    final keysBefore = await ex.tileKeys(req(doc), layer.tiles);
    final keysAfter = await ex.tileKeys(req(withShort), layer.tiles);
    final touched = [for (final t in layer.tiles) if (keysBefore[t] != keysAfter[t]) t];
    expect(touched, isNotEmpty);
    expect(touched.length, lessThan(layer.tiles.length ~/ 2), reason: 'a short stroke only changes the keys of the tiles it touches: $touched');
    expect(touched, contains(v0.first));
    expect(await step('short stroke', withShort, v0), 1, reason: 'the cached region contains that of this tile: paints only the new stroke');

    // A stroke across V1 (two old tiles + two new ones): no cached region contains that of V1, so
    // it is assembled from two, the uncovered strip in between is painted, then the stroke.
    final r1 = layer.rectOf(v1.first), r2 = layer.rectOf(v1.last);
    final a = doc.chain.toCanonical(Vec2(r1.left + 10.0, (r1.top + r2.bottom) / 2))!;
    final b = doc.chain.toCanonical(Vec2(r2.right - 10.0, (r1.top + r2.bottom) / 2))!;
    final cross = strokeOf('cross', [a, Vec2((a.x + b.x) / 2, (a.y + b.y) / 2 + 4), b], radius: 6);
    final withCross = docWith([...strokes, cross], geometry: geometry);
    // For comparison: the strokes V1 needs without a cache.
    final plain = DocRenderExecutor(shaders);
    await tiles(plain, withCross, v1);
    final scratch = plain.debugStrokesDrawn;
    final drawn = await step('stroke across the old and the new region', withCross, v1);
    expect(drawn, lessThan(scratch), reason: 'assembled from two cached regions: paints only the strokes in the strip and the new one (from scratch: $scratch)');
    expect(drawn, greaterThanOrEqualTo(1));
    // ignore: avoid_print
    print('stroke across the old and the new region: $drawn strokes painted (from scratch $scratch; cold $cold, pan $pan)');

    // Undo the stroke: all tiles were rendered before and hit.
    expect(await step('undo', doc, v1), 0);
    // Paint the same stroke again: the results are still there.
    expect(await step('redo', withCross, v1), 0);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('executor: a new stroke paints only itself and matches an executor without a cache', () async {
    final strokes = randomStrokes(20);
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    for (final (doc, drawn) in [
      (docWith(strokes.sublist(0, 19)), 19),
      (docWith(strokes), 1), // one stroke
      (docWith(strokes.sublist(0, 19)), 0), // undo to a state that was rendered
      (docWith(strokes.sublist(0, 17)), 1), // two more undos to a state never rendered: continues from anchor 16
    ]) {
      final before = ex.debugStrokesDrawn;
      final a = await ex.render(req(doc));
      expect(ex.debugStrokesDrawn - before, drawn);
      final b = await DocRenderExecutor(shaders).render(req(doc));
      expect(await _pixels(a.image), await _pixels(b.image));
      a.dispose();
      b.dispose();
    }
  });

  test('a region stored after adding a stroke to the same cached region has the key and pixels of one painted from scratch', () async {
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 64;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    final strokes = randomStrokes(24, seed: 5, step: 18);
    final extra = strokeOf('extra', const [Vec2(150, 110), Vec2(190, 130), Vec2(230, 118)], radius: 9, hardness: 0.4, flow: 0.6);
    final before = docWith(strokes), after = docWith([...strokes, extra]);
    final layer = DocRenderExecutor.outputLayer(before, DocPurpose.viewport, 0);
    final ids = [
      for (var iy = 1; iy < 3; iy++)
        for (var ix = 1; ix < 4; ix++) TileId(TileSpace.output, 0, ix, iy),
    ];
    expect(layer.tiles.toSet().containsAll(ids), isTrue);
    const local = NodeId('l_a');
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(frame)]);
    final lineage = DocRenderExecutor.coverageLineage(
      before.locals.single.components.single as BrushComponent,
    );

    /// The cached regions of this component that contain the new stroke: rectangle → (key, pixels,
    /// strokes in the region).
    Future<Map<TileRect, (int, Uint8List, List<Stroke>)>> regions(TileCache cache) async {
      final out = <TileRect, (int, Uint8List, List<Stroke>)>{};
      for (final e in cache.coverageRegions(frameKey, lineage)) {
        if (!e.strokes.any((s) => s.id == extra.id)) continue;
        final img = cache.get(CacheKind.coverage, e.key)!;
        out[e.rect] = (e.key, await _pixels(img), e.strokes);
        img.dispose();
      }
      return out;
    }

    // With the cache: prepare 24 strokes, then add stroke 25 on the same region.
    final warm = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(warm.cache!.clear);
    await warm.prewarmCoverage(req(before), ids, local);
    final drawnBefore = warm.debugStrokesDrawn;
    await warm.prewarmCoverage(req(after), ids, local);
    expect(warm.debugStrokesDrawn - drawnBefore, 1, reason: 'only the new stroke is painted on the same region');
    final got = await regions(warm.cache!);
    expect(got, hasLength(1), reason: 'the same region is stored after adding the stroke');

    // For comparison: another cache prepares 25 strokes from scratch.
    final cold = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(cold.cache!.clear);
    await cold.prewarmCoverage(req(after), ids, local);
    final want = await regions(cold.cache!);
    expect(want.keys.toSet(), got.keys.toSet(), reason: 'same rectangle');
    for (final e in got.entries) {
      expect(e.value.$1, want[e.key]!.$1, reason: 'same key');
      expect(e.value.$2, want[e.key]!.$2, reason: 'same pixels');
      // It also matches rasterizing the strokes of this region from scratch.
      expect(e.value.$3.length, greaterThan(3), reason: 'the region needs several strokes');
      final scratch = await raster.rasterize(frame, e.value.$3, region: e.key.toRect());
      expect(e.value.$2, await _pixels(scratch), reason: 'matches rasterizing from scratch');
      scratch.dispose();
    }
  });

  /// Caches a whole-layer version with [old], then a square of side [edge] at the top left that
  /// also has [inTile], then paints the whole layer up to [after].
  ///
  /// Returns the number of strokes painted by the last render, after comparing it with an executor
  /// without a cache.
  Future<int> wholeAfterTile(int edge, List<Stroke> old, List<Stroke> inTile, Stroke after) async {
    TileLayer.debugTileEdge = edge;
    TileLayer.debugSingleTileMaxEdge = edge;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    (await ex.render(req(docWith(old)))).dispose();
    var before = ex.debugStrokesDrawn;
    await ex.renderTiles(
      req(docWith([...old, ...inTile])),
      [const TileId(TileSpace.output, 0, 0, 0)],
      (_, img) => img.dispose(),
    );
    expect(ex.debugStrokesDrawn - before, inTile.length, reason: 'the new strokes are painted only on that region');
    expect(ex.cache!.countOf(CacheKind.coverage), greaterThan(1), reason: 'both the old whole-layer version and the new small region are there');

    final doc = docWith([...old, ...inTile, after]);
    before = ex.debugStrokesDrawn;
    final a = await ex.render(req(doc));
    final drawn = ex.debugStrokesDrawn - before;
    final b = await DocRenderExecutor(shaders).render(req(doc));
    expect(await _pixels(a.image), await _pixels(b.image));
    a.dispose();
    b.dispose();
    return drawn;
  }

  Stroke dot(String id, double x, double y) => strokeOf(id, [Vec2(x, y), Vec2(x + 20, y + 16)], radius: 6);

  // The small region covers less than half of the wanted one, so the rest is too large; or more
  // than half, so assembling works but the strips contain many strokes.
  for (final edge in const [64, 256]) {
    test('an old whole-layer version + a newer region (tile edge $edge): continues from the whole layer, the small region is not in the way', () async {
      expect(await wholeAfterTile(edge, randomStrokes(40), [dot('a', 20, 20)], dot('b', 300, 200)), 2);
    });
  }

  test('the old whole-layer version lacks many strokes and few lie outside the small region: continues from the small region', () async {
    final drawn = await wholeAfterTile(
      256,
      [for (var i = 0; i < 12; i++) dot('l$i', 10.0 + 15 * i, 40), dot('r0', 320, 60), dot('r1', 330, 160)],
      [for (var i = 0; i < 10; i++) dot('n$i', 10.0 + 15 * i, 120)],
      dot('last', 60, 200),
    );
    expect(drawn, 3, reason: 'the two strokes in the strip and the new one');
  });

  for (final (what, at) in const [('last stroke', 149), ('middle stroke', 75), ('first stroke', 0)]) {
    for (final tiled in [false, true]) {
      test('dragging the size of the $what (${tiled ? 'tiles in two batches' : 'whole image'}): paints only it and the later strokes that touch it, never from scratch on release or undo, and every step matches cold', () async {
        TileLayer.debugTileEdge = 128;
        TileLayer.debugSingleTileMaxEdge = tiled ? 128 : null;
        addTearDown(() {
          TileLayer.debugTileEdge = null;
          TileLayer.debugSingleTileMaxEdge = null;
        });
        final ex = DocRenderExecutor(shaders, cache: TileCache());
        addTearDown(ex.cache!.clear);
        final strokes = randomStrokes(150, seed: 21, step: 8);
        Stroke sized(double k) => strokes[at].copyWith(radius: strokes[at].radius * k);
        final ids = DocRenderExecutor.outputLayer(docWith(strokes), DocPurpose.viewport, 0).tiles.toList();

        Future<List<Uint8List>> pixels(DocRenderExecutor e, DocRenderRequest r) async {
          final images = <TileId, ui.Image>{};
          if (tiled) {
            await e.renderTiles(r, ids.take(ids.length ~/ 2).toList(), (id, img) => images[id] = img);
            await e.renderTiles(r, ids.skip(ids.length ~/ 2).toList(), (id, img) => images[id] = img);
          } else {
            images[ids.first] = (await e.render(r)).image;
          }
          final out = [for (final id in ids) if (images[id] case final img?) await _pixels(img)];
          for (final img in images.values) {
            img.dispose();
          }
          return out;
        }

        /// Renders once with that stroke [k] times as large and compares with a cold render.
        /// Returns the number of strokes painted.
        Future<int> step(double k, {bool transient = true}) async {
          final d = docWith([...strokes]..[at] = sized(k));
          final r = DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: source, outputLod: 0, transient: transient);
          final before = ex.debugStrokesDrawn;
          final got = await pixels(ex, r);
          final drawn = ex.debugStrokesDrawn - before;
          expect(got, await pixels(DocRenderExecutor(shaders), r), reason: '$k times as large');
          return drawn;
        }

        // Upper bound for the strokes from [from] on that touch the rectangle this stroke reaches
        // at its largest. It can lie in both batches.
        final most = sized(1.5).bounds!.inflate(8);
        int near(int from) => (tiled ? 2 : 1) * strokes.skip(from).where((s) => s.bounds!.overlaps(most)).length;

        await step(1, transient: false);
        expect(near(0), greaterThan(12), reason: 'enough strokes must touch it, or the comparisons below mean nothing');
        // First update of the drag: stores the strokes before it on a slightly larger rectangle,
        // then paints it and the later ones.
        expect(await step(1.1), lessThan(2 * near(0)));
        for (final k in [1.2, 1.35, 1.5, 1.45]) {
          // When it outgrows the stored region, that region has to grow too.
          expect(await step(k), lessThanOrEqualTo(near(at) + 1), reason: '$k times as large');
        }
        expect(await step(1.45, transient: false), 0, reason: 'release: this last state was painted before');
        expect(await step(0.9, transient: false), lessThanOrEqualTo(near(at) + 1), reason: 'undo');
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  }

  test('after the cache has turned over several times, the coverage of the painted component is still there (a new stroke paints one), that of others is evicted first', () async {
    // One whole-layer image is 384×256×4 = 0.375 MB and the budget holds 10. Every slider change
    // stores a new final result; warp results and masks hit, and coverage is not fetched.
    const one = kW * kH * 4;
    final sa = randomStrokes(20, seed: 31, prefix: 'a'), sb = randomStrokes(20, seed: 32, prefix: 'b');
    final cache = TileCache(budgetBytes: 10 * one, availableMemory: () => null);
    final ex = DocRenderExecutor(shaders, cache: cache);
    addTearDown(cache.clear);
    EditDocument two(List<Stroke> a, List<Stroke> b, double exposure) => EditDocument(
      source: sourceOf(kW, kH),
      develop: DevelopParams(exposure: exposure),
      locals: [
        localOf('l_a', [BrushComponent(id: const NodeId('c_a'), strokes: a)], const {'exposure': 1.2}),
        localOf('l_b', [BrushComponent(id: const NodeId('c_b'), strokes: b)], const {'exposure': -0.8}),
      ],
    );
    Future<int> drawn(EditDocument d) async {
      final before = ex.debugStrokesDrawn;
      final r = await ex.render(req(d));
      final n = ex.debugStrokesDrawn - before;
      final cold = await DocRenderExecutor(shaders).render(req(d));
      expect(await _pixels(r.image), await _pixels(cold.image));
      r.dispose();
      cold.dispose();
      return n;
    }

    // Open the document with 18 strokes in each component, then paint a stroke into a, which
    // becomes the painted component.
    expect(await drawn(two(sa.sublist(0, 18), sb.sublist(0, 18), 0)), 36);
    expect(await drawn(two(sa.sublist(0, 19), sb.sublist(0, 18), 0)), 1);
    // Change the slider many times, so that the cache turns over several times.
    for (var i = 1; i <= 24; i++) {
      expect(await drawn(two(sa.sublist(0, 19), sb.sublist(0, 18), i * 0.05)), 0, reason: 'slider change $i: the masks hit');
    }
    expect(cache.evictions, greaterThan(12), reason: 'the cache did turn over several times');
    // Paint another stroke into a: only this one is painted.
    expect(await drawn(two(sa, sb.sublist(0, 18), 1.2)), 1, reason: 'the coverage of the painted component is still there');
    // Paint a stroke into b: its coverage was evicted, so this paints all 19 strokes. b is the
    // painted component afterwards, and the next stroke paints only one.
    expect(await drawn(two(sa, sb.sublist(0, 19), 1.2)), 19, reason: 'the coverage of the component not being painted is evicted first');
    expect(await drawn(two(sa, sb, 1.2)), 1);
  }, timeout: const Timeout(Duration(minutes: 5)));

  test("several brush components do not displace each other's coverage, and a stroke into any of them paints only one (whole image and tiles)", () async {
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 64;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    const n = 4;
    final sets = [for (var i = 0; i < n; i++) randomStrokes(20, seed: 20 + i, prefix: 'm$i')];
    EditDocument doc(List<List<Stroke>> s) => EditDocument(
      source: sourceOf(kW, kH),
      locals: [
        for (var i = 0; i < n; i++)
          localOf('l_$i', [BrushComponent(id: NodeId('c_$i'), strokes: s[i])], const {'exposure': 0.4}),
      ],
    );
    final base = [for (final s in sets) s.sublist(0, 19)];

    // Whole image.
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    (await ex.render(req(doc(base)))).dispose();
    for (var i = 0; i < n; i++) {
      final next = [...base]..[i] = sets[i];
      final before = ex.debugStrokesDrawn;
      final a = await ex.render(req(doc(next)));
      expect(ex.debugStrokesDrawn - before, 1, reason: 'whole image: a stroke into local adjustment $i');
      final b = await DocRenderExecutor(shaders).render(req(doc(next)));
      expect(await _pixels(a.image), await _pixels(b.image), reason: 'whole image $i');
      a.dispose();
      b.dispose();
    }

    // Tiles: request all tiles of the layer, so that the components share the same region.
    final tx = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(tx.cache!.clear);
    final layer = DocRenderExecutor.outputLayer(doc(base), DocPurpose.viewport, 0);
    final ids = layer.tiles.toList();
    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor e, EditDocument d) async {
      final out = <TileId, Uint8List>{};
      final images = <TileId, ui.Image>{};
      await e.renderTiles(req(d), ids, (id, img) => images[id] = img);
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    await tiles(tx, doc(base));
    for (var i = 0; i < n; i++) {
      final next = [...base]..[i] = sets[i];
      final before = tx.debugStrokesDrawn;
      final a = await tiles(tx, doc(next));
      final drawn = tx.debugStrokesDrawn - before;
      final b = await tiles(DocRenderExecutor(shaders), doc(next));
      for (final id in ids) {
        expect(a[id], b[id], reason: 'tiles $i: $id');
      }
      // Only the tiles this stroke touches are drawn again.
      expect(drawn, 1, reason: 'tiles: a stroke into local adjustment $i');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('history restore: a snapshot component with the same id and another stroke count does not displace the current component being painted', () async {
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 128;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    const snapId = NodeId('h_cov'), comp = NodeId('c_a');
    final mine = randomStrokes(14, seed: 41, prefix: 'a'), theirs = randomStrokes(5, seed: 42, prefix: 'b');
    final snapshot = HistorySnapshot(
      label: 'h',
      at: DateTime.utc(2026, 2, 1),
      fromRevision: 1,
      develop: const DevelopParams(exposure: -0.7),
      locals: [localOf('l_a', [BrushComponent(id: comp, strokes: theirs)], const {'saturation': 50})],
    );
    // The current document has l_a with component c_a, which the brush points at. A history restore
    // covers most of the image, and its snapshot also has an l_a with a c_a of another stroke
    // count.
    EditDocument doc(int n) => EditDocument(
      source: sourceOf(kW, kH),
      locals: [
        localOf('l_a', [BrushComponent(id: comp, strokes: mine.sublist(0, n))], const {'exposure': 1.2}),
        LocalAdjustment(
          id: const NodeId('l_h'),
          components: [
            BrushComponent(
              id: const NodeId('c_h'),
              strokes: [strokeOf('s_h', const [Vec2(40, 60), Vec2(340, 190)], radius: 90)],
            ),
          ],
          effect: const HistoryRestoreEffect(snapId),
        ),
      ],
      snapshots: {snapId: snapshot},
    );
    final cache = TileCache(availableMemory: () => null);
    final ex = DocRenderExecutor(shaders, cache: cache);
    addTearDown(cache.clear);
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(frame)]);
    final current = DocRenderExecutor.coverageLineage(BrushComponent(id: comp, strokes: mine));
    final inSnapshot = DocRenderExecutor.coverageLineage(BrushComponent(id: comp, strokes: theirs), snapshot: snapId);
    expect(inSnapshot, isNot(current));
    List<CachePriority> priorities(int lineage) => [
      for (final r in cache.coverageRegions(frameKey, lineage)) cache.priorityOf(CacheKind.coverage, r.key)!,
    ];
    void expectPainting(String when) {
      expect(priorities(current), isNotEmpty, reason: when);
      expect(priorities(current), everyElement(CachePriority.pinned), reason: '$when: the current c_a is still the painted component');
      for (final r in cache.coverageRegions(frameKey, current)) {
        expect(r.strokes.every((s) => s.id.value.startsWith('a_')), isTrue, reason: '$when: the current c_a has only its own strokes');
      }
      expect(priorities(inSnapshot), isNotEmpty, reason: '$when: c_a of the snapshot sub-graph is recorded under the snapshot id');
      expect(priorities(inSnapshot), everyElement(CachePriority.bulk), reason: when);
      for (final r in cache.coverageRegions(frameKey, inSnapshot)) {
        expect(r.strokes.every((s) => s.id.value.startsWith('b_')), isTrue, reason: when);
      }
    }

    final layer = DocRenderExecutor.outputLayer(doc(12), DocPurpose.viewport, 0);
    final ids = layer.tiles.toList();
    expect(ids.length, greaterThan(1));
    // The brush points at l_a: selecting it prepares its coverage and makes it the painted
    // component.
    await ex.prewarmCoverage(req(doc(12)), ids, const NodeId('l_a'));
    expect(priorities(current), everyElement(CachePriority.pinned));
    Future<Map<TileId, Uint8List>> byTile(DocRenderExecutor e, int n) async {
      final images = <TileId, ui.Image>{};
      await e.renderTiles(req(doc(n)), ids, (id, img) => images[id] = img);
      final out = <TileId, Uint8List>{};
      for (final i in images.entries) {
        out[i.key] = await _pixels(i.value);
        i.value.dispose();
      }
      return out;
    }

    Future<void> expectCold(Map<TileId, Uint8List> got, int n) async {
      expect(got.keys.toSet(), ids.toSet());
      final cold = await byTile(DocRenderExecutor(shaders), n);
      for (final id in ids) {
        expect(listEquals(got[id], cold[id]), isTrue, reason: '$n strokes, ${layer.rectOf(id)} matches the cold render');
      }
    }

    // Render the document with history restore by tiles; c_a in the snapshot sub-graph has 5
    // strokes.
    final first = await byTile(ex, 12);
    expectPainting('after rendering tiles');
    await expectCold(first, 12);
    // Add a stroke to the current c_a and render the whole layer: it is still the painted
    // component.
    final whole = await ex.render(req(doc(13)));
    expectPainting('after rendering the whole layer');
    final cold = await DocRenderExecutor(shaders).render(req(doc(13)));
    expect(listEquals(await _pixels(whole.image), await _pixels(cold.image)), isTrue, reason: 'the whole layer matches the cold render');
    whole.dispose();
    cold.dispose();
    // Add another stroke and render tiles: only this stroke is painted, since the picture of the
    // snapshot is cached.
    final drawn = ex.debugStrokesDrawn;
    final more = await byTile(ex, 14);
    expect(ex.debugStrokesDrawn - drawn, 1, reason: 'the coverage of the painted component is still there');
    expectPainting('after another stroke');
    await expectCold(more, 14);
  }, timeout: const Timeout(Duration(minutes: 10)));
}
