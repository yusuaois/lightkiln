// tile 接缝（§3.1.6 ④，阶段 6 子步骤 c）：同一份文档，整层一次渲染（DocRenderExecutor.render）对
// 按 tile 渲染（renderTiles）。设备上也跑（设备套件的 seam 组）：
//   flutter run test/render/v2/tile_seam_test.dart -d windows
//   flutter run test/device/render_v2_device_suite.dart -d <android 设备> --dart-define=SUITE=seam
//
// 判据：**逐位相同**。每个 tile 的每个像素等于整层渲染在那里的像素（带锐化的也是：子步骤 d 起锐化按
// 层的像素下标自己做双线性，读「tile ⊕ halo」的输入、只画 tile）。
//
// 为什么能逐位相同、这里实际在查什么：
// - warp：shader 用输出层的像素坐标（与画哪个矩形无关），自己按层的像素下标做双线性插值；输入可以
//   只是层的一块。测试里打开两个钩子：图像的 warp 也只拿到算出的那一块输入（debugCropWarpInput），
//   读到这一块之外时输出品红（debugWarpOutOfBounds）。输入区域不够保守的话结果里会出现品红，
//   与整层不同。
// - 颗粒、解析蒙版：位置 = 像素中心·2^k + tile 原点，像素中心先吸附。**Impeller 上 FlutterFragCoord
//   是插值出来的，同一个像素由不同的矩形画时差几个浮点末位**（6b 遗留的第 3 条）：整层和 tile 是不同的
//   矩形，③ 再用两种 tile 尺寸各画一遍，都必须与整层逐位相同。
// - 画笔覆盖率：只光栅化这次请求的 tile 合起来用到的那一块（画布平移、点坐标不变）；与它不相交的
//   笔画不画。
// - 明亮度范围、局部调整、栅格组件：逐像素读同一个 tile。
// - 锐化：tile ⊕ halo 上跑完前面的节点，锐化在小数位置取样（自己做双线性，下标和权重只由层的像素坐标
//   决定），图像边上钳边、tile 边上读 halo。
//
// 测试里把 tile 调小（钩子 TileLayer.debugTileEdge），768×512 的图也分成十几个 tile；⑦ 用真实的 512。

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

