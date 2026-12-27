// 渲染缓存的失效行为（§3.1.9 的表，阶段 6 子步骤 g）：改了什么只重算什么。
//
// 判据：
// - 计数：按「执行了哪些节点 / 画了几个 tile / 算了几块补丁 / 往覆盖率上画了几笔」数（DocRenderExecutor 的
//   debugNodeRuns 等），不靠计时。阶段 6 子步骤 i 起只数真正跑了 pass 的节点：局部调整的蒙版不单独画
//   （组件在 local_apply 里当场折叠），所以「蒙版重算了没有」看的是带纹理的组件有没有重新 warp（coverageWarp）；
//   maskCompose 只在蒙版显示时有；蒙版在一个 tile 上处处为 0 的局部调整在那里不执行，localApply 的次数因此
//   是一个范围；
// - 逐位：每一步带缓存的结果都与不带缓存的执行器相同；改了之后受影响的地方 ≠ 改之前，没受影响的地方 = 改之前。
//
// 场景：
//   ① 画 / 擦 / 撤销一笔局部画笔：只有这一笔碰到的 tile 重画，warp 和别的局部调整的蒙版不重算
//   ② 拖全局滑块：修饰层、warp、不依赖调色的蒙版都不重算
//   ③ 加一笔修饰：只有碰到的 tile 重画，只算这一笔的补丁；画笔 / 渐变蒙版不重算
//   ④ 改几何（翻转）：规范空间的修饰层不重算；整图渲染直接取用整层的修饰结果
//   ⑤ 降 LOD 再回来：细的那一层的条目还在
//   ⑥ 删掉一个局部调整：别的局部调整的蒙版照用
//   ⑦ 蒙版显示：拖这一项的手柄只重算它自己的蒙版节点（取代 5c 的 beforeMask 检查点）
//   ⑧ 换源图、改降噪：不用旧的条目；源图的规范层照用
// 设备上（Impeller）在 test/device/render_v2_device_suite.dart 的 cache 组
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/retouch_tools.dart';
import 'package:e4pix/core/registry/spot_heal_edits.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  // 修饰（仿制、修复、污点修复、历史画笔）、降噪以外的调色、镜头 + 透视 + 旋转 + 拉直 + 裁剪、
  // 三个局部调整（画笔；线性 + 径向渐变；栅格 + 明亮度范围）
  final base = sampleDocs(kW, kH)['everything']!;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 128;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  DocRenderRequest req(EditDocument d, {int lod = 0, CanonicalSource? src}) =>
      DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: src ?? source, outputLod: lod);

  Future<Map<TileId, Uint8List>> tilesOf(
    DocRenderExecutor ex,
    EditDocument d, {
    int lod = 0,
    Iterable<TileId>? ids,
    CanonicalSource? src,
  }) async {
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
    final images = <TileId, ui.Image>{};
    await ex.renderTiles(req(d, lod: lod, src: src), ids ?? layer.tiles, (id, img) => images[id] = img);
    final out = <TileId, Uint8List>{};
    for (final e in images.entries) {
      out[e.key] = await _pixels(e.value);
      e.value.dispose();
    }
    return out;
  }

  /// 带缓存渲染 [d] 的全部 tile，与不带缓存的执行器逐位比较；返回这一次各种节点执行的次数和结果
  Future<({Map<DocNodeKind, int> runs, Map<TileId, Uint8List> tiles, int patches, int strokes})> step(
    DocRenderExecutor ex,
    String what,
    EditDocument d, {
    int lod = 0,
    CanonicalSource? src,
  }) async {
    final before = Map.of(ex.debugNodeRuns);
    final p0 = ex.debugPatchesComputed, s0 = ex.debugStrokesDrawn;
    final a = await tilesOf(ex, d, lod: lod, src: src);
    final runs = {
      for (final k in DocNodeKind.values) k: (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0),
    };
    final patches = ex.debugPatchesComputed - p0, strokes = ex.debugStrokesDrawn - s0;
    final b = await tilesOf(DocRenderExecutor(shaders), d, lod: lod, src: src);
    expect(a.keys.toSet(), b.keys.toSet(), reason: what);
    for (final id in b.keys) {
      expect(listEquals(a[id], b[id]), isTrue, reason: '$what：$id 与不带缓存的渲染不同');
    }
    return (runs: runs, tiles: a, patches: patches, strokes: strokes);
  }

  DocRenderExecutor cached() {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    return ex;
  }

  Set<TileId> changed(Map<TileId, Uint8List> a, Map<TileId, Uint8List> b) => {
    for (final id in a.keys)
      if (!listEquals(a[id], b[id])) id,
  };

  /// 输出层的 tile [t] 正中在规范空间里的位置
  Vec2 centerOf(EditDocument d, TileId t, {double dx = 0, double dy = 0}) {
    final r = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).rectOf(t);
    return d.chain.toCanonical(Vec2((r.left + r.right) / 2 + dx, (r.top + r.bottom) / 2 + dy))!;
  }

  EditDocument addBrushStroke(EditDocument d, Stroke s) {
    final l = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final c = l.components.whereType<BrushComponent>().first;
    return d.updateLocal(
      l.id,
      (l) => l.updateComponent(c.id, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
    );
  }

  test('① 画 / 擦 / 撤销一笔：只有碰到的 tile 重画；warp、别的局部调整的蒙版不重算', () async {
    final ex = cached();
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
    final n = layer.tiles.length;
    expect(n, greaterThan(8));
    final cold = await step(ex, '冷', base);
    expect(cold.runs[DocNodeKind.geometryWarp], n);
    expect(cold.runs[DocNodeKind.develop], n);
    expect(cold.runs[DocNodeKind.maskCompose], 0, reason: '出效果时蒙版不单独画');
    // 栅格组件每个 tile warp 一次；画笔组件只在有笔画碰到的 tile 上
    expect(cold.runs[DocNodeKind.coverageWarp], inInclusiveRange(n + 1, 2 * n - 1));
    // 带栅格 + 明亮度范围的那个每个 tile 都跑；画笔、渐变的两个在处处为 0 的 tile 上不跑
    expect(cold.runs[DocNodeKind.localApply], inInclusiveRange(n + 2, 3 * n - 1));

    final again = await step(ex, '再来一次', base);
    expect(again.runs.values.every((v) => v == 0), isTrue, reason: '同一份文档：tile 都在缓存里，${again.runs}');

    // 角上那个 tile 正中的一小笔
    final target = layer.tiles.first;
    final c = centerOf(base, target);
    final stroke = strokeOf('s_new', [c, Vec2(c.x + 4, c.y + 3)], radius: 6);
    final painted = addBrushStroke(base, stroke);
    final keys0 = await ex.tileKeys(req(base), layer.tiles);
    final keys1 = await ex.tileKeys(req(painted), layer.tiles);
    final touched = {for (final t in layer.tiles) if (keys0[t] != keys1[t]) t};
    expect(touched, contains(target));
    expect(touched.length, lessThanOrEqualTo(4), reason: '一小笔最多碰到相邻的几个 tile：$touched');

    final p = await step(ex, '画一笔', painted);
    expect(p.runs[DocNodeKind.develop], touched.length, reason: '只有碰到的 tile 重画');
    expect(p.runs[DocNodeKind.geometryWarp], 0, reason: 'warp 之后的图在缓存里');
    expect(p.runs[DocNodeKind.source], 0, reason: '规范层不用算');
    expect(p.runs[DocNodeKind.coverageWarp], touched.length, reason: '只有这个画笔组件的覆盖率重新 warp');
    expect(p.runs[DocNodeKind.maskCompose], 0);
    expect(p.runs[DocNodeKind.localApply], inInclusiveRange(2 * touched.length, 3 * touched.length));
    expect(p.strokes, 1, reason: '覆盖率只补画这一笔');
    expect(p.patches, 0);
    final diff = changed(cold.tiles, p.tiles);
    expect(diff, isNotEmpty, reason: '新的一笔应当看得出来');
    expect(touched.containsAll(diff), isTrue, reason: '键没变的 tile 像素也没变');

    // 撤销：回到渲染过的状态
    final undone = await step(ex, '撤销', base);
    expect(undone.runs.values.every((v) => v == 0), isTrue);
    expect(changed(cold.tiles, undone.tiles), isEmpty);

    // 擦掉原有的中间一笔（没有渲染过的状态）：只有它碰到的 tile 重画
    final l = base.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final comp = l.components.whereType<BrushComponent>().first;
    final erased = base.updateLocal(
      l.id,
      (l) => l.updateComponent(comp.id, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes]..removeAt(1))),
    );
    final keys2 = await ex.tileKeys(req(erased), layer.tiles);
    final touched2 = {for (final t in layer.tiles) if (keys0[t] != keys2[t]) t};
    expect(touched2, isNotEmpty);
    expect(touched2.length, lessThan(n), reason: '这一笔没有盖满整幅');
    final e = await step(ex, '擦一笔', erased);
    expect(e.runs[DocNodeKind.develop], touched2.length);
    expect(e.runs[DocNodeKind.geometryWarp], 0);
    expect(touched2.containsAll(changed(cold.tiles, e.tiles)), isTrue);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('①b 改画过的一笔的大小、硬度：只有它新旧的范围碰到的 tile 重画', () async {
    final ex = cached();
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
    final n = layer.tiles.length;
    // 角上那个 tile 正中的一小笔，夹在原有的笔画中间
    final target = layer.tiles.first;
    final c = centerOf(base, target);
    final small = strokeOf('s_mid', [c, Vec2(c.x + 4, c.y + 3)], radius: 6);
    final l = base.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final comp = l.components.whereType<BrushComponent>().first;
    EditDocument withMid(Stroke? s) => base.updateLocal(
      l.id,
      (l) => l.updateComponent(
        comp.id,
        (c) => (c as BrushComponent).copyWith(strokes: [c.strokes.first, ?s, ...c.strokes.skip(1)]),
      ),
    );
    final before = withMid(small);
    final cold = await step(ex, '冷', before);
    final keys0 = await ex.tileKeys(req(before), layer.tiles);

    Future<void> edit(String what, Stroke s) async {
      final d = before.updateLocal(
        l.id,
        (l) => l.updateComponent(comp.id, (c) => (c as BrushComponent).replaceStroke(s.id, s)),
      );
      final keys = await ex.tileKeys(req(d), layer.tiles);
      final touched = {for (final t in layer.tiles) if (keys0[t] != keys[t]) t};
      expect(touched, contains(target), reason: what);
      expect(touched.length, lessThanOrEqualTo(4), reason: '$what：$touched');
      final r = await step(ex, what, d);
      expect(r.runs[DocNodeKind.develop], touched.length, reason: what);
      expect(r.runs[DocNodeKind.geometryWarp], 0, reason: what);
      expect(r.runs[DocNodeKind.coverageWarp], touched.length, reason: what);
      final diff = changed(cold.tiles, r.tiles);
      expect(diff, isNotEmpty, reason: '$what：应当看得出来');
      expect(touched.containsAll(diff), isTrue, reason: what);
    }

    await edit('改大', small.copyWith(radius: 12));
    await edit('改小', small.copyWith(radius: 3));
    await edit('改硬度', small.copyWith(hardness: 0.1));
    // 去掉它：和没有这一笔的文档同一批键
    final gone = before.updateLocal(
      l.id,
      (l) => l.updateComponent(comp.id, (c) => (c as BrushComponent).removeStroke(small.id)),
    );
    expect(await ex.tileKeys(req(gone), layer.tiles), await ex.tileKeys(req(base), layer.tiles));
    final removed = await step(ex, '删掉', gone);
    expect(removed.runs[DocNodeKind.develop], inInclusiveRange(1, 4));
    expect(n, greaterThan(8));
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('② 拖全局滑块：修饰层、warp、不依赖调色的蒙版都不重算', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0).tiles.length;
    final cold = await step(ex, '冷', base);
    final graded = base.copyWith(develop: base.develop.copyWith(exposure: base.develop.exposure + 0.6));
    final g = await step(ex, '改曝光', graded);
    expect(g.runs[DocNodeKind.develop], n);
    expect(g.runs[DocNodeKind.localApply], cold.runs[DocNodeKind.localApply]);
    expect(g.runs[DocNodeKind.geometryWarp], 0);
    expect(g.runs[DocNodeKind.source], 0);
    expect(g.runs[DocNodeKind.retouchSegment], 0);
    expect(g.patches, 0);
    expect(g.strokes, 0, reason: '画笔覆盖率不重画');
    // 覆盖率都不重新 warp：带明亮度范围的那个也一样（6i 起它在 local_apply 里直接读调色之后的图，
    // 以前它的蒙版每拖一步要重新组合）
    expect(g.runs[DocNodeKind.coverageWarp], 0);
    expect(g.runs[DocNodeKind.maskCompose], 0);
    expect(changed(cold.tiles, g.tiles).length, n, reason: '每个 tile 都变了');

    // 改回来：全部命中
    final back = await step(ex, '改回来', base);
    expect(back.runs.values.every((v) => v == 0), isTrue);

    // 改锐化（原来没有）：只多出锐化；tile 要外扩 halo，是另一批矩形，前面的节点要在新的矩形上算
    final sharp = base.copyWith(develop: base.develop.copyWith(sharpenAmount: 50, sharpenRadius: 1.0));
    final s = await step(ex, '加锐化', sharp);
    expect(s.runs[DocNodeKind.sharpen], n);
    expect(s.patches, 0, reason: '修饰层的补丁照用');
    final s2 = await step(ex, '改锐化数量', sharp.copyWith(develop: sharp.develop.copyWith(sharpenAmount: 70)));
    expect(s2.runs[DocNodeKind.sharpen], n);
    expect(s2.runs[DocNodeKind.geometryWarp], 0, reason: 'halo 不变：warp 之后的图照用');
    expect(s2.runs[DocNodeKind.coverageWarp], 0, reason: '组件的覆盖率照用');
    expect(s2.runs[DocNodeKind.develop], n, reason: '调色之后的图不是检查点，从 warp 之后的图重跑');
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('③ 加一笔修饰：只有碰到的 tile 重画，只算这一笔的补丁；画笔 / 渐变蒙版不重算', () async {
    final ex = cached();
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
    final n = layer.tiles.length;
    final cold = await step(ex, '冷', base);
    expect(cold.patches, greaterThan(0));

    final target = layer.tiles.last;
    final c = centerOf(base, target);
    final added = base.appendRetouchStroke(
      RetouchStroke(
        stroke: strokeOf('s_clone_new', [c, Vec2(c.x + 5, c.y - 3)], radius: 6),
        toolId: 'clone',
        toolVersion: 1,
        data: const OffsetToolData(Vec2(12, 9)),
      ),
    );
    final keys0 = await ex.tileKeys(req(base), layer.tiles);
    final keys1 = await ex.tileKeys(req(added), layer.tiles);
    final touched = {for (final t in layer.tiles) if (keys0[t] != keys1[t]) t};
    expect(touched, contains(target));
    expect(touched.length, lessThan(n ~/ 2), reason: '$touched');

    final a = await step(ex, '加一笔仿制', added);
    expect(a.patches, inInclusiveRange(1, 2), reason: '只算新的一笔（和它的混合补丁）');
    expect(a.runs[DocNodeKind.geometryWarp], touched.length);
    expect(a.runs[DocNodeKind.develop], touched.length);
    expect(a.strokes, 0, reason: '画笔覆盖率不重画');
    expect(a.runs[DocNodeKind.coverageWarp], 0, reason: '组件的覆盖率不依赖规范层的图像');
    expect(a.runs[DocNodeKind.maskCompose], 0);
    final diff = changed(cold.tiles, a.tiles);
    expect(diff, isNotEmpty);
    expect(touched.containsAll(diff), isTrue);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('④ 改几何（翻转）：修饰层的补丁不重算；整图渲染直接取用整层的修饰结果', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0).tiles.length;
    final cold = await step(ex, '冷', base);
    final o = base.geometry.orient;
    final flipped = base.copyWith(
      geometry: base.geometry.copyWith(
        orient: OrientGeometry(quarterTurns: o.quarterTurns, straighten: o.straighten, flipH: !o.flipH, flipV: o.flipV),
      ),
    );
    expect(flipped.chain.warpSourceLodFor(0), base.chain.warpSourceLodFor(0), reason: '读同一层规范图');
    final f = await step(ex, '翻转', flipped);
    expect(f.runs[DocNodeKind.geometryWarp], n, reason: '输出空间全部重算');
    expect(f.patches, 0, reason: '规范空间的修饰层不变');
    expect(f.strokes, lessThan(cold.strokes == 0 ? 1 << 30 : cold.strokes * 2));

    // 整图渲染（预览）：整层的修饰结果是一个检查点
    Future<void> whole(EditDocument d, {required int hits}) async {
      final r0 = ex.debugRunsOf(DocNodeKind.retouchSegment);
      final h0 = ex.cache!.hitsOf(CacheKind.retouched);
      final a = await ex.render(req(d, lod: 1));
      final b = await DocRenderExecutor(shaders).render(req(d, lod: 1));
      try {
        expect(a.manifest.nodes, b.manifest.nodes);
        expect(await _pixels(a.image), await _pixels(b.image));
      } finally {
        a.dispose();
        b.dispose();
      }
      expect(ex.cache!.hitsOf(CacheKind.retouched) - h0, hits);
      if (hits > 0) expect(ex.debugRunsOf(DocNodeKind.retouchSegment), r0, reason: '修饰段没有执行');
    }

    await whole(base, hits: 0);
    await whole(flipped, hits: 1);
    // 改调色：warp 之后的图命中，连规范层都不用取
    await whole(flipped.copyWith(develop: flipped.develop.copyWith(exposure: 1.1)), hits: 0);
    // 改修饰笔画：整层的修饰结果用不上
    final first = base.retouchStrokes.first;
    await whole(base.removeRetouchStrokesWhere((s) => identical(s, first)), hits: 0);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('⑤ 降 LOD 再回来：细的那一层的条目还在', () async {
    final ex = cached();
    await step(ex, 'LOD 0', base);
    final coarse = await step(ex, 'LOD 1', base, lod: 1);
    expect(coarse.runs[DocNodeKind.develop], greaterThan(0));
    final back = await step(ex, '回到 LOD 0', base);
    expect(back.runs.values.every((v) => v == 0), isTrue, reason: '${back.runs}');
    final again = await step(ex, '再到 LOD 1', base, lod: 1);
    expect(again.runs.values.every((v) => v == 0), isTrue);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('⑥ 删掉一个局部调整：别的局部调整的蒙版照用', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0).tiles.length;
    await step(ex, '冷', base);
    final removed = base.removeLocal(base.locals.first.id);
    final r = await step(ex, '删掉第一个局部调整', removed);
    expect(r.runs[DocNodeKind.coverageWarp], 0, reason: '别的局部调整的组件覆盖率照用');
    expect(r.runs[DocNodeKind.maskCompose], 0);
    expect(r.runs[DocNodeKind.geometryWarp], 0);
    expect(r.runs[DocNodeKind.develop], n);
    expect(r.runs[DocNodeKind.localApply], inInclusiveRange(n + 1, 2 * n));
    expect(r.strokes, 0);
  }, timeout: const Timeout(Duration(minutes: 10)));

  group('⑦ 蒙版显示', () {
    const target = NodeId('l_target');
    EditDocument withTarget(EditDocument d, {Vec2 end = const Vec2(400, 300), bool range = true}) => d.copyWith(
      locals: [
        ...d.locals.where((l) => l.id != target),
        localOf(target.value, [
          LinearGradientComponent(id: const NodeId('c_lin'), start: const Vec2(100, 80), end: end),
          if (range)
            const LuminanceRangeComponent(
              id: NodeId('c_lum'),
              op: MaskOp.intersect,
              curve: LumPresetCurve(LumPreset.highlights),
            ),
        ], const {'exposure': 0.8}),
      ],
    );
    DocRenderRequest maskReq(EditDocument d, {int lod = 1, NodeId local = target, CanonicalSource? src}) =>
        DocRenderRequest(
          document: d,
          purpose: DocPurpose.maskView,
          maskLocal: local,
          source: src ?? source,
          outputLod: lod,
        );

    Future<Map<DocNodeKind, int>> expectSameAsFresh(
      DocRenderExecutor ex,
      EditDocument d, {
      int lod = 1,
      NodeId local = target,
      CanonicalSource? src,
    }) async {
      final before = Map.of(ex.debugNodeRuns);
      final a = await ex.render(maskReq(d, lod: lod, local: local, src: src));
      final runs = {
        for (final k in DocNodeKind.values) k: (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0),
      };
      final b = await DocRenderExecutor(shaders).render(maskReq(d, lod: lod, local: local, src: src));
      try {
        expect(a.manifest.nodes, b.manifest.nodes);
        expect(await _pixels(a.image), await _pixels(b.image));
      } finally {
        a.dispose();
        b.dispose();
      }
      return runs;
    }

    test('拖这一项的手柄：只重算它自己的蒙版节点，结果与从头渲染逐字节相同', () async {
      final ex = cached();
      final doc = withTarget(base);
      expect(doc.locals.length, greaterThan(2), reason: '前面要有别的局部调整');
      final cold = await expectSameAsFresh(ex, doc);
      expect(cold[DocNodeKind.geometryWarp], 1);
      expect(cold[DocNodeKind.localApply], 0, reason: '别的局部调整不影响这一项的蒙版，不用算');

      for (var i = 1; i <= 5; i++) {
        final runs = await expectSameAsFresh(ex, withTarget(base, end: Vec2(400.0 + 20 * i, 300.0 - 10 * i)));
        expect(runs[DocNodeKind.geometryWarp], 0, reason: 'warp 之后的图在缓存里');
        expect(runs[DocNodeKind.source], 0);
        expect(runs[DocNodeKind.retouchSegment], 0);
        expect(runs[DocNodeKind.maskCompose], 1, reason: '只有这一项自己的蒙版（一个 pass：渐变和明亮度范围一起折叠）');
        expect(runs[DocNodeKind.develop], 1, reason: '它的明亮度范围组件要调色之后的图');
        expect(runs[DocNodeKind.localApply], 0);
        expect(runs[DocNodeKind.coverageWarp], 0);
      }

      // 去掉这一项的明亮度范围组件：连调色都不用
      final runs = await expectSameAsFresh(ex, withTarget(base, range: false));
      expect(runs[DocNodeKind.develop], 0);
      expect(runs[DocNodeKind.maskCompose], 1);
      // 拖回看过的位置：直接命中
      final back = await expectSameAsFresh(ex, withTarget(base, end: const Vec2(420, 290)));
      expect(back.values.every((v) => v == 0), isTrue);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('前面的局部调整、调色、几何、LOD、源图、换看别的局部调整：结果都与从头渲染相同', () async {
      final ex = cached();
      final doc = withTarget(base);
      await expectSameAsFresh(ex, doc);

      final first = doc.locals.first;
      final earlierChanged = doc.updateLocal(first.id, (l) => l.copyWith(amount: l.amount * 0.5));
      final r1 = await expectSameAsFresh(ex, earlierChanged);
      expect(r1.values.every((v) => v == 0), isTrue, reason: '前面的局部调整不影响这一项的蒙版：直接命中');

      final graded = earlierChanged.copyWith(
        develop: earlierChanged.develop.copyWith(exposure: earlierChanged.develop.exposure + 0.5),
      );
      final r2 = await expectSameAsFresh(ex, graded);
      expect(r2[DocNodeKind.develop], 1, reason: '调色变了：明亮度范围要重算');
      expect(r2[DocNodeKind.geometryWarp], 0);

      await expectSameAsFresh(ex, graded, lod: 2);
      await expectSameAsFresh(ex, graded, lod: 2, local: first.id);
      final other = await photoLikeSource(kW, kH, seed: 9);
      addTearDown(other.dispose);
      final otherSrc = CanonicalSource(other, sourceOf(kW, kH));
      // 只有画笔的局部调整：蒙版是几何的，与源图的像素无关——换了源图（网格相同）仍然命中，结果也确实相同
      final r3 = await expectSameAsFresh(ex, graded, lod: 2, local: first.id, src: otherSrc);
      expect(r3.values.every((v) => v == 0), isTrue, reason: '$r3');
      // 带明亮度范围的那一项读调色之后的图：换了源图什么都用不上
      final r4 = await expectSameAsFresh(ex, graded, lod: 2, src: otherSrc);
      expect(r4[DocNodeKind.geometryWarp], 1, reason: '源图变了');
      expect(r4[DocNodeKind.develop], 1);
      final r5 = await expectSameAsFresh(ex, graded, lod: 2, src: otherSrc);
      expect(r5.values.every((v) => v == 0), isTrue, reason: '对照：什么都没变时确实会用上');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  test('⑧ 换源图、改降噪：不用旧的条目；源图的规范层照用', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1).tiles.length;
    expect(base.chain.warpSourceLodFor(1), greaterThanOrEqualTo(0));
    final cold = await step(ex, '冷', base, lod: 1);

    final denoised = base.copyWith(develop: base.develop.copyWith(denoiseLuma: 35));
    final levelHits = ex.cache!.hitsOf(CacheKind.sourceLevel);
    final d = await step(ex, '改降噪', denoised, lod: 1);
    expect(d.runs[DocNodeKind.geometryWarp], n, reason: '底图变了：全部重算');
    expect(d.patches, greaterThan(0));
    if (base.chain.warpSourceLodFor(1) > 0) {
      expect(ex.cache!.hitsOf(CacheKind.sourceLevel), greaterThan(levelHits), reason: '源图的这一层不用再缩小');
    }

    final other = await photoLikeSource(kW, kH, seed: 9);
    addTearDown(other.dispose);
    final otherSrc = CanonicalSource(other, sourceOf(kW, kH));
    final o = await step(ex, '换源图', base, lod: 1, src: otherSrc);
    expect(o.runs[DocNodeKind.geometryWarp], n);
    expect(changed(cold.tiles, o.tiles), isNotEmpty);
    final o2 = await step(ex, '换源图之后再来一次', base, lod: 1, src: otherSrc);
    expect(o2.runs.values.every((v) => v == 0), isTrue);
    // 回到原来的源图：它的条目还在（没有清空的话）
    final back = await step(ex, '回到原来的源图', base, lod: 1);
    expect(back.runs.values.every((v) => v == 0), isTrue);
    ex.cache!.clear();
    final cleared = await step(ex, '清空之后', base, lod: 1);
    expect(cleared.runs[DocNodeKind.geometryWarp], n);
  }, timeout: const Timeout(Duration(minutes: 10)));
  // 恢复历史画面：快照的画面按区域存在缓存里，键按内容
  group('恢复历史画面', () {
    const snapId = NodeId('h_s'), spotId = NodeId('s_inv_spot'), local = NodeId('l_h');

    /// 当前文档只有调色和一个恢复历史画面（画笔盖住左半边的一部分）；快照有自己的调色、一个参数局部调整和一笔
    /// 还没有源点的污点修复
    EditDocument doc() {
      final src = sourceOf(kW, kH);
      final spot = RetouchStroke(
        stroke: strokeOf(spotId.value, [const Vec2(180, 200)], radius: 10),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: SpotHealData.pending,
      );
      BrushComponent brush(String id, List<Vec2> pts, double radius) =>
          BrushComponent(id: NodeId(id), strokes: [strokeOf('s_$id', pts, radius: radius)]);
      return EditDocument(
        source: src,
        develop: const DevelopParams(exposure: 0.3),
        locals: [
          LocalAdjustment(
            id: local,
            components: [brush('c_h', const [Vec2(120, 150), Vec2(300, 330)], 70)],
            effect: const HistoryRestoreEffect(snapId),
          ),
        ],
        snapshots: {
          snapId: HistorySnapshot(
            label: 's',
            at: DateTime.utc(2026, 3, 1),
            fromRevision: 1,
            develop: const DevelopParams(exposure: -0.8, contrast: 30),
            retouch: EditDocument(source: src).appendRetouchStroke(spot, newLayerId: const NodeId('r_inv')).retouch,
            locals: [localOf('l_s', [brush('c_s', const [Vec2(60, 260), Vec2(420, 240)], 50)], {'saturation': 60})],
          ),
        },
      );
    }

    Set<TileId> restored(DocRenderExecutor ex, EditDocument d) => {
      for (final id in DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).tiles)
        if (ex.debugKeys(req(d), tiles: [id]).containsKey('snap:${local.value}:$id')) id,
    };

    test('蒙版处处为 0 的 tile 不碰快照的子图；改当前的调色不重算快照的画面', () async {
      final ex = cached();
      final d = doc();
      final all = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).tiles.length;
      final h = restored(ex, d).length;
      expect(h, inExclusiveRange(0, all));
      final first = await step(ex, '第一次', d);
      expect(first.runs[DocNodeKind.historyApply], h);
      expect(first.runs[DocNodeKind.geometryWarp], all, reason: '快照的修饰、降噪与当前相同：warp 的结果共用');
      expect(first.runs[DocNodeKind.develop], all + h, reason: '快照的子图只在恢复到的 tile 上跑');
      expect(ex.cache!.sizesOf(CacheKind.snapshot), hasLength(h));

      final graded = await step(ex, '改当前的曝光', d.copyWith(develop: d.develop.copyWith(exposure: 0.9)));
      expect(graded.runs[DocNodeKind.historyApply], h);
      expect(graded.runs[DocNodeKind.geometryWarp], 0);
      expect(graded.runs[DocNodeKind.develop], all, reason: '只有当前文档的调色');
      expect(graded.runs[DocNodeKind.localApply], 0, reason: '快照里的局部调整没有重跑');
      expect(graded.runs[DocNodeKind.coverageWarp], 0);
      expect(ex.cache!.sizesOf(CacheKind.snapshot), hasLength(h));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('当前文档里改了快照里也有的那一笔：恢复出来的还是快照里的样子', () async {
      // 当前文档和快照有同一个局部调整、同一笔；恢复历史画面盖满整幅、不透明、硬边：画面处处是快照的
      final src = sourceOf(kW, kH);
      final shared = strokeOf('s_shared', const [Vec2(150, 200), Vec2(350, 260)], radius: 40);
      LocalAdjustment tone(Stroke s) =>
          localOf('l_tone', [BrushComponent(id: const NodeId('c_tone'), strokes: [s])], {'exposure': 1.5});
      EditDocument make({required Stroke now, required Stroke inSnapshot}) => EditDocument(
        source: src,
        develop: const DevelopParams(exposure: 0.2),
        locals: [
          tone(now),
          LocalAdjustment(
            id: local,
            components: [
              BrushComponent(
                id: const NodeId('c_h'),
                strokes: [
                  strokeOf('s_all', const [Vec2(0, 0), Vec2(kW * 1.0, kH * 1.0)], radius: 2000, hardness: 1),
                ],
              ),
            ],
            effect: const HistoryRestoreEffect(snapId),
          ),
        ],
        snapshots: {
          snapId: HistorySnapshot(
            label: 's',
            at: DateTime.utc(2026, 3, 1),
            fromRevision: 1,
            develop: const DevelopParams(exposure: 0.2),
            locals: [tone(inSnapshot)],
          ),
        },
      );
      final bigger = shared.copyWith(radius: 90);
      final a = await tilesOf(cached(), make(now: shared, inSnapshot: shared));
      final b = await tilesOf(cached(), make(now: bigger, inSnapshot: shared));
      final c = await tilesOf(cached(), make(now: bigger, inSnapshot: bigger));
      expect(changed(a, b), isEmpty, reason: '快照里的那一笔没有跟着变');
      expect(changed(a, c), isNotEmpty, reason: '对照：快照里的也改了，画面就不同');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('快照里一笔污点修复写回：只重算它碰到的 tile', () async {
      final ex = cached();
      final d = doc();
      final h = restored(ex, d);
      final before = await step(ex, '写回之前', d);
      final k0 = ex.debugKeys(req(d));
      final written = d.withSpotHealOffset(spotId, const Vec2(90, 20));
      expect(written.snapshots[snapId], isNot(same(d.snapshots[snapId])));
      final k1 = ex.debugKeys(req(written));
      final moved = {
        for (final id in DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).tiles)
          if (k0['final:$id'] != k1['final:$id']) id,
      };
      expect(moved, isNotEmpty);
      expect(h.containsAll(moved), isTrue);
      expect(moved.length, lessThan(h.length), reason: '恢复到的 tile 里只有碰到那一笔的键变了');
      expect(k0['snapLayer:${local.value}'], isNot(k1['snapLayer:${local.value}']), reason: '快照的画面整体换了内容');

      final after = await step(ex, '写回之后', written);
      expect(changed(before.tiles, after.tiles), moved, reason: '像素变了的 tile 就是键变了的');
      expect(after.runs[DocNodeKind.historyApply], moved.length);
      expect(after.runs[DocNodeKind.geometryWarp], moved.length, reason: '只有快照的子图在那几个 tile 上重算');
      expect(after.runs[DocNodeKind.develop], 2 * moved.length, reason: '快照的调色，加上当前文档在这几个 tile 上的');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
