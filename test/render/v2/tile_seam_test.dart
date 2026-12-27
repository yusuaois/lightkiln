// Tile seams: renders a document as a whole layer (`DocRenderExecutor.render`) and by tiles
// (`renderTiles`). Also runs on devices:
//   flutter run test/render/v2/tile_seam_test.dart -d windows
//   flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=seam
//
// Every pixel of every tile must be bit-identical to the whole-layer render. What makes this
// possible, and what is checked here:
// - Warp: the shader uses pixel coordinates of the output layer, whatever rectangle is drawn, and
//   interpolates by pixel index of the layer, so its input can be a part of the layer. Two hooks
//   are on: the image warp also gets only the computed input region (`debugCropWarpInput`), and
//   reads outside it output magenta (`debugWarpOutOfBounds`). An input region that is too small
//   shows up as magenta.
// - Grain and analytic masks: position = pixel center · 2^k + tile origin, with the pixel center
//   snapped first. On Impeller FlutterFragCoord is interpolated, so the same pixel drawn by
//   different rectangles differs in the last bits of a float. The whole layer and the tiles are
//   different rectangles, and one group also draws with other tile sizes.
// - Brush coverage: rasterizes only the region used by the requested tiles (translated canvas, same
//   point coordinates) and skips strokes that do not intersect it.
// - Luminance range, local adjustments and raster components read the same tile per pixel.
// - Sharpen: earlier nodes run on tile ⊕ halo. Sharpen samples at fractional positions with its own
//   bilinear filter, whose indices and weights depend only on layer pixel coordinates. It clamps at
//   image edges and reads the halo at tile edges.
//
// The tests use small tiles (`TileLayer.debugTileEdge`), so that an image of 768×512 has more than
// ten; one group uses the real 512.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 768, _h = 512;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Result of comparing the whole layer with the tiles.
class _Diff {
  int pixels = 0, differing = 0, maxDiff = 0, magenta = 0;
  String? first;