/// 整层和各个 tile 的比较结果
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
    // 样例文档里带 refine 的那一份按打开的边缘感知来测（产品里关着）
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

  /// 整层一次渲染（钩子关着：与产品里的整图渲染相同）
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

  /// 按 tile 渲染（[ids] 不给时是这一层的全部 tile）。[strict]：图像的 warp 只拿到算出的输入区域，
  /// 读到区域之外输出品红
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

  /// 整层 对 全部 tile，要求逐位相同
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

    // 恢复历史画面：快照的画面由它的子文档在各个 tile 上算（几何不是恒等、快照的修饰和降噪与当前不同、排在局部
    // 调整中间、两层嵌套）
    final restoring = historyRestoreDocs(_w, _h);
    for (final name in restoring.keys) {
      test('恢复历史画面：$name', () async {
        DocGraphBuilder.historyRestoreEnabled = true;
        addTearDown(() => DocGraphBuilder.historyRestoreEnabled = false);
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
    // 同一个像素由不同的矩形（不同的三角形）画：整层、160 的 tile、96 的 tile、224 的 tile。
    // 颗粒（位置进哈希）、解析蒙版（位置进 smoothstep）、warp（位置进矩阵）、覆盖率（位置进距离）
    // 都对位置的末位敏感；吸附到像素中心之后必须逐位相同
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

      // 同一份文档再来一次：tile 都在缓存里，什么都不画
      final again = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(ex.debugStrokesDrawn, brushStrokes);
      expect(ex.cache!.putsOf(CacheKind.retouched), 0, reason: '没有修饰层和降噪：规范层就是源图，不做检查点');
      expect(compare(await whole(doc, 0), layer, again).differing, 0);

      // 加一小笔：只补画这一笔
      final s = strokeOf('s_new', [const Vec2(78, 82), const Vec2(84, 76)], radius: 10);
      final doc2 = withStroke(doc, s);
      final t2 = await tiles(doc2, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 1);
      expect(ex.debugStrokesDrawn, brushStrokes + 1, reason: '在上一次的结果上只补画新的一笔');
      final d2 = compare(await whole(doc2, 0), layer, t2);
      expect(d2.differing, 0, reason: '加一笔之后：$d2');
      expect(compare(await whole(doc, 0), layer, t2).differing, greaterThan(0), reason: '新的一笔应当看得出来');

      // 撤销：回到原来的文档，tile 都在缓存里，不用画
      final t3 = await tiles(doc, 0, executor: ex);
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(ex.debugStrokesDrawn, brushStrokes + 1);
      expect(compare(await whole(doc, 0), layer, t3).differing, 0, reason: '撤销之后');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('只请求一部分 tile：只画与它们用到的区域相交的笔画', () async {
      final doc = docs['locals']!;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      // 远离所有笔画的一角（笔画都在画面中间偏左上，右下角那个 tile 用到的区域里没有）
      final corner = layer.tiles.last;
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final t = await tiles(doc, 0, executor: ex, ids: [corner]);
      expect(ex.debugStrokesDrawn, 0, reason: '这个 tile 用到的区域里没有笔画');
      // 6i：没有笔画碰到的 tile 上这个局部调整处处为 0，整个不执行——连空白的覆盖率也不画
      expect(ex.debugCoverageRegionsDrawn, 0);
      expect(compare(await whole(doc, 0), layer, t).differing, 0);

      // 不用跨次缓存的执行器走同一条路径：两个有笔画的 tile（s_b1 的两头）合用一块区域，角上那个不参加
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
    // 半径 1.2 / 2.6 / 3.0 px（子步骤 e 起是离散高斯：halo 在 LOD 0 上是 4 / 8 / 9 px）；LOD 2 上半径小于 1 个像素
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
      // 抽一部分 tile（主机上是 CPU 光栅化，全部画完太慢）：四角、中间
      final all = layer.tiles;
      final ids = {all.first, all[all.length ~/ 2], all[all.length ~/ 2 + 1], all.last}.toList();
      final d = compare(await whole(doc, 0, src: src), layer, await tiles(doc, 0, src: src, ids: ids));
      expect(d.pixels, greaterThan(0));
      expect(d.differing, 0, reason: '$d');
    }, timeout: const Timeout(Duration(minutes: 15)));
  });

  group('⑧ 降噪按区域：边长不整除 4、区域原点为奇数（子步骤 e：颜色在低分辨率上求）', () {
    // 颜色降噪的低分辨率网格锚在层的原点，区域按 f 向外取整。771×509 的源图：层的边长不是 4 的倍数（最后一块只有
    // 3 / 1 个有效像素）；拉直让 warp 只读一块输入，降噪按区域画（规范层的区域原点可以是奇数）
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
        // 每个 tile 单独请求：区域只是这个 tile 的 warp 输入（全部一起请求时合起来是整层）
        final ref = await whole(doc, k, src: src);
        final t = <TileId, Uint8List>{};
        for (final id in layer.tiles) {
          t.addAll(await tiles(doc, k, src: src, executor: ex, ids: [id]));
        }
        final d = compare(ref, layer, t);
        expect(d.pixels, layer.bounds.area);
        expect(d.differing, 0, reason: 'LOD $k：$d');
        // 确实是按区域降噪的，而且区域原点有奇数
        final rects = ex.debugDenoiseRects;
        expect(rects, isNotEmpty);
        expect(rects.any((r) => r.left.isOdd || r.top.isOdd), isTrue, reason: '降噪的区域：$rects');
        ex.cache?.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
