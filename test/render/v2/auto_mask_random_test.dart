// 自动蒙版（带颜色门的画笔）的随机测试，比 render_cache_random_test 里带门的两个种子重。
//
// 源图 1056×384：长边超过 1024，参照色取的是第 1 层，不是全尺寸的规范层；做成长条是为了整图的对照便宜。起始文档
// 三个画笔组件共 60 笔（两个带门、一个不带，有擦除）。每一步随机做一件事：
//   开 / 关自动蒙版、改容差（含 0、0.01、1）；往带门的组件里加 / 删 / 改 / 插一笔；
//   实时的一笔：画进画笔组件，或者仿制（碰到带门的笔画时只出笔迹）；三种节奏；四次里一次从照片外面落笔、步子大、
//   笔尖大；有时连着画几笔，不等上一笔的覆盖率存回去；随机提交 / 放弃；
//   `RandomEditSession` 的一步（调色、降噪、修饰、几何、撤销 / 重做、缩放、平移……）。
// 每一步：带缓存的 tile ≡ 从头画的 tile（五步里一步是拖动途中的请求）。隔几步（6、10、24、12 步各一样）：tile ≡ 整图、
// 整图带缓存 ≡ 从头画、逐块导出 ≡ 预览、蒙版显示带缓存 ≡ 从头画。实时的一笔：各个目标最后显示的 ≡ 提交后的文档从头画。
//
// **从头画的那一边每次换一批对象**（[_fresh]）：参照色、修饰的计划、键的计算器都记在笔画、修饰层、文档对象上，
// 两边用同一批对象的话，参照色的键少一样输入时两边取到同一份旧的，比不出来。
//
// 种子固定（失败时报种子、第几步、做了什么）。偶数的种子缓存只有 900 KB，一直在淘汰。
// 步数 AUTO_MASK_STEPS（默认 16）× 两个种子；AUTO_MASK_SEEDS 另加种子（逗号分开）；
// AUTO_MASK_HISTORY_SEEDS：起始文档带恢复历史画面、快照里的画笔也带门的种子（慢，默认没有）。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/retouch_tools.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raster/stroke_gate.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/random_session.dart';
import '../../helpers/render_helpers.dart';

const int _w = 1056, _h = 384;
const int _steps = int.fromEnvironment('AUTO_MASK_STEPS', defaultValue: 16);
const String _moreSeeds = String.fromEnvironment('AUTO_MASK_SEEDS');
const String _historySeeds = String.fromEnvironment('AUTO_MASK_HISTORY_SEEDS');

List<int> _seedsOf(String list) => [for (final s in list.split(',')) ?int.tryParse(s.trim())];

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

int _differing(Uint8List a, Uint8List b) {
  var n = a.length == b.length ? 0 : 1;
  for (var k = 0; k < math.min(a.length, b.length); k++) {
    if (a[k] != b[k]) n++;
  }
  return n;
}