  @override
  String toString() =>
      '$differing / $pixels pixels differ, largest difference $maxDiff levels${magenta > 0 ? ', $magenta magenta (read outside the input region)' : ''}'
      '${first == null ? '' : '; first: $first'}';
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final docs = sampleDocs(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 4);
    source = CanonicalSource(image, sourceOf(_w, _h));
    // Test the sample document that uses refine with edge-aware refinement on. The app keeps it
    // off.
    DocGraphBuilder.debugEdgeRefine = true;
  });

  void smallTiles({int edge = 160, int single = 256}) {
    TileLayer.debugTileEdge = edge;
    TileLayer.debugSingleTileMaxEdge = single;
  }

  setUp(smallTiles);

  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    DocRenderExecutor.debugWarpOutOfBounds = false;
    DocRenderExecutor.debugCropWarpInput = false;
  });

  tearDownAll(() {
    image.dispose();
    DocGraphBuilder.debugEdgeRefine = false;
  });

  DocRenderRequest request(EditDocument doc, DocPurpose purpose, int lod, {NodeId? mask, CanonicalSource? src}) =>
      DocRenderRequest(document: doc, purpose: purpose, source: src ?? source, outputLod: lod, maskLocal: mask);

  /// Renders the whole layer at once with the hooks off, like a whole-image render in the app.
  Future<(Uint8List, int, int)> whole(
    EditDocument doc,
    int lod, {
    DocPurpose purpose = DocPurpose.viewport,
    NodeId? mask,
    CanonicalSource? src,
  }) async {
    final r = await DocRenderExecutor(shaders).render(request(doc, purpose, lod, mask: mask, src: src));
    try {
      return (await _bytes(r.image), r.image.width, r.image.height);
    } finally {
      r.dispose();
    }
  }

  /// Renders by tiles, all tiles of the layer without [ids].
  ///
  /// With [strict] the image warp gets only the computed input region, and reads outside it output
  /// magenta.
  Future<Map<TileId, Uint8List>> tiles(
    EditDocument doc,
    int lod, {
    DocPurpose purpose = DocPurpose.viewport,
    NodeId? mask,
    CanonicalSource? src,
    DocRenderExecutor? executor,
    List<TileId>? ids,
    bool strict = true,
  }) async {
    final layer = DocRenderExecutor.outputLayer(doc, purpose, lod);
    final images = <TileId, ui.Image>{};
    DocRenderExecutor.debugWarpOutOfBounds = strict;
    DocRenderExecutor.debugCropWarpInput = strict;
    try {
      final manifest = await (executor ?? DocRenderExecutor(shaders)).renderTiles(
        request(doc, purpose, lod, mask: mask, src: src),
        ids ?? layer.tiles,
        (id, img) => images[id] = img,
      );
      expect(manifest.region, 'tiles:${images.length}/${layer.tiles.length}');
      return {for (final e in images.entries) e.key: await _bytes(e.value)};
    } finally {
      DocRenderExecutor.debugWarpOutOfBounds = false;
      DocRenderExecutor.debugCropWarpInput = false;
      for (final img in images.values) {
        img.dispose();
      }
    }
  }

  _Diff compare((Uint8List, int, int) w, TileLayer layer, Map<TileId, Uint8List> t) {
    final (wb, ww, wh) = w;
    expect((layer.bounds.width, layer.bounds.height), (ww, wh), reason: 'the size of the layer differs from the whole-image render');
    final d = _Diff();
    for (final e in t.entries) {
      final r = layer.rectOf(e.key);
      final tb = e.value;
      expect(tb.length, r.width * r.height * 4, reason: 'the size of ${e.key} is not $r');
      for (var y = 0; y < r.height; y++) {
        for (var x = 0; x < r.width; x++) {
          final a = ((r.top + y) * ww + r.left + x) * 4, b = (y * r.width + x) * 4;
          var m = 0;
          for (var c = 0; c < 4; c++) {
            m = math.max(m, (wb[a + c] - tb[b + c]).abs());
          }
          d.pixels++;
          if (m == 0) continue;
          d.differing++;
          d.maxDiff = math.max(d.maxDiff, m);
          if (tb[b] == 255 && tb[b + 1] == 0 && tb[b + 2] == 255 && tb[b + 3] == 255) d.magenta++;
          d.first ??= '${e.key}, ($x, $y) (in the layer (${r.left + x}, ${r.top + y})): whole layer'
              ' ${wb.sublist(a, a + 4)}, tile ${tb.sublist(b, b + 4)}';
        }
      }
    }
    return d;
  }

  /// Expects the whole layer and all tiles to be bit-identical.
  Future<void> expectIdentical(String what, EditDocument doc, int lod, {DocPurpose purpose = DocPurpose.viewport, NodeId? mask}) async {
    final layer = DocRenderExecutor.outputLayer(doc, purpose, lod);
    expect(layer.isSingle, isFalse, reason: '$what: the layer has a single tile and no seams to test');
    final d = compare(
      await whole(doc, lod, purpose: purpose, mask: mask),
      layer,
      await tiles(doc, lod, purpose: purpose, mask: mask),
    );
    expect(d.pixels, layer.bounds.area, reason: '$what: the tiles do not cover the layer');
    expect(d.differing, 0, reason: '$what LOD $lod (${layer.tiles.length} tiles): $d');
  }

  group('tiles match the whole layer bit for bit: every sample document', () {
    for (final name in docs.keys) {
      test(name, () async {
        for (final k in [0, 1]) {
          await expectIdentical(name, docs[name]!, k);
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    // History restore: a child document computes the snapshot picture on each tile. Covers geometry
    // that is not identity, a snapshot whose retouch and denoise differ from the current ones, a
    // place between other local adjustments, and two levels of nesting.
    final restoring = historyRestoreDocs(_w, _h);
    for (final name in restoring.keys) {
      test('history restore: $name', () async {
        expect(DocGraphBuilder.build(restoring[name]!).nodes.whereType<HistoryApplyNode>(), isNotEmpty);
        for (final k in [0, 1]) {
          await expectIdentical(name, restoring[name]!, k);
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('only some tiles, rendered backwards: the result of a tile does not depend on the others', () async {
      final doc = docs['everything']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final ids = [
        for (final (i, t) in layer.tiles.reversed.indexed)
          if (i.isEven) t,
      ];
      final d = compare(await whole(doc, 0), layer, await tiles(doc, 0, ids: ids));
      expect(d.pixels, greaterThan(0));
      expect(d.differing, 0, reason: '$d');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('also bit-identical without the hooks (the image warp reads the whole layer, as in the app)', () async {
      for (final name in ['everything', 'lens']) {
        final doc = docs[name]!;
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        final d = compare(await whole(doc, 0), layer, await tiles(doc, 0, strict: false));
        expect(d.differing, 0, reason: '$name: $d');
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('mask view by tiles', () {
    for (final name in ['locals', 'everything']) {
      test(name, () async {
        for (final l in docs[name]!.locals) {
          await expectIdentical('$name / ${l.id.value}', docs[name]!, 0, purpose: DocPurpose.maskView, mask: l.id);
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  });

  group('the result does not depend on the tile size (on Impeller FlutterFragCoord is not the exact pixel center)', () {
    // The same pixel is drawn by different rectangles, and so by different triangles: whole layer
    // and tiles of 160, 96 and 224.
    //
    // Grain (position in a hash), analytic masks (in smoothstep), warp (in a matrix) and coverage
    // (in a distance) are all sensitive to the last bits of the position. Snapped to the pixel
    // center, they must be bit-identical.
    for (final name in ['grain', 'locals', 'everything']) {
      test(name, () async {
        final doc = name == 'everything'
            ? docs[name]!.copyWith(develop: docs[name]!.develop.copyWith(grain: docs['grain']!.develop.grain))
            : docs[name]!;
        final w = await whole(doc, 0);
        for (final (edge, single) in [(96, 128), (224, 256)]) {
          smallTiles(edge: edge, single: single);
          final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
          final d = compare(w, layer, await tiles(doc, 0));
          expect(d.differing, 0, reason: '$name, tile $edge: $d');
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  });

  group('brush coverage rasterizes only the region that is used', () {
    EditDocument withStroke(EditDocument doc, Stroke s) => doc.copyWith(
      locals: [
        for (final l in doc.locals)
          l.copyWith(
            components: [
              for (final c in l.components)
                if (c is BrushComponent) c.copyWith(strokes: [...c.strokes, s]) else c,
            ],
          ),
      ],
    );

    test('tiles share one region; rendering again draws nothing; a new stroke draws only itself; undo gives the first result', () async {
      final doc = docs['locals']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final brushStrokes = doc.locals
          .expand((l) => l.components)
          .whereType<BrushComponent>()
          .fold(0, (a, c) => a + c.strokes.length);

      final first = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 1, reason: 'one brush component: all tiles share one region, rasterized once');
      expect(ex.debugStrokesDrawn, brushStrokes);
      expect(ex.debugCoverageWholeFallbacks, 0);
      expect(compare(await whole(doc, 0), layer, first).differing, 0);

      // The same document again: all tiles are cached and nothing is drawn.
      final again = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(ex.debugStrokesDrawn, brushStrokes);
      expect(ex.cache!.putsOf(CacheKind.retouched), 0, reason: 'no retouch layer and no denoise: the canonical layer is the source, no checkpoint');
      expect(compare(await whole(doc, 0), layer, again).differing, 0);

      // Add a small stroke: only this stroke is drawn.
      final s = strokeOf('s_new', [const Vec2(78, 82), const Vec2(84, 76)], radius: 10);
      final doc2 = withStroke(doc, s);
      final t2 = await tiles(doc2, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 1);
      expect(ex.debugStrokesDrawn, brushStrokes + 1, reason: 'only the new stroke is drawn on the last result');
      final d2 = compare(await whole(doc2, 0), layer, t2);
      expect(d2.differing, 0, reason: 'after adding a stroke: $d2');
      expect(compare(await whole(doc, 0), layer, t2).differing, greaterThan(0), reason: 'the new stroke should be visible');

      // Undo to the first document: all tiles are cached and nothing is drawn.
      final t3 = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(ex.debugStrokesDrawn, brushStrokes + 1);
      expect(compare(await whole(doc, 0), layer, t3).differing, 0, reason: 'after undo');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('only some tiles requested: draws only the strokes that intersect the region they use', () async {
      final doc = docs['locals']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      // A corner far from all strokes, which lie around the middle and the upper left. The region
      // used by the bottom right tile has none.
      final corner = layer.tiles.last;
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final t = await tiles(doc, 0, executor: ex, ids: [corner]);
      expect(ex.debugStrokesDrawn, 0, reason: 'no strokes in the region used by this tile');
      // On a tile without strokes this local adjustment is 0 everywhere and does not run at all, so
      // not even an empty coverage is drawn.
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(compare(await whole(doc, 0), layer, t).differing, 0);

      // An executor without a persistent cache takes the same path: two tiles with strokes (both
      // ends of s_b1) share one region, and the corner tile is not a part of it.
      final plain = DocRenderExecutor(shaders);
      TileId at(double x, double y) => layer.tiles.firstWhere((id) {
        final r = layer.rectOf(id);
        return x >= r.left && x < r.right && y >= r.top && y < r.bottom;
      });
      final a = at(_w / 2 - 200, _h / 2 - 60), b = at(_w / 2 + 120, _h / 2 - 40);
      expect(a, isNot(b));
      final t2 = await tiles(doc, 0, executor: plain, ids: [corner, a, b]);
      expect(plain.debugCoverageRegionsDrawn, 1, reason: 'two tiles share one region');
      expect(compare(await whole(doc, 0), layer, t2).differing, 0);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('a stroke that reaches outside the source + straighten (the coverage is larger than the source, with negative tile indices)', () async {
      final base = docs['crop']!;
      final doc = base.copyWith(
        locals: [
          localOf('l_out', [
            BrushComponent(
              id: const NodeId('c_out'),
              strokes: [
                strokeOf('s_o1', [const Vec2(-60, 80), const Vec2(90, 210), const Vec2(300, 260)], radius: 55, hardness: 0.4),
                strokeOf('s_o2', [const Vec2(_w - 40, _h - 30), const Vec2(_w + 70, _h + 50)], radius: 70, hardness: 0.7, opacity: 0.6),
                strokeOf('s_o3', [const Vec2(200, -30), const Vec2(420, 30)], radius: 30, mode: StrokeMode.erase),
              ],
            ),
          ], {'exposure': 1.0}),
        ],
      );
      for (final k in [0, 1]) {
        await expectIdentical('stroke outside the source', doc, k);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('sharpen: every tile reads its input with a halo, bit-identical', () {
    // Radius 1.2 / 2.6 / 3.0 px, a discrete Gaussian with a halo of 4 / 8 / 9 px at LOD 0. At LOD 2
    // the radius is below 1 pixel.
    for (final name in ['sharpen', 'everything']) {
      for (final radius in [1.2, 2.6, 3.0]) {
        test('$name, radius $radius', () async {
          final doc = docs[name]!.copyWith(
            develop: docs[name]!.develop.copyWith(sharpenAmount: 60, sharpenRadius: radius, sharpenMasking: 30),
          );
          for (final k in [0, 1, 2]) {
            final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, k);
            if (layer.isSingle) continue;
            final d = compare(await whole(doc, k), layer, await tiles(doc, k));
            expect(d.differing, 0, reason: '$name LOD $k: $d');
          }
        }, timeout: const Timeout(Duration(minutes: 10)));
      }
    }
  });

  group('extreme geometry', () {
    test('strong perspective + barrel + straighten: tiles without a conservative region read the full coverage and are still bit-identical', () async {
      final base = docs['everything']!;
      final doc = base.copyWith(
        geometry: base.geometry.copyWith(
          perspective: const PerspectiveParams(topLeftX: 0.3, topRightX: -0.3, bottomLeftY: -0.1),
          orient: const OrientGeometry(quarterTurns: 3, straighten: -9),
          crop: CropBox.full,
        ),
      );
      for (final k in [0, 1]) {
        await expectIdentical('strong perspective', doc, k);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('real tile size (512, layer larger than 2048)', () {
    test('2200×1500: local adjustments + grain + straighten', () async {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      const w = 2200, h = 1500;
      final big = await photoLikeSource(w, h, seed: 5);
      addTearDown(big.dispose);
      final src = CanonicalSource(big, sourceOf(w, h));
      final d0 = sampleDocs(w, h);
      final doc = d0['locals']!.copyWith(
        develop: d0['locals']!.develop.copyWith(grain: d0['grain']!.develop.grain),
        geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 2)),
      );
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      expect(layer.isSingle, isFalse);
      // Only some tiles (corners and middle), as drawing all of them is slow on the CPU rasterizer
      // of the host.
      final all = layer.tiles;
      final ids = {all.first, all[all.length ~/ 2], all[all.length ~/ 2 + 1], all.last}.toList();
      final d = compare(await whole(doc, 0, src: src), layer, await tiles(doc, 0, src: src, ids: ids));
      expect(d.pixels, greaterThan(0));
      expect(d.differing, 0, reason: '$d');
    }, timeout: const Timeout(Duration(minutes: 15)));
  });

  group('denoise by region: edges not divisible by 4 and odd region origins (color is solved at low resolution)', () {
    // The low resolution grid of color denoise is anchored at the origin of the layer, and regions
    // round outwards to multiples of f. The edges of a 771×509 source are not multiples of 4, so
    // the last cell has only 3 / 1 valid pixels. Straighten makes warp read a part of its input, so
    // denoise runs by region, and the region origin in the canonical layer can be odd.
    test('771×509, straighten 1.5°, luma + color denoise, LOD 0 / 1', () async {
      const w = 771, h = 509;
      final img = await photoLikeSource(w, h, seed: 11, sensorNoise: 6);
      addTearDown(img.dispose);
      final src = CanonicalSource(img, sourceOf(w, h));
      final doc = EditDocument(
        source: sourceOf(w, h),
        develop: const DevelopParams(denoiseLuma: 50, denoiseColor: 70),
        geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 1.5)),
      );
      for (final k in [0, 1]) {
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, k);
        expect(layer.isSingle, isFalse);
        final ex = DocRenderExecutor(shaders);
        // Request each tile on its own, so that the region is only the warp input of that tile.
        // Requested together they would add up to the whole layer.
        final ref = await whole(doc, k, src: src);
        final t = <TileId, Uint8List>{};
        for (final id in layer.tiles) {
          t.addAll(await tiles(doc, k, src: src, executor: ex, ids: [id]));
        }
        final d = compare(ref, layer, t);
        expect(d.pixels, layer.bounds.area);
        expect(d.differing, 0, reason: 'LOD $k: $d');
        // Denoise did run by region, and some region origins are odd.
        final rects = ex.debugDenoiseRects;
        expect(rects, isNotEmpty);
        expect(rects.any((r) => r.left.isOdd || r.top.isOdd), isTrue, reason: 'denoise regions: $rects');
        ex.cache?.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
