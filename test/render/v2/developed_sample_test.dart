// 取样读的画面：局部调整之前、调色之后（DocPurpose.developedSample）。
//
// ① 一小块的平均（只画碰到的 tile，averageOverTiles）≡ 整层渲染上那几个像素的平均，LOD 0、1、2；
//    改局部调整、改锐化不影响它，改曝光影响
// ② 一小块取哪几个像素（ViewportRenderNotifier.samplePatch）
// ③ 带缓存：画面刚渲染完就取，`warp` 和它前面的都不再跑（开着降噪时也是）；有锐化时降噪不再跑；
//    第二次取同一处，什么都不再跑
// 设备上在 test/device/render_v2_device_suite.dart 的 mask 组
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/patch_average.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/render/viewport_render_state.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  // 修饰、调色、镜头 + 透视 + 旋转 + 拉直 + 裁剪、三个局部调整；另加降噪和锐化
  final everything = sampleDocs(kW, kH)['everything']!;
  final full = everything.copyWith(develop: everything.develop.copyWith(denoiseLuma: 40, sharpenAmount: 50));

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 64;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  DocRenderRequest req(EditDocument d, int lod, {DocPurpose purpose = DocPurpose.developedSample}) =>
      DocRenderRequest(document: d, purpose: purpose, source: source, outputLod: lod);
  TileLayer layerOf(EditDocument d, int lod) => DocRenderExecutor.outputLayer(d, DocPurpose.developedSample, lod);

  /// 整层渲染出来的像素
  Future<Uint8List> whole(EditDocument d, int lod) async {
    final r = await DocRenderExecutor(shaders).render(req(d, lod));
    try {
      final layer = layerOf(d, lod);
      expect((r.image.width, r.image.height), (layer.bounds.width, layer.bounds.height));
      return (await r.image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    } finally {
      r.dispose();
    }
  }

  ({double r, double g, double b}) meanOf(Uint8List px, int width, TileRect patch) {
    var r = 0, g = 0, b = 0;
    for (var y = patch.top; y < patch.bottom; y++) {
      for (var x = patch.left; x < patch.right; x++) {
        final o = (y * width + x) * 4;
        r += px[o];
        g += px[o + 1];
        b += px[o + 2];
      }
    }
    final n = 255 * patch.width * patch.height;
    return (r: r / n, g: g / n, b: b / n);
  }

  /// 这一层上要试的几块：一个 tile 的中间、四个 tile 的交点、照片的四个角、跨着右边和下边
  List<TileRect> patchesOf(TileLayer layer) {
    final w = layer.bounds.width, h = layer.bounds.height;
    return [
      const TileRect.fromLTWH(30, 31, 3, 3),
      const TileRect.fromLTWH(62, 62, 4, 4),
      const TileRect.fromLTWH(0, 0, 2, 2),
      TileRect.fromLTWH(w - 2, 0, 2, 2),
      TileRect.fromLTWH(0, h - 2, 2, 2),
      TileRect.fromLTWH(w - 1, h - 1, 1, 1),
      TileRect.fromLTWH(w - 66, h - 3, 5, 3),
    ];
  }

  group('① 一小块的平均 ≡ 整层上那几个像素的平均', () {
    for (final lod in [0, 1, 2]) {
      test('LOD $lod', () async {
        final layer = layerOf(full, lod);
        expect(layer.tiles.length, greaterThan(4));
        final px = await whole(full, lod);
        final ex = DocRenderExecutor(shaders);
        for (final patch in patchesOf(layer)) {
          final got = await averageOverTiles(ex, req(full, lod), layer, patch);
          final want = meanOf(px, layer.bounds.width, patch);
          expect(got, isNotNull, reason: '$patch');
          expect(got!.r, closeTo(want.r, 1e-9), reason: '$patch');
          expect(got.g, closeTo(want.g, 1e-9), reason: '$patch');
          expect(got.b, closeTo(want.b, 1e-9), reason: '$patch');
        }
      });
    }

    test('伸到照片外面的那一部分不算；整块都在外面的没有结果', () async {
      final layer = layerOf(full, 1);
      final px = await whole(full, 1);
      final ex = DocRenderExecutor(shaders);
      final w = layer.bounds.width;
      final got = await averageOverTiles(ex, req(full, 1), layer, TileRect.fromLTWH(w - 2, -3, 9, 5));
      final want = meanOf(px, w, TileRect.fromLTWH(w - 2, 0, 2, 2));
      expect(got!.r, closeTo(want.r, 1e-9));
      expect(got.g, closeTo(want.g, 1e-9));
      expect(got.b, closeTo(want.b, 1e-9));
      expect(await averageOverTiles(ex, req(full, 1), layer, TileRect.fromLTWH(w + 4, 0, 3, 3)), isNull);
    });

    test('它是调色之后、局部调整和锐化之前的：改局部调整、改锐化不变，改曝光变', () async {
      final layer = layerOf(full, 0);
      final ex = DocRenderExecutor(shaders);
      const patch = TileRect.fromLTWH(200, 150, 6, 6);
      Future<({double r, double g, double b})> at(EditDocument d, {DocPurpose purpose = DocPurpose.developedSample}) async {
        expect(layerOf(d, 0).bounds, layer.bounds);
        return (await averageOverTiles(ex, req(d, 0, purpose: purpose), layer, patch))!;
      }

      final base = await at(full);
      final first = full.locals.first;
      expect(await at(full.copyWith(locals: [first.copyWith(amount: first.amount * 0.5), ...full.locals.skip(1)])), base);
      expect(await at(full.copyWith(locals: full.locals.skip(1).toList())), base);
      expect(await at(full.copyWith(develop: full.develop.copyWith(sharpenAmount: 0))), base);
      expect(await at(full.copyWith(develop: full.develop.copyWith(sharpenAmount: 90, sharpenRadius: 2))), base);
      final brighter = await at(full.copyWith(develop: full.develop.copyWith(exposure: full.develop.exposure + 0.7)));
      expect(brighter.g, greaterThan(base.g + 0.02));

      // 一个局部调整都没有时，调色的结果量化不带抖动：每个通道差不到一级
      final plainDoc = full.copyWith(locals: const [], develop: full.develop.copyWith(sharpenAmount: 0));
      final none = await at(plainDoc);
      for (final (a, b) in [(none.r, base.r), (none.g, base.g), (none.b, base.b)]) {
        expect((a - b).abs(), lessThan(1 / 255));
      }
      // 这时最后的画面就是它；有局部调整和锐化时不是
      expect(await at(plainDoc, purpose: DocPurpose.viewport), none);
      final shown = await at(full, purpose: DocPurpose.viewport);
      expect((shown.r - base.r).abs() + (shown.g - base.g).abs() + (shown.b - base.b).abs(), greaterThan(2 / 255));
    });
  });

  group('② 一小块取哪几个像素', () {
    const bounds = TileRect.fromLTWH(0, 0, 1500, 1000);
    TileRect patch(double x, double y, double side, int lod, [TileRect b = bounds]) =>
        ViewportRenderNotifier.samplePatch(ui.Offset(x, y), side, lod, b);

    test('适应窗口：6000 宽的图显示成 1000 宽，3 个逻辑像素 = 18 个 L0 像素；LOD 2 上是 4 × 4', () {
      // 像素 i 的中心在 4i + 2：[2991, 3009) 里有 2994、2998、3002、3006
      expect(patch(3000, 2000, 18, 2), const TileRect(748, 498, 752, 502));
    });
    test('1:1：3 × 3', () {
      expect(patch(100.5, 50.5, 3, 0), const TileRect(99, 49, 102, 52));
      // 点落在四个像素的交点上：左、上那一侧算在内，右、下不算，还是 3 × 3
      expect(patch(100, 50, 3, 0), const TileRect(98, 48, 101, 51));
    });
    test('8:1：3 个逻辑像素不到半个像素，取这一点所在的那一个', () {
      expect(patch(100.5, 50.5, 3 / 8, 0), const TileRect(100, 50, 101, 51));
      expect(patch(100.1, 50.9, 3 / 8, 0), const TileRect(100, 50, 101, 51));
      expect(patch(100.99, 50.01, 0, 0), const TileRect(100, 50, 101, 51));
    });
    test('在照片边上截掉外面的；点在外面时取最近的那个像素', () {
      expect(patch(0.2, 0.2, 3, 0), const TileRect(0, 0, 2, 2));
      expect(patch(1499.8, 999.9, 3, 0), const TileRect(1498, 998, 1500, 1000));
      expect(patch(-50, 10.5, 3, 0), const TileRect(0, 9, 1, 12));
      expect(patch(2000, 2000, 3, 0), const TileRect(1499, 999, 1500, 1000));
      // 像素中心 5990、5994、5998 在 [5990, 6008) 里
      expect(patch(5999, 3999, 18, 2), const TileRect(1497, 997, 1500, 1000));
    });
  });

  group('③ 带缓存：画面刚渲染完就取', () {
    const mid = TileRect.fromLTWH(30, 31, 3, 3), elsewhere = TileRect.fromLTWH(10, 40, 3, 3);
    const cross = TileRect.fromLTWH(62, 126, 4, 4);

    /// 先把 [d] 的画面（LOD [lod] 的全部 tile）渲染进缓存
    Future<DocRenderExecutor> shown(EditDocument d, int lod) async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      await ex.renderTiles(req(d, lod, purpose: DocPurpose.viewport), layerOf(d, lod).tiles, (_, img) => img.dispose());
      return ex;
    }

    /// 取一次，返回这一次各种节点执行的次数（没有执行的不列）
    Future<Map<DocNodeKind, int>> sample(DocRenderExecutor ex, EditDocument d, int lod, TileRect patch) async {
      final before = Map.of(ex.debugNodeRuns);
      final layer = layerOf(d, lod);
      final got = await averageOverTiles(ex, req(d, lod), layer, patch);
      final cold = await averageOverTiles(DocRenderExecutor(shaders), req(d, lod), layer, patch);
      expect(got, cold, reason: '带缓存取到的和不带缓存的不同');
      return {
        for (final k in DocNodeKind.values)
          if ((ex.debugNodeRuns[k] ?? 0) != (before[k] ?? 0)) k: (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0),
      };
    }

    final denoised = everything.copyWith(develop: everything.develop.copyWith(denoiseLuma: 40));
    for (final lod in [0, 1]) {
      test('LOD $lod，没有锐化：只重算调色，几何和它前面的（降噪也是）不再跑；再取同一处什么都不跑', () async {
        for (final d in [everything, denoised]) {
          final ex = await shown(d, lod);
          expect(await sample(ex, d, lod, mid), {DocNodeKind.develop: 1});
          expect(await sample(ex, d, lod, mid), isEmpty);
          expect(await sample(ex, d, lod, elsewhere), isEmpty, reason: '同一块 tile 上的另一处');
          expect(await sample(ex, d, lod, cross), {DocNodeKind.develop: 4});
          expect(await sample(ex, d, lod, cross), isEmpty);
        }
      });

      test('LOD $lod，有锐化：降噪不再跑，几何那一步重跑', () async {
        final ex = await shown(full, lod);
        expect(await sample(ex, full, lod, mid), {
          DocNodeKind.source: 1,
          DocNodeKind.geometryWarp: 1,
          DocNodeKind.develop: 1,
        });
        expect(await sample(ex, full, lod, mid), isEmpty);
        expect(await sample(ex, full, lod, cross), {
          DocNodeKind.source: 1,
          DocNodeKind.geometryWarp: 4,
          DocNodeKind.develop: 4,
        });
        expect(await sample(ex, full, lod, cross), isEmpty);
      });
    }

    test('没有局部调整、没有锐化：画面上的 tile 就是它，什么都不跑', () async {
      final plain = denoised.copyWith(locals: const []);
      final ex = await shown(plain, 0);
      expect(await sample(ex, plain, 0, mid), isEmpty);
      expect(await sample(ex, plain, 0, cross), isEmpty);
    });

    test('画面还没有渲染过：只画碰到的 tile', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final runs = await sample(ex, denoised, 0, cross);
      expect(runs[DocNodeKind.geometryWarp], 4);
      expect(runs[DocNodeKind.develop], 4);
      expect(runs[DocNodeKind.localApply], isNull);
      expect(runs[DocNodeKind.coverageWarp], isNull);
    });
  });
}
