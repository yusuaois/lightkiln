// 画笔覆盖率在渲染缓存里的存取（阶段 6 子步骤 g：按区域存、按内容查；取代 5c 的 CoverageCache）：
// ① 光栅化器从前 k 笔的结果接着画（base），与从头画逐字节相同；
// ② 整图渲染（预览）只补画需要的笔画：没变 0 笔（最终结果直接命中），末尾加一笔 1 笔，撤销到没有渲染过的
//    状态时从锚点补画（< 16 笔），改了一笔只重画它够得到的矩形，改了很多笔从头画；
// ③ 按 tile 渲染：缓存的区域包住要的区域时只补画新的一笔；平移之后跨着新旧两块区域画一笔，只补画
//    两块之间没有盖住的条带和新的一笔，不把相交的笔画全部重画；
// ⑤ 缓存转了几轮（改了很多次滑块，每次放进新的最终结果）之后，正在画的那个组件的覆盖率还在，再画一笔仍然
//    只补画一笔；没有在画的组件的覆盖率先被淘汰（它的蒙版还在，用不上覆盖率）；
// ⑥ 几个局部调整各有画笔组件：它们在同一层、同一个矩形上的覆盖率互不挤占（版本数的上限、「被包住的小块去掉」
//    都按组件算），给哪一个画一笔都只补画一笔——整图和按 tile 都是；
// ⑦ 在缓存的同一块上补画一笔之后存回去的那一块：键和像素与从头画的相同；
// ⑧ 恢复历史画面：快照里有与当前文档里正在画的组件同 id、笔画数不同的组件，渲染时正在画的还是当前的那个，快照
//    子图里那个组件的覆盖率记在带快照 id 的那一份下；
// ⑨ 缓存里既有整幅的旧版本、又有一块比它新的小块：从哪一块接着画的笔画少就用哪一块；
// ⑩ 拖着改画好的一笔：只重画它够得到的矩形，拖起来之后每次只画它和它后面碰得到的几笔；
// 每一步的结果都与不带缓存的执行器逐字节相同。
// 设备上（Impeller）同样的判据在 test/device/render_v2_device_suite.dart 的 cache 组
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/render/tiles/tile_key.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return bd!.buffer.asUint8List();
}

