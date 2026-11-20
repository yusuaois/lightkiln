// 比全尺寸粗的规范层上，降噪 = 全尺寸上降噪、再逐级 2×2 缩小到这一层（阶段 6 子步骤 g；6e 的遗留「河面的
// 预览一致性」）。设备上也跑（设备套件的 seam 组）。
//
// ① 第 m 层的底图 ≡ 全尺寸上降噪、再逐级减半（逐位）：m = 1 / 2 / 3，整张图当源图和像素在内存里的源图，
//    块调小（一层跨很多块）；
// ② 拖动途中（transient）的渲染 ≡ 在这一层上直接降噪（改写之前的做法），与缓存里有什么无关；
// ③ 全尺寸降噪只算一次：同一层再渲染、改调色、同一层的 tile 都不重算；改降噪参数才重算；算到一半被取消，
//    下一次从算好的块接着来；
// ④ 按 tile ≡ 整图（降噪 + 修饰 + 几何），带 / 不带缓存；
// ⑤ 跨层更一致：带噪声的图上，LOD 1 / 2 的渲染与「全尺寸渲染再缩小」的差比在这一层上直接降噪小。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

// 奇数边：层级的最后一列 / 行只有一个纹素宽
const int kW = 771, kH = 509;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image full;
  late SourcePixels pixels;
  final info = sourceOf(kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    full = await photoLikeSource(kW, kH, sensorNoise: 0.04);
    pixels = SourcePixels.copyOf(await _bytes(full), kW, kH);
  });
  tearDownAll(() {
    full.dispose();
    pixels.release();
  });
  setUp(() {
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 128;
    DocRenderExecutor.debugSourceBlock = 256;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      DocRenderExecutor.debugSourceBlock = null;
      DocRenderExecutor.debugDenoiseFromFull = true;
    });
  });

  final docs = sampleDocs(kW, kH);
  EditDocument denoised({double luma = 60, double color = 40}) =>
      docs['neutral']!.copyWith(develop: DevelopParams(denoiseLuma: luma, denoiseColor: color));

  CanonicalSource whole() => CanonicalSource(full, info);
  CanonicalSource tiled() => CanonicalSource.fromPixels(pixels, info);

  /// 规范层第 [m] 层的内容（源图 → 降噪 → 修饰层）
  Future<ui.Image> canon(
    DocRenderExecutor ex,
    EditDocument d,
    CanonicalSource s,
    int m, {
    bool transient = false,
  }) async {
    final r = await ex.render(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.historySnapshot,
        source: s,
        canonicalFrame: DocRenderExecutor.levelFrame(info, m),
        transient: transient,
      ),
    );
    return r.image;
  }

  DocRenderRequest view(EditDocument d, CanonicalSource s, int lod, {bool transient = false}) =>
      DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: s, outputLod: lod, transient: transient);

  test('① 第 m 层的底图 ≡ 全尺寸上降噪、再逐级减半（逐位）', () async {
    final d = denoised();
    // 参照：全尺寸的规范层（在全尺寸上降噪），手工逐级减半
    var ref = await canon(DocRenderExecutor(shaders), d, whole(), 0);
    for (var m = 1; m <= 3; m++) {
      final next = await pyramidDown(shaders, ref);
      ref.dispose();
      ref = next;
      final want = await _bytes(ref);
      for (final (label, s) in [('整张图', whole()), ('像素', tiled())]) {
        for (final block in [64, 256, 2048]) {
          DocRenderExecutor.debugSourceBlock = block;
          final got = await canon(DocRenderExecutor(shaders), d, s, m);
          expect((got.width, got.height), (ref.width, ref.height));
          expect(await _bytes(got), want, reason: 'm = $m，$label，块 $block');
          got.dispose();
        }
      }
    }
    ref.dispose();
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('② 拖动途中 ≡ 在这一层上直接降噪；与缓存里有什么无关', () async {
    final d = denoised();
    for (final m in [1, 2]) {
      // 改写之前的做法
      DocRenderExecutor.debugDenoiseFromFull = false;
      final old = await canon(DocRenderExecutor(shaders), d, whole(), m);
      final oldBytes = await _bytes(old);
      old.dispose();
      DocRenderExecutor.debugDenoiseFromFull = true;

      final cache = TileCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final t0 = await canon(ex, d, whole(), m, transient: true);
      expect(await _bytes(t0), oldBytes, reason: 'm = $m：冷的拖动途中的渲染');
      t0.dispose();
      final fin = await canon(ex, d, whole(), m);
      final finBytes = await _bytes(fin);
      expect(finBytes, isNot(oldBytes), reason: '两种做法的像素不同');
      fin.dispose();
      // 正式的结果已经在缓存里：拖动途中的渲染仍然是它自己的做法
      final t1 = await canon(ex, d, whole(), m, transient: true);
      expect(await _bytes(t1), oldBytes, reason: 'm = $m：缓存里有正式的结果之后');
      t1.dispose();
      final fin2 = await canon(ex, d, whole(), m);
      expect(await _bytes(fin2), finBytes);
      fin2.dispose();
      cache.clear();
    }
    // 规范层就是全尺寸：没有区别
    final a = await canon(DocRenderExecutor(shaders), d, whole(), 0);
    final b = await canon(DocRenderExecutor(shaders), d, whole(), 0, transient: true);
    expect(await _bytes(a), await _bytes(b));
    a.dispose();
    b.dispose();
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('③ 全尺寸降噪只算一次；改降噪参数才重算；取消之后从算好的块接着来', () async {
    final d = denoised();
    final cache = TileCache();
    final ex = DocRenderExecutor(shaders, cache: cache);
    addTearDown(cache.clear);
    const lod = 1;
    final blocks = ((kW + 255) ~/ 256) * ((kH + 255) ~/ 256);

    Future<int> run(Future<void> Function() body) async {
      final before = ex.debugFullDenoiseBlocks;
      await body();
      return ex.debugFullDenoiseBlocks - before;
    }

    expect(await run(() async => (await ex.render(view(d, whole(), lod))).dispose()), blocks, reason: '第一次：每块一次');
    expect(await run(() async => (await ex.render(view(d, whole(), lod))).dispose()), 0, reason: '再渲染一次');
    final graded = d.copyWith(develop: d.develop.copyWith(exposure: 0.4));
    expect(await run(() async => (await ex.render(view(graded, whole(), lod))).dispose()), 0, reason: '改调色');
    // 同一层的 tile（几何不插值：读的规范层也是第 1 层）
    final layer = DocRenderExecutor.outputLayer(graded, DocPurpose.viewport, lod);
    expect(
      await run(() => ex.renderTiles(view(graded, whole(), lod), layer.tiles, (_, img) => img.dispose())),
      0,
      reason: '同一层的 tile 用整图渲染留下的底图',
    );
    // 改降噪参数：重算
    final stronger = d.copyWith(develop: d.develop.copyWith(denoiseLuma: 80));
    expect(await run(() async => (await ex.render(view(stronger, whole(), lod))).dispose()), blocks);

    // 算到一半取消：算好的块留着，下一次只算剩下的
    final other = d.copyWith(develop: d.develop.copyWith(denoiseLuma: 35));
    final start = ex.debugFullDenoiseBlocks;
    final partial = await run(() async {
      try {
        final r = await ex.render(
          DocRenderRequest(
            document: other,
            purpose: DocPurpose.viewport,
            source: whole(),
            outputLod: lod,
            isCancelled: () => ex.debugFullDenoiseBlocks - start >= 3,
          ),
        );
        r.dispose();
        fail('应当被取消');
      } on DocRenderCancelled {
        // 预期
      }
    });
    expect(partial, inExclusiveRange(0, blocks));
    final rest = await run(() async => (await ex.render(view(other, whole(), lod))).dispose());
    expect(partial + rest, blocks, reason: '取消之前算好的 $partial 块没有重算');
    // 结果与没被打断过的相同
    final a = await ex.render(view(other, whole(), lod));
    final b = await DocRenderExecutor(shaders).render(view(other, whole(), lod));
    expect(await _bytes(a.image), await _bytes(b.image));
    a.dispose();
    b.dispose();
    expect(ex.debugRunsOf(DocNodeKind.denoise), greaterThan(0));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('④ 按 tile ≡ 整图（降噪 + 修饰 + 几何），带 / 不带缓存', () async {
    const noise = DevelopParams(denoiseLuma: 55, denoiseColor: 50);
    final cases = {
      'everything': docs['everything']!,
      'retouch + 降噪': docs['retouch']!.copyWith(develop: noise),
      'lens + 降噪': docs['lens']!.copyWith(develop: noise),
      'crop + 降噪': docs['crop']!.copyWith(develop: noise),
    };
    for (final e in cases.entries) {
      for (final lod in [1, 2]) {
        final d = e.value;
        final ref = await DocRenderExecutor(shaders).render(view(d, whole(), lod));
        final refBytes = await _bytes(ref.image);
        final rw = ref.image.width;
        ref.dispose();
        final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
        for (final (label, s) in [('整张图', whole()), ('像素', tiled())]) {
          for (final cached in [false, true]) {
            final cache = cached ? TileCache() : null;
            final ex = DocRenderExecutor(shaders, cache: cache);
            // 一次一个 tile（每次要的规范层区域都不一样）、再全部
            for (final batch in [
              for (final id in layer.tiles) [id],
              layer.tiles.toList(),
            ]) {
              final images = <TileId, ui.Image>{};
              await ex.renderTiles(view(d, s, lod), batch, (id, img) => images[id] = img);
              for (final t in images.entries) {
                final r = layer.rectOf(t.key);
                final tb = await _bytes(t.value);
                for (var y = 0; y < r.height; y++) {
                  final a = ((r.top + y) * rw + r.left) * 4, b = y * r.width * 4;
                  expect(
                    tb.sublist(b, b + r.width * 4),
                    refBytes.sublist(a, a + r.width * 4),
                    reason: '${e.key} LOD $lod $label 缓存 $cached：${t.key} 第 $y 行',
                  );
                }
                t.value.dispose();
              }
            }
            cache?.clear();
          }
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 15)));

  test('⑤ 跨层更一致：与「全尺寸渲染再缩小」的差比在这一层上直接降噪小', () async {
    // 边长是 4 的倍数：输出层的像素与规范层的像素一一对应（奇数边长时输出层要重采样，比不出降噪的差别）
    const w = 768, h = 512;
    final src = await photoLikeSource(w, h, sensorNoise: 0.04);
    addTearDown(src.dispose);
    final evenInfo = sourceOf(w, h);
    final d = sampleDocs(w, h)['neutral']!.copyWith(develop: const DevelopParams(denoiseLuma: 70));
    CanonicalSource whole() => CanonicalSource(src, evenInfo);
    var ref = (await DocRenderExecutor(shaders).render(view(d, whole(), 0))).image;
    for (final lod in [1, 2]) {
      final next = await pyramidDown(shaders, ref);
      ref.dispose();
      ref = next;
      final want = await _bytes(ref);
      Future<double> meanAbs() async {
        final r = await DocRenderExecutor(shaders).render(view(d, whole(), lod));
        final got = await _bytes(r.image);
        r.dispose();
        expect(got.length, want.length);
        var sum = 0;
        for (var i = 0; i < got.length; i++) {
          sum += (got[i] - want[i]).abs();
        }
        return sum / got.length;
      }

      DocRenderExecutor.debugDenoiseFromFull = false;
      final before = await meanAbs();
      DocRenderExecutor.debugDenoiseFromFull = true;
      final after = await meanAbs();
      // ignore: avoid_print
      print('LOD $lod：与全尺寸渲染再缩小的平均差 在这一层上降噪 ${before.toStringAsFixed(3)} 级 → 从全尺寸缩小 ${after.toStringAsFixed(3)} 级');
      expect(after, lessThan(before * 0.5), reason: 'LOD $lod');
      expect(after, lessThan(0.6), reason: 'LOD $lod：只剩调色等节点在两层上的舍入');
    }
    ref.dispose();
  }, timeout: const Timeout(Duration(minutes: 5)));
}
