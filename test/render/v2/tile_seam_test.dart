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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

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
      '$differing / $pixels 个像素不同，最大差 $maxDiff 级${magenta > 0 ? '，$magenta 个品红（读到了输入区域之外）' : ''}'
      '${first == null ? '' : '；第一处：$first'}';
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
    expect((layer.bounds.width, layer.bounds.height), (ww, wh), reason: '层的尺寸与整图渲染不同');
    final d = _Diff();
    for (final e in t.entries) {
      final r = layer.rectOf(e.key);
      final tb = e.value;
      expect(tb.length, r.width * r.height * 4, reason: '${e.key} 的尺寸不是 $r');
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
          d.first ??= '${e.key} 的 ($x, $y)（层里 (${r.left + x}, ${r.top + y})）：整层 '
              '${wb.sublist(a, a + 4)}，tile ${tb.sublist(b, b + 4)}';
        }
      }
    }
    return d;
  }

  /// Expects the whole layer and all tiles to be bit-identical.
  Future<void> expectIdentical(String what, EditDocument doc, int lod, {DocPurpose purpose = DocPurpose.viewport, NodeId? mask}) async {
    final layer = DocRenderExecutor.outputLayer(doc, purpose, lod);
    expect(layer.isSingle, isFalse, reason: '$what：这一层只有一个 tile，测不到接缝');
    final d = compare(
      await whole(doc, lod, purpose: purpose, mask: mask),
      layer,
      await tiles(doc, lod, purpose: purpose, mask: mask),
    );
    expect(d.pixels, layer.bounds.area, reason: '$what：tile 没有铺满整层');
    expect(d.differing, 0, reason: '$what LOD $lod（${layer.tiles.length} 个 tile）：$d');
  }

  group('① tile ≡ 整层（逐位）：每份样例文档', () {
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
      test('恢复历史画面：$name', () async {
        expect(DocGraphBuilder.build(restoring[name]!).nodes.whereType<HistoryApplyNode>(), isNotEmpty);
        for (final k in [0, 1]) {
          await expectIdentical(name, restoring[name]!, k);
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('只渲染一部分 tile、倒着渲染：每个 tile 的结果与别的 tile 无关', () async {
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

    test('不开钩子（图像的 warp 读整层，产品里现在的路径）也逐位相同', () async {
      for (final name in ['everything', 'lens']) {
        final doc = docs[name]!;
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        final d = compare(await whole(doc, 0), layer, await tiles(doc, 0, strict: false));
        expect(d.differing, 0, reason: '$name：$d');
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('② 蒙版显示（maskView）按 tile', () {
    for (final name in ['locals', 'everything']) {
      test(name, () async {
        for (final l in docs[name]!.locals) {
          await expectIdentical('$name / ${l.id.value}', docs[name]!, 0, purpose: DocPurpose.maskView, mask: l.id);
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  });

  group('③ 结果与怎么分 tile 无关（Impeller 上 FlutterFragCoord 不是精确的像素中心）', () {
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
          expect(d.differing, 0, reason: '$name，tile $edge：$d');
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  });

  group('④ 画笔覆盖率只光栅化用到的区域', () {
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

    test('各个 tile 合用一块区域；再渲染一次不画；加一笔只补画这一笔；撤销后与原来相同', () async {
      final doc = docs['locals']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final brushStrokes = doc.locals
          .expand((l) => l.components)
          .whereType<BrushComponent>()
          .fold(0, (a, c) => a + c.strokes.length);

      final first = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 1, reason: '一个画笔组件，全部 tile 合用一块区域，只光栅化一次');
      expect(ex.debugStrokesDrawn, brushStrokes);
      expect(ex.debugCoverageWholeFallbacks, 0);
      expect(compare(await whole(doc, 0), layer, first).differing, 0);

      // The same document again: all tiles are cached and nothing is drawn.
      final again = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(ex.debugStrokesDrawn, brushStrokes);
      expect(ex.cache!.putsOf(CacheKind.retouched), 0, reason: '没有修饰层和降噪：规范层就是源图，不做检查点');
      expect(compare(await whole(doc, 0), layer, again).differing, 0);

      // Add a small stroke: only this stroke is drawn.
      final s = strokeOf('s_new', [const Vec2(78, 82), const Vec2(84, 76)], radius: 10);
      final doc2 = withStroke(doc, s);
      final t2 = await tiles(doc2, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 1);
      expect(ex.debugStrokesDrawn, brushStrokes + 1, reason: '在上一次的结果上只补画新的一笔');
      final d2 = compare(await whole(doc2, 0), layer, t2);
      expect(d2.differing, 0, reason: '加一笔之后：$d2');
      expect(compare(await whole(doc, 0), layer, t2).differing, greaterThan(0), reason: '新的一笔应当看得出来');

      // Undo to the first document: all tiles are cached and nothing is drawn.
      final t3 = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(ex.debugStrokesDrawn, brushStrokes + 1);
      expect(compare(await whole(doc, 0), layer, t3).differing, 0, reason: '撤销之后');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('只请求一部分 tile：只画与它们用到的区域相交的笔画', () async {
      final doc = docs['locals']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      // A corner far from all strokes, which lie around the middle and the upper left. The region
      // used by the bottom right tile has none.
      final corner = layer.tiles.last;
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final t = await tiles(doc, 0, executor: ex, ids: [corner]);
      expect(ex.debugStrokesDrawn, 0, reason: '这个 tile 用到的区域里没有笔画');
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
      expect(plain.debugCoverageRegionsDrawn, 1, reason: '两个 tile 合用一块区域');
      expect(compare(await whole(doc, 0), layer, t2).differing, 0);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('伸出源图的笔画 + 拉直（覆盖率的范围比源图大，tile 下标有负的）', () async {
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
        await expectIdentical('伸出源图的笔画', doc, k);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('⑤ 带锐化：每个 tile 读带 halo 的输入，逐位相同', () {
    // Radius 1.2 / 2.6 / 3.0 px, a discrete Gaussian with a halo of 4 / 8 / 9 px at LOD 0. At LOD 2
    // the radius is below 1 pixel.
    for (final name in ['sharpen', 'everything']) {
      for (final radius in [1.2, 2.6, 3.0]) {
        test('$name，半径 $radius', () async {
          final doc = docs[name]!.copyWith(
            develop: docs[name]!.develop.copyWith(sharpenAmount: 60, sharpenRadius: radius, sharpenMasking: 30),
          );
          for (final k in [0, 1, 2]) {
            final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, k);
            if (layer.isSingle) continue;
            final d = compare(await whole(doc, k), layer, await tiles(doc, k));
            expect(d.differing, 0, reason: '$name LOD $k：$d');
          }
        }, timeout: const Timeout(Duration(minutes: 10)));
      }
    }
  });

  group('⑥ 极端几何', () {
    test('强透视 + 桶形 + 拉直：算不出保守区域的 tile 读整幅覆盖率，结果仍逐位相同', () async {
      final base = docs['everything']!;
      final doc = base.copyWith(
        geometry: base.geometry.copyWith(
          perspective: const PerspectiveParams(topLeftX: 0.3, topRightX: -0.3, bottomLeftY: -0.1),
          orient: const OrientGeometry(quarterTurns: 3, straighten: -9),
          crop: CropBox.full,
        ),
      );
      for (final k in [0, 1]) {
        await expectIdentical('强透视', doc, k);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('⑦ 真实的 tile 尺寸（512，层超过 2048）', () {
    test('2200×1500：局部调整 + 颗粒 + 拉直', () async {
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

  group('⑧ 降噪按区域：边长不整除 4、区域原点为奇数（子步骤 e：颜色在低分辨率上求）', () {
    // The low resolution grid of color denoise is anchored at the origin of the layer, and regions
    // round outwards to multiples of f. The edges of a 771×509 source are not multiples of 4, so
    // the last cell has only 3 / 1 valid pixels. Straighten makes warp read a part of its input, so
    // denoise runs by region, and the region origin in the canonical layer can be odd.
    test('771×509，拉直 1.5°，明度 + 颜色降噪，LOD 0 / 1', () async {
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
        expect(d.differing, 0, reason: 'LOD $k：$d');
        // Denoise did run by region, and some region origins are odd.
        final rects = ex.debugDenoiseRects;
        expect(rects, isNotEmpty);
        expect(rects.any((r) => r.left.isOdd || r.top.isOdd), isTrue, reason: '降噪的区域：$rects');
        ex.cache?.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