/// 固定种子的随机笔画：随机游走，软硬、流量、不透明度、擦除都有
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

  test('① 从前 k 笔的结果接着画 = 从头画（逐字节）', () async {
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

  test('② 整图渲染：只补画需要的笔画，结果与不带缓存的执行器相同', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    final all = randomStrokes(45);

    /// 带缓存渲染一次，与不带缓存的比；返回这一次往覆盖率画布上画了几笔
    Future<int> step(List<Stroke> strokes, {int lod = 0}) async {
      final before = ex.debugStrokesDrawn;
      final a = await ex.render(req(docWith(strokes), lod: lod));
      final b = await DocRenderExecutor(shaders).render(req(docWith(strokes), lod: lod));
      try {
        expect(await _pixels(a.image), await _pixels(b.image), reason: '${strokes.length} 笔');
      } finally {
        a.dispose();
        b.dispose();
      }
      return ex.debugStrokesDrawn - before;
    }

    expect(await step(all.sublist(0, 40)), 40, reason: '第一次从头画（途中存锚点 32）');
    expect(await step(all.sublist(0, 40)), 0, reason: '没变：最终结果直接命中');
    expect(await step(all.sublist(0, 41)), 1, reason: '画一笔');
    expect(await step(all.sublist(0, 40)), 0, reason: '撤销：这个状态渲染过');
    expect(await step(all.sublist(0, 38)), 6, reason: '撤销到没渲染过的状态：从锚点 32 补画');
    expect(await step(all.sublist(0, 37)), 1, reason: '再撤销一笔：在 38 笔的版本上只重画那一笔够得到的矩形');
    expect(await step(all.sublist(0, 38)), 0, reason: '重做：渲染过');
    expect(await step(all.sublist(0, 39)), 1, reason: '重做到没渲染过的状态：从 38 笔接着画');
    expect(await step(all.sublist(0, 31)), 4, reason: '撤销到锚点 32 的前一笔：在锚点上只重画那一笔够得到的矩形');
    expect(await step(all.sublist(0, 24)), 24, reason: '差得多、留着的版本都更长：从头画（途中存锚点 16）');
    expect(await step(all.sublist(0, 27)), 3, reason: '重做几笔：从 24 笔接着画');

    // 改了中间一笔：只重画它够得到的矩形里的
    final edited = [...all.sublist(0, 27)]..[10] = all[10].copyWith(hardness: 0.1);
    expect(await step(edited), 5);
    // 换了很多笔，前面几笔也换了：没有可用的
    final early = [for (var i = 0; i < 27; i++) i.isEven ? all[i].copyWith(radius: 5) : all[i]];
    expect(await step(early), 27);
    // 内容相同、对象不同的笔画（重新读进来的文档）：按指纹认得出来，不用画
    final reloaded = [for (final s in early) s.copyWith()];
    expect(identical(reloaded.first, early.first), isFalse);
    expect(await step(reloaded), 0);
    // 另一个 LOD（规范层不同）：不用别的层的覆盖率
    expect(await step(all.sublist(0, 30), lod: 1), 30);

    // 同一个矩形的版本数有上限
    expect(
      ex.cache!.countOf(CacheKind.coverage),
      lessThanOrEqualTo(2 * (TileCache.coverageRecent + TileCache.coverageAnchors)),
    );
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('③ 按 tile：包住时只补画一笔；跨着新旧两块区域画一笔只补画条带，不重画相交的笔画', () async {
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 64;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    // 拉直：warp 的输入区域不是整齐的格子，相邻 tile 的区域互相重叠、合起来的外包也不规整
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
        expect(a[id], b[id], reason: '$what：$id');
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

    final cold = await step('冷', doc, v0);
    expect(cold, greaterThan(5), reason: '可见区域里要有不少笔画，下面的比较才有意义');
    final pan = await step('平移', doc, fresh);
    expect(pan, greaterThan(0));

    // 落在 V0 的一个 tile 正中的短笔画：只有这个 tile 重画；它的区域在第一次那一块里 → 只补画这一笔
    final r0 = layer.rectOf(v0.first);
    final c0 = doc.chain.toCanonical(Vec2((r0.left + r0.right) / 2, (r0.top + r0.bottom) / 2))!;
    final short = strokeOf('short', [c0, Vec2(c0.x + 3, c0.y + 2)], radius: 5);
    final withShort = docWith([...strokes, short], geometry: geometry);
    final keysBefore = await ex.tileKeys(req(doc), layer.tiles);
    final keysAfter = await ex.tileKeys(req(withShort), layer.tiles);
    final touched = [for (final t in layer.tiles) if (keysBefore[t] != keysAfter[t]) t];
    expect(touched, isNotEmpty);
    expect(touched.length, lessThan(layer.tiles.length ~/ 2), reason: '短笔画只让它碰到的 tile 的键变：$touched');
    expect(touched, contains(v0.first));
    expect(await step('短笔画', withShort, v0), 1, reason: '缓存的区域包住这个 tile 的区域：只补画新的一笔');

    // 横穿 V1（两个旧 tile + 两个新 tile）的一笔：V1 的区域不在任何一块缓存的区域里，由两块拼起来、
    // 补画中间没盖住的条带，再画这一笔
    final r1 = layer.rectOf(v1.first), r2 = layer.rectOf(v1.last);
    final a = doc.chain.toCanonical(Vec2(r1.left + 10.0, (r1.top + r2.bottom) / 2))!;
    final b = doc.chain.toCanonical(Vec2(r2.right - 10.0, (r1.top + r2.bottom) / 2))!;
    final cross = strokeOf('cross', [a, Vec2((a.x + b.x) / 2, (a.y + b.y) / 2 + 4), b], radius: 6);
    final withCross = docWith([...strokes, cross], geometry: geometry);
    // 对照：不带缓存时 V1 这一块要画多少笔
    final plain = DocRenderExecutor(shaders);
    await tiles(plain, withCross, v1);
    final scratch = plain.debugStrokesDrawn;
    final drawn = await step('跨新旧区域的一笔', withCross, v1);
    expect(drawn, lessThan(scratch), reason: '从缓存的两块拼：只画条带里的笔画和新的一笔（从头画是 $scratch 笔）');
    expect(drawn, greaterThanOrEqualTo(1));
    // ignore: avoid_print
    print('跨新旧区域的一笔：画了 $drawn 笔（从头画 $scratch 笔；冷 $cold，平移 $pan）');

    // 撤销这一笔：tile 都渲染过，直接命中
    expect(await step('撤销', doc, v1), 0);
    // 再画同样的一笔：结果还在
    expect(await step('重做', withCross, v1), 0);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('④ 执行器：画一笔只补画这一笔，结果与不带缓存的执行器相同', () async {
    final strokes = randomStrokes(20);
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    for (final (doc, drawn) in [
      (docWith(strokes.sublist(0, 19)), 19),
      (docWith(strokes), 1), // 画一笔
      (docWith(strokes.sublist(0, 19)), 0), // 撤销：这个状态渲染过
      (docWith(strokes.sublist(0, 17)), 1), // 再撤销两步（没渲染过）：从锚点 16 补画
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

  test('⑦ 在缓存的同一块上补画一笔之后存回去的那一块：键和像素 ≡ 从头画的', () async {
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

    /// 缓存里这个组件画了新的那一笔的各块：矩形 → (键, 像素, 这一块里的笔画)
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

    // 带缓存：先备 24 笔的，再在同一块上补画第 25 笔
    final warm = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(warm.cache!.clear);
    await warm.prewarmCoverage(req(before), ids, local);
    final drawnBefore = warm.debugStrokesDrawn;
    await warm.prewarmCoverage(req(after), ids, local);
    expect(warm.debugStrokesDrawn - drawnBefore, 1, reason: '同一块上只补画新的一笔');
    final got = await regions(warm.cache!);
    expect(got, hasLength(1), reason: '补画之后存回去的是同一块');

    // 对照：另一份缓存直接备 25 笔的（从头画）
    final cold = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(cold.cache!.clear);
    await cold.prewarmCoverage(req(after), ids, local);
    final want = await regions(cold.cache!);
    expect(want.keys.toSet(), got.keys.toSet(), reason: '矩形相同');
    for (final e in got.entries) {
      expect(e.value.$1, want[e.key]!.$1, reason: '键相同');
      expect(e.value.$2, want[e.key]!.$2, reason: '像素相同');
      // 也 ≡ 光栅化器在这一块上从头画这一块里的笔画
      expect(e.value.$3.length, greaterThan(3), reason: '这一块里要有好几笔');
      final scratch = await raster.rasterize(frame, e.value.$3, region: e.key.toRect());
      expect(e.value.$2, await _pixels(scratch), reason: '≡ 从头光栅化');
      scratch.dispose();
    }
  });

  /// 缓存里先有整幅画了 [old] 的一版，再有左上角 [edge] 见方的一块多画了 [inTile]；然后整幅画到 [after] 为止。
  /// 返回最后这一次画了几笔，结果与不带缓存的执行器比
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
    expect(ex.debugStrokesDrawn - before, inTile.length, reason: '新的几笔只画在那一块上');
    expect(ex.cache!.countOf(CacheKind.coverage), greaterThan(1), reason: '整幅的旧版本和新的小块都在');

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

  // 小块盖住要的一小半：剩下的太大；一大半：拼得起来，但剩下的条带里笔画多
  for (final edge in const [64, 256]) {
    test('⑨ 整幅的旧版本 + 比它新的一块（tile 边长 $edge）：从整幅的接着画，不被小块挡住', () async {
      expect(await wholeAfterTile(edge, randomStrokes(40), [dot('a', 20, 20)], dot('b', 300, 200)), 2);
    });
  }

  test('⑨ 整幅的旧版本缺得多、小块之外笔画少：从小块接着画', () async {
    final drawn = await wholeAfterTile(
      256,
      [for (var i = 0; i < 12; i++) dot('l$i', 10.0 + 15 * i, 40), dot('r0', 320, 60), dot('r1', 330, 160)],
      [for (var i = 0; i < 10; i++) dot('n$i', 10.0 + 15 * i, 120)],
      dot('last', 60, 200),
    );
    expect(drawn, 3, reason: '条带里的两笔和新的一笔');
  });

  for (final (what, at) in const [('最后一笔', 149), ('中间一笔', 75), ('第一笔', 0)]) {
    for (final tiled in [false, true]) {
      test('⑩ 拖着改$what的大小（${tiled ? 'tile 分两批' : '整图'}）：只画它和它后面碰得到的几笔，松手、撤销也不从头画，每一步 ≡ 冷渲染', () async {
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

        /// 那一笔是 [k] 倍大时渲染一次，与冷渲染比；返回画了几笔
        Future<int> step(double k, {bool transient = true}) async {
          final d = docWith([...strokes]..[at] = sized(k));
          final r = DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: source, outputLod: 0, transient: transient);
          final before = ex.debugStrokesDrawn;
          final got = await pixels(ex, r);
          final drawn = ex.debugStrokesDrawn - before;
          expect(got, await pixels(DocRenderExecutor(shaders), r), reason: '$k 倍');
          return drawn;
        }

        // 从 [from] 起，有几笔碰得到这一笔最大时够得到的矩形（只会多算）。它可以跨着两批
        final most = sized(1.5).bounds!.inflate(8);
        int near(int from) => (tiled ? 2 : 1) * strokes.skip(from).where((s) => s.bounds!.overlaps(most)).length;

        await step(1, transient: false);
        expect(near(0), greaterThan(12), reason: '碰得到它的笔画要够多，下面的比较才有意义');
        // 拖起来的第一次：它前面的在那一带另存一块（比矩形大一圈），再画它和后面的
        expect(await step(1.1), lessThan(2 * near(0)));
        for (final k in [1.2, 1.35, 1.5, 1.45]) {
          // 变大到另存的那一块盖不住时，那一块要往外补
          expect(await step(k), lessThanOrEqualTo(near(at) + 1), reason: '$k 倍');
        }
        expect(await step(1.45, transient: false), 0, reason: '松手：最后这个状态画过');
        expect(await step(0.9, transient: false), lessThanOrEqualTo(near(at) + 1), reason: '撤销');
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  }

  test('⑤ 缓存转了几轮之后：正在画的组件的覆盖率还在（再画一笔只补画一笔），没在画的先淘汰', () async {
    // 整层的一张图 384×256×4 = 0.375 MB；预算放得下 10 张。改一次滑块放进一张新的最终结果，`warp` 的结果和
    // 蒙版命中、覆盖率不会被取用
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

    // 打开：两个组件各 18 笔；给 a 画一笔（a 成为正在画的组件）
    expect(await drawn(two(sa.sublist(0, 18), sb.sublist(0, 18), 0)), 36);
    expect(await drawn(two(sa.sublist(0, 19), sb.sublist(0, 18), 0)), 1);
    // 改很多次滑块：缓存转了几轮
    for (var i = 1; i <= 24; i++) {
      expect(await drawn(two(sa.sublist(0, 19), sb.sublist(0, 18), i * 0.05)), 0, reason: '第 $i 次改滑块：蒙版命中');
    }
    expect(cache.evictions, greaterThan(12), reason: '缓存确实转了几轮');
    // 再给 a 画一笔：只补画这一笔
    expect(await drawn(two(sa, sb.sublist(0, 18), 1.2)), 1, reason: '正在画的组件的覆盖率还在');
    // 给 b 画一笔：它的覆盖率早被淘汰了，这一次从头画（19 笔）；之后 b 是正在画的，再画一笔只补一笔
    expect(await drawn(two(sa, sb.sublist(0, 19), 1.2)), 19, reason: '没在画的组件的覆盖率先淘汰');
    expect(await drawn(two(sa, sb, 1.2)), 1);
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('⑥ 几个画笔组件：覆盖率互不挤占，给哪一个画一笔都只补画一笔（整图、按 tile）', () async {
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

    // 整图
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    (await ex.render(req(doc(base)))).dispose();
    for (var i = 0; i < n; i++) {
      final next = [...base]..[i] = sets[i];
      final before = ex.debugStrokesDrawn;
      final a = await ex.render(req(doc(next)));
      expect(ex.debugStrokesDrawn - before, 1, reason: '整图：给第 $i 个局部调整画一笔');
      final b = await DocRenderExecutor(shaders).render(req(doc(next)));
      expect(await _pixels(a.image), await _pixels(b.image), reason: '整图 $i');
      a.dispose();
      b.dispose();
    }

    // 按 tile：整层的 tile 一起要（各个组件的区域是同一块）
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
        expect(a[id], b[id], reason: '按 tile $i：$id');
      }
      // 只有这一笔碰到的 tile 重画；它们合起来的区域不一定在第一次那一块里（那时是整层），所以是 1 笔
      expect(drawn, 1, reason: '按 tile：给第 $i 个局部调整画一笔');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('⑧ 恢复历史画面：快照里同 id、笔画数不同的组件不把当前文档里正在画的组件挤下来', () async {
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
    // 当前文档：画笔指着的 l_a（组件 c_a）；恢复历史画面盖住大半幅，快照里的 l_a 也有一个 c_a（笔画数不同）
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
      expect(priorities(current), everyElement(CachePriority.pinned), reason: '$when：正在画的还是当前的 c_a');
      for (final r in cache.coverageRegions(frameKey, current)) {
        expect(r.strokes.every((s) => s.id.value.startsWith('a_')), isTrue, reason: '$when：当前的 c_a 那里只有它自己的笔画');
      }
      expect(priorities(inSnapshot), isNotEmpty, reason: '$when：快照子图里的 c_a 记在带快照 id 的那一份下');
      expect(priorities(inSnapshot), everyElement(CachePriority.bulk), reason: when);
      for (final r in cache.coverageRegions(frameKey, inSnapshot)) {
        expect(r.strokes.every((s) => s.id.value.startsWith('b_')), isTrue, reason: when);
      }
    }

    final layer = DocRenderExecutor.outputLayer(doc(12), DocPurpose.viewport, 0);
    final ids = layer.tiles.toList();
    expect(ids.length, greaterThan(1));
    // 画笔指着 l_a：选中时备好它的覆盖率，它成为正在画的组件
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
        expect(listEquals(got[id], cold[id]), isTrue, reason: '$n 笔，${layer.rectOf(id)} ≡ 冷渲染');
      }
    }

    // 按 tile 渲染带恢复历史画面的文档（快照子图里的 c_a 是 5 笔）
    final first = await byTile(ex, 12);
    expectPainting('按 tile 渲染之后');
    await expectCold(first, 12);
    // 当前的 c_a 加一笔、整层渲染：正在画的仍是它
    final whole = await ex.render(req(doc(13)));
    expectPainting('整层渲染之后');
    final cold = await DocRenderExecutor(shaders).render(req(doc(13)));
    expect(listEquals(await _pixels(whole.image), await _pixels(cold.image)), isTrue, reason: '整层 ≡ 冷渲染');
    whole.dispose();
    cold.dispose();
    // 再按 tile 加一笔：当前的 c_a 只补画这一笔（快照的画面已经在缓存里）
    final drawn = ex.debugStrokesDrawn;
    final more = await byTile(ex, 14);
    expect(ex.debugStrokesDrawn - drawn, 1, reason: '正在画的组件的覆盖率还在');
    expectPainting('再画一笔之后');
    await expectCold(more, 14);
  }, timeout: const Timeout(Duration(minutes: 10)));
}