/// 同一份文档，另一批对象（笔画、修饰层、局部调整、文档都是新建的）
EditDocument _fresh(EditDocument d) {
  final f = d.retarget(d.source);
  expect(f, d, reason: '换一批对象之后还是同一份文档');
  return f;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    source = CanonicalSource(image, sourceOf(_w, _h));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  test('源图够大：参照色取的那一层比全尺寸粗', () {
    expect(autoMaskRefLevel(_w, _h), 1);
  });

  test('降噪、修饰改了参照色：同一批笔画对象带缓存的蒙版 ≡ 换一批对象从头画的', () async {
    final strokes = [
      strokeOf('s_1', const [Vec2(300, 120), Vec2(520, 180), Vec2(700, 150)], radius: 22, hardness: 0.6),
      strokeOf('s_2', const [Vec2(420, 240), Vec2(610, 290)], radius: 30, hardness: 0.3, flow: 0.5),
    ];
    const local = NodeId('l_a');
    RetouchStack clone(double opacity) => RetouchStack(
      layers: [
        RetouchLayer(
          id: const NodeId('r_1'),
          opacity: opacity,
          strokes: [
            RetouchStroke(
              stroke: strokeOf('s_c', const [Vec2(290, 120), Vec2(540, 185)], radius: 18),
              toolId: 'clone',
              toolVersion: 1,
              data: const OffsetToolData(Vec2(160, 90)),
            ),
          ],
        ),
      ],
    );
    // 画笔组件、笔画是同一批对象：只有文档别的部分在变
    final brush = localOf(
      local.value,
      [BrushComponent(id: const NodeId('c_a'), strokes: strokes, refine: const EdgeRefine(tolerance: 0.06))],
      {'exposure': 1.0},
    );
    EditDocument docOf({DevelopParams develop = const DevelopParams(), RetouchStack retouch = const RetouchStack()}) =>
        EditDocument(source: sourceOf(_w, _h), develop: develop, retouch: retouch, locals: [brush]);
    final cache = TileCache();
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache), plain = DocRenderExecutor(shaders);
    Future<Uint8List> mask(DocRenderExecutor e, EditDocument d) async {
      final r = await e.render(
        DocRenderRequest(document: d, purpose: DocPurpose.maskView, source: source, outputLod: 0, maskLocal: local),
      );
      try {
        return await _pixels(r.image);
      } finally {
        r.dispose();
      }
    }

    Uint8List? last;
    for (final (name, d) in [
      ('起始', docOf()),
      ('降噪', docOf(develop: const DevelopParams(denoiseLuma: 60, denoiseColor: 80))),
      ('去掉降噪，在笔画的点上仿制', docOf(retouch: clone(1))),
      ('修饰层的不透明度 0.4', docOf(retouch: clone(0.4))),
      ('回到起始', docOf()),
    ]) {
      final a = await mask(ex, d);
      final b = await mask(plain, _fresh(d));
      expect(_differing(a, b), 0, reason: name);
      // 这一步确实改了蒙版：不然上面那一条什么都没比
      if (last != null) expect(_differing(a, last), greaterThan(0), reason: '$name：蒙版应当跟着变');
      last = a;
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  Future<void> session(int seed, {bool history = false}) async {
    final boot = math.Random(seed * 7919);
    double r(double a, double b) => a + (b - a) * boot.nextDouble();
    // 集中在一块 400×300 的区域里，互相压着；擦除的混在里面
    Stroke many(int i, double ox, double oy) {
      var p = Vec2(ox + r(0, 400), oy + r(0, 300));
      final pts = <Vec2>[p];
      for (var k = 0, n = boot.nextInt(40); k < n; k++) {
        p = Vec2((p.x + r(-18, 18)).clamp(-20, _w + 20.0), (p.y + r(-18, 18)).clamp(-20, _h + 20.0));
        pts.add(p);
      }
      return strokeOf(
        'm${seed}_$i',
        pts,
        radius: r(2, 26),
        hardness: boot.nextDouble(),
        flow: boot.nextBool() ? 1 : r(0.15, 0.9),
        opacity: boot.nextInt(4) == 0 ? r(0.3, 0.9) : 1,
        mode: boot.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
      );
    }

    final ox = r(0, _w - 420), oy = r(0, _h - 320);
    final plainStart = EditDocument(
      source: sourceOf(_w, _h),
      develop: const DevelopParams(exposure: 0.2, contrast: 10),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_c0', [Vec2(ox + 120, oy + 90), Vec2(ox + 170, oy + 120)], radius: 14),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(90, 40)),
              ),
            ],
          ),
        ],
      ),
      locals: [
        localOf(
          'l_a',
          [
            BrushComponent(
              id: const NodeId('c_a'),
              strokes: [for (var i = 0; i < 36; i++) many(i, ox, oy)],
              refine: const EdgeRefine(tolerance: 0.2),
            ),
            BrushComponent(
              id: const NodeId('c_b'),
              op: MaskOp.subtract,
              strokes: [for (var i = 36; i < 44; i++) many(i, ox, oy)],
            ),
          ],
          {'exposure': 1.0, 'saturation': -40},
        ),
        localOf(
          'l_b',
          [
            BrushComponent(
              id: const NodeId('c_c'),
              strokes: [for (var i = 44; i < 60; i++) many(i, ox + 60, oy + 40)],
              refine: const EdgeRefine(tolerance: 0.08),
            ),
          ],
          {'exposure': -0.8},
        ),
      ],
    );

    // 恢复历史画面：快照里的画笔也带门（快照的修饰层、降噪与当前文档的不同）
    EditDocument historyStart() {
      final d = withAutoMask(historyRestoreDocs(_w, _h)[seed % 3 == 0 ? 'nested' : 'restore']!);
      return d.copyWith(
        locals: [...d.locals, ...plainStart.locals],
        snapshots: {
          for (final e in d.snapshots.entries)
            e.key: switch (e.value) {
              final HistorySnapshot h => HistorySnapshot(
                label: h.label,
                at: h.at,
                fromRevision: h.fromRevision,
                develop: h.develop,
                retouch: h.retouch,
                locals: withAutoMask(EditDocument(source: d.source, locals: h.locals), tolerance: 0.12).locals,
              ),
              final other => other,
            },
        },
      );
    }

    final s = RandomEditSession(seed, history ? historyStart() : plainStart, w: _w, h: _h);
    final cache = TileCache(budgetBytes: seed.isEven ? 900 << 10 : 256 << 20, availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final plain = DocRenderExecutor(shaders);

    String where(int i) =>
        '种子 $seed，第 $i 步（${s.log.isEmpty ? '开始' : s.log.last}）\n'
        '最近的操作：${s.log.skip(math.max(0, s.log.length - 14)).join(' → ')}';

    List<({NodeId local, BrushComponent comp})> brushes() => [
      for (final l in s.editableLocals)
        for (final c in l.components)
          if (c is BrushComponent) (local: l.id, comp: c),
    ];

    /// 自动蒙版的开关、容差
    void autoMask() {
      final all = brushes();
      if (all.isEmpty) return s.brush();
      final at = s.pick(all);
      final c = at.comp;
      final EdgeRefine? next = switch (s.rnd.nextInt(5)) {
        0 => c.refine == null ? EdgeRefine(tolerance: s.r(0.02, 0.5)) : null,
        1 => EdgeRefine(tolerance: s.pick([0.0, 0.01, 0.15, 1.0])),
        _ => EdgeRefine(tolerance: s.r(0.01, 0.6), edgeStrength: s.r(0, 1)),
      };
      s.commit(
        '自动蒙版 ${c.id.value}：${next == null ? '关' : next.tolerance.toStringAsFixed(3)}',
        s.doc.updateLocal(at.local, (l) => l.updateComponent(c.id, (c) => (c as BrushComponent).withRefine(next))),
      );
    }

    /// 带门的组件里加几笔 / 删一笔 / 改一笔 / 在中间插一笔
    void gatedBrush() {
      final gated = [
        for (final b in brushes())
          if (b.comp.refine != null) b,
      ];
      if (gated.isEmpty) return autoMask();
      final at = s.pick(gated);
      final strokes = [...at.comp.strokes];
      final what = s.rnd.nextInt(6);
      if (what <= 2 || strokes.isEmpty) {
        for (var n = 1 + s.rnd.nextInt(3); n > 0; n--) {
          strokes.add(s.stroke());
        }
      } else if (what == 3) {
        strokes.removeAt(s.rnd.nextInt(strokes.length));
      } else if (what == 4) {
        final i = s.rnd.nextInt(strokes.length);
        strokes[i] = strokes[i].copyWith(radius: s.r(3, 30), hardness: s.rnd.nextDouble());
      } else {
        strokes.insert(s.rnd.nextInt(strokes.length + 1), s.stroke());
      }
      s.commit(
        '带门的画笔 $what',
        s.doc.updateLocal(
          at.local,
          (l) => l.updateComponent(at.comp.id, (c) => (c as BrushComponent).copyWith(strokes: strokes)),
        ),
      );
    }

    DocRenderRequest req(EditDocument d, {bool transient = false}) => DocRenderRequest(
      document: d,
      purpose: DocPurpose.viewport,
      source: source,
      outputLod: s.lod,
      transient: transient,
    );

    Future<Map<TileId, Uint8List>> tiles(
      DocRenderExecutor e,
      EditDocument d,
      List<TileId> ids, {
      bool transient = false,
    }) async {
      final images = <TileId, ui.Image>{};
      await e.renderTiles(req(d, transient: transient), ids, (id, img) => images[id] = img);
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<void> whole(int i, DocPurpose purpose, {NodeId? mask, int lod = 1}) async {
      DocRenderRequest rq(EditDocument d) =>
          DocRenderRequest(document: d, purpose: purpose, source: source, outputLod: lod, maskLocal: mask);
      final a = await ex.render(rq(s.doc));
      final b = await plain.render(rq(_fresh(s.doc)));
      try {
        final n = _differing(await _pixels(a.image), await _pixels(b.image));
        expect(n, 0, reason: '${purpose.name} 整图（LOD $lod）带缓存的与从头画的有 $n 个字节不同：${where(i)}');
      } finally {
        a.dispose();
        b.dispose();
      }
    }

    /// 从头画：可见的 tile ≡ 整图上的那一块
    Future<void> tileVsWhole(int i, Map<TileId, Uint8List> cold, List<TileId> ids) async {
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, s.lod);
      if (layer.isSingle) return;
      final rr = await plain.render(req(_fresh(s.doc)));
      try {
        final wb = await _pixels(rr.image), ww = rr.image.width;
        for (final id in ids) {
          final rect = layer.rectOf(id), tb = cold[id]!;
          for (var y = 0; y < rect.height; y++) {
            for (var x = 0; x < rect.width; x++) {
              final a = ((rect.top + y) * ww + rect.left + x) * 4, b = (y * rect.width + x) * 4;
              if (wb[a] != tb[b] || wb[a + 1] != tb[b + 1] || wb[a + 2] != tb[b + 2] || wb[a + 3] != tb[b + 3]) {
                fail(
                  'tile $id（LOD ${s.lod}）与整图在层里 (${rect.left + x}, ${rect.top + y}) 不同：'
                  '${wb.sublist(a, a + 4)} / ${tb.sublist(b, b + 4)}：${where(i)}',
                );
              }
            }
          }
        }
      } finally {
        rr.dispose();
      }
    }

    /// 逐块导出 ≡ 整图预览
    Future<void> exportVsPreview(int i) async {
      final lod = s.rnd.nextInt(2);
      // 导出先给还没有源点的污点修复搜源点：预览那一边用同一份搜好的文档
      final resolved = (await plain.resolvePendingSpotHeals(s.doc, source)).document;
      final want = await plain.render(
        DocRenderRequest(document: _fresh(resolved), purpose: DocPurpose.viewport, source: source, outputLod: lod),
      );
      Exporter.debugBlockEdge = 200 >> lod;
      try {
        final out = await Exporter.renderPixels(shaders: shaders, document: s.doc, source: source, debugOutputLod: lod);
        try {
          final n = _differing(await _pixels(want.image), out.pixels.bytes);
          expect(n, 0, reason: '导出（LOD $lod）与预览有 $n 个字节不同：${where(i)}');
        } finally {
          out.pixels.dispose();
        }
      } finally {
        Exporter.debugBlockEdge = null;
        want.dispose();
      }
    }

    // 没有等的「覆盖率存回去」
    final stores = <Future<void>>[];

    /// 实时的一笔：画进一个画笔组件，或者仿制。开不了会话时为 false
    Future<bool> liveStroke(int i) async {
      final all = brushes();
      final clone = s.rnd.nextInt(3) == 0;
      if (!clone && all.isEmpty) return false;
      final at = clone ? null : s.pick(all);
      final p = clone ? placeClone(Vec2(s.r(-120, 120), s.r(-80, 80))) : placeInto(at!.local, at.comp.id);
      final ids = s.visible();
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, s.lod);
      final rq = req(s.doc);
      final images = <TileId, ui.Image>{};
      final give = s.rnd.nextInt(3);
      if (give < 2) await ex.renderTiles(rq, ids, (id, img) => images[id] = img);
      final LiveSession live;
      try {
        live = await ex.beginLive(
          rq,
          apply: p.apply,
          targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: give == 0 || id.ix.isEven ? images[id] : null),
          ],
        );
      } on UnsupportedError {
        s.log.add('实时的一笔：开不了');
        return false;
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
      // 节奏：0 = 每帧等覆盖率；1 = 落笔前备好；2 = 没备好的那一帧先出笔迹、备完再更新
      final mode = s.rnd.nextInt(3);
      LiveSession.debugWaitForCoverage = mode == 0;
      if (mode == 1) await live.prepareAhead();
      final points = 3 + s.rnd.nextInt(90);
      final vis = ids.map(layer.rectOf).reduce((a, b) => a.expandToInclude(b));
      final scale = (1 << s.lod).toDouble();
      final center =
          s.doc.chain.toCanonical(
            Vec2(
              (vis.left + vis.width * s.rnd.nextDouble()) * scale,
              (vis.top + vis.height * s.rnd.nextDouble()) * scale,
            ),
          ) ??
          const Vec2(_w / 2, _h / 2);
      // 四次里一次：从照片外面落笔、步子大、笔尖大（导向图要现扩）
      final wild = s.rnd.nextInt(4) == 0;
      final from = !wild
          ? Vec2(center.x.clamp(8, _w - 8.0), center.y.clamp(8, _h - 8.0))
          : switch (s.rnd.nextInt(4)) {
              0 => Vec2(-s.r(5, 140), center.y),
              1 => Vec2(_w + s.r(5, 140), center.y),
              2 => Vec2(center.x, -s.r(5, 140)),
              _ => Vec2(center.x, _h + s.r(5, 140)),
            };
      final margin = wild ? 160.0 : 12.0;
      final stroke = walkStroke(
        s.rnd.nextInt(1 << 30),
        from,
        within: ui.Rect.fromLTRB(-margin, -margin, _w + margin, _h + margin),
        id: s.id('s'),
        points: points,
        step: (wild ? s.r(6, 40) : s.r(2, 9)) * scale,
        radius: (wild ? s.r(2, 70) : s.r(3, 24)) * scale,
        hardness: s.rnd.nextDouble(),
        flow: s.rnd.nextBool() ? 1 : s.r(0.2, 0.9),
        opacity: s.rnd.nextInt(4) == 0 ? s.r(0.3, 0.9) : 1,
        mode: !clone && s.rnd.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
      );
      final shown = <TileRect, Uint8List>{};
      var touched = false;
      try {
        for (var n = 0; n < points;) {
          n = math.min(points, n + 1 + s.rnd.nextInt(15));
          final pre = strokePrefix(stroke, n);
          var o = await live.update(pre);
          if (o != null && o.pending) {
            await live.prepare(pre);
            o = await live.update(pre);
          }
          if (o == null) continue;
          for (final e in o.images.entries) {
            shown[e.key] = await _pixels(e.value);
          }
          o.dispose();
        }
      } on LiveGateTouched {
        touched = true;
      } finally {
        LiveSession.debugWaitForCoverage = false;
      }
      final fin = strokeCommitted(stroke);
      final next = p.apply(s.doc, fin);
      if (touched) {
        live.cancel();
        s.commit('实时的仿制碰到带门的笔画：只出笔迹', next);
        return true;
      }
      if (s.rnd.nextInt(5) == 0) {
        live.cancel();
        s.log.add('实时的一笔：放弃');
        return true;
      }
      final LivePromotion promo;
      try {
        promo = await live.commit(fin);
      } on LiveGateTouched {
        s.commit('实时的仿制松手时碰到带门的笔画', next);
        return true;
      }
      for (final f in promo.finals.entries) {
        shown[f.key] = await _pixels(f.value.image);
      }
      // 一半的时候不等覆盖率存回去就接着做下一件事（连着画时就是这样）
      if (s.rnd.nextBool()) {
        await promo.coverageStored;
      } else {
        stores.add(promo.coverageStored);
      }
      final promoted = promo.promoted;
      promo.dispose();
      final target = clone ? '仿制' : '一笔（${at!.comp.id.value}${at.comp.refine == null ? '' : '，带门'}）';
      s.commit('实时的$target（$points 点，节奏 $mode${wild ? '，从外面落笔' : ''}）', next);
      if (!promoted) return true;
      final cold = await tiles(plain, _fresh(s.doc), ids);
      for (final id in ids) {
        final have = shown[layer.rectOf(id)];
        if (have == null) continue;
        final n = _differing(have, cold[id]!);
        if (n > 0) fail('实时的一笔在 tile $id 上最后显示的与提交后从头画的有 $n 个字节不同：${where(i)}');
      }
      return true;
    }

    for (var i = 0; i <= _steps; i++) {
      if (i > 0) {
        final n = s.rnd.nextInt(100);
        if (n < 16) {
          if (!await liveStroke(i)) {
            s.step();
          } else if (s.rnd.nextInt(3) == 0) {
            // 连着画几笔
            for (var k = 1 + s.rnd.nextInt(5); k > 0; k--) {
              await liveStroke(i);
            }
          }
        } else if (n < 30) {
          autoMask();
        } else if (n < 44) {
          gatedBrush();
        } else {
          s.step();
        }
      }
      final ids = s.visible();
      final dragging = s.rnd.nextInt(5) == 0;
      final a = await tiles(ex, s.doc, ids, transient: dragging);
      final b = await tiles(plain, _fresh(s.doc), ids, transient: dragging);
      expect(a.keys.toSet(), ids.toSet(), reason: where(i));
      for (final id in ids) {
        final n = _differing(a[id]!, b[id]!);
        if (n > 0) {
          fail('tile $id（LOD ${s.lod}${dragging ? '，拖动途中' : ''}）带缓存的与从头画的有 $n 个字节不同：${where(i)}');
        }
      }
      // 整图的几样对照贵，错开着隔几步做一样
      if (i % 6 == 3 && !dragging) await tileVsWhole(i, b, ids);
      if (i % 10 == 5) await whole(i, DocPurpose.viewport, lod: 1 + s.rnd.nextInt(2));
      if (i % 24 == 12) await exportVsPreview(i);
      if (i % 12 == 8) {
        final shownMasks = [
          for (final l in s.editableLocals)
            if (DocGraphBuilder.build(s.doc, maskLocal: l.id).maskEnd.containsKey(l.id)) l.id,
        ];
        if (shownMasks.isNotEmpty) await whole(i, DocPurpose.maskView, mask: s.pick(shownMasks));
      }
    }
    await Future.wait(stores);
    expect(DocRenderExecutor.debugLiveSessions, 0);
  }

  for (final seed in [101, 102, ..._seedsOf(_moreSeeds)]) {
    test('随机编辑序列（种子 $seed）：带缓存的 ≡ 换一批对象从头画的', () async {
      await session(seed);
    }, timeout: const Timeout(Duration(minutes: 60)));
  }

  for (final seed in _seedsOf(_historySeeds)) {
    test('随机编辑序列（种子 $seed，恢复历史画面、快照里的画笔也带门）：带缓存的 ≡ 换一批对象从头画的', () async {
      await session(seed, history: true);
    }, timeout: const Timeout(Duration(minutes: 60)));
  }
}
