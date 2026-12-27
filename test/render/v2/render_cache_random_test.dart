// 渲染缓存的随机测试（阶段 6 子步骤 g）：对一份文档做随机的编辑序列，每一步都断言
// **带缓存的渲染 ≡ 不带缓存的冷渲染（逐位）**。键算错一处就是「显示旧的内容」，最难靠看发现，所以用这个兜。
//
// 每一步随机做一件事：
//   调色（曝光 / 对比 / 高光 / 阴影 / 白 / 黑 / 饱和 / 自然饱和 / 色温 / 色调 / HSL / 曲线 / 颗粒）、降噪、锐化；
//   局部画笔：画一笔、擦掉一笔、改最后一笔；局部调整：新建（画笔 / 线性 / 径向 / 明亮度范围 / 栅格）、删除、
//   改数量 / 反相 / 参数 / 开关、改组件的运算 / 不透明度 / 开关、拖渐变的手柄；
//   修饰：加仿制 / 修复 / 污点修复（含还没有源点的）/ 历史画笔、删一笔、改偏移、层的不透明度和开关、存快照；
//   几何：裁剪、拉直、旋转 90°、翻转、透视、镜头（畸变 / 色差 / 暗角）；
//   撤销 / 重做（回到历史里的任何一份文档）；缩放（换 LOD）、平移（换可见的 tile）；
//   实时的一笔（阶段 7b）：在可见的 tile 上开实时会话（目标的图随机地给 / 不给），随机分帧，随机提交 / 放弃——
//   提交时会话按提交后的文档的键往缓存里放的东西，由下面的比较兜着。
// 然后用同一个带缓存的执行器（缓存跨步骤留着）渲染当前可见的 tile，隔几步再渲染一次整图预览、一次蒙版显示
// （它们与 tile 共用同一个缓存），与新的、不带缓存的执行器逐位比较。
//
// 种子固定（失败时报种子、第几步、做了什么，能原样重放）。有的种子把缓存的预算设得很小（不断淘汰），
// 有的模拟 Android 的内存下限（缓存不让变大 / 被清空）。
// 步数：RANDOM_STEPS（默认 90）× 4 个种子；主机、Windows GPU、手机（设备套件的 cache 组）都跑。
import 'dart:math' as math;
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
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/random_session.dart';
import '../../helpers/render_helpers.dart';

const int _w = 480, _h = 320;
const int _steps = int.fromEnvironment('RANDOM_STEPS', defaultValue: 90);

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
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

  EditDocument start() {
    final d = sampleDocs(_w, _h)['locals']!;
    return d.copyWith(
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_c0', [const Vec2(120, 90), const Vec2(150, 110)], radius: 12),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(90, 40)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// [start]，第一个画笔组件的笔画前面垫 40 笔短的：改一笔时它前面、后面都有碰得到它的笔画
  EditDocument crowded() {
    final rnd = math.Random(1), d = start();
    final l = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final b = l.components.whereType<BrushComponent>().first;
    final more = [
      for (var i = 0; i < 40; i++)
        () {
          final p = Vec2(rnd.nextDouble() * _w, rnd.nextDouble() * _h);
          return strokeOf('s_m$i', [p, p + Vec2(20, 30 * rnd.nextDouble())], radius: 6 + 20 * rnd.nextDouble(), flow: 0.6);
        }(),
    ];
    return d.updateLocal(l.id, (l) => l.updateComponent(b.id, (_) => b.copyWith(strokes: [...more, ...b.strokes])));
  }

  /// [make]：这个种子用的缓存；[memory]：每一步之后系统的「可用内存」（模拟 Android 的硬下限）
  /// [gated]：起始文档的画笔组件带自动蒙版的参数
  Future<void> session(
    int seed, {
    required TileCache Function(RandomEditSession s, int? Function() avail) make,
    int componentKinds = 5,
    bool strokeEdits = false,
    bool gated = false,
  }) async {
    final first = strokeEdits ? crowded() : start();
    final s = RandomEditSession(
      seed,
      gated ? withAutoMask(first) : first,
      w: _w,
      h: _h,
      componentKinds: componentKinds,
      strokeEdits: strokeEdits,
    );
    int? avail;
    final cache = make(s, () => avail);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final plain = DocRenderExecutor(shaders);
    var tilesCompared = 0, wholes = 0, masks = 0, lives = 0;

    String where(int i) => '种子 $seed，第 $i 步（${s.log.isEmpty ? '开始' : s.log.last}）\n最近的操作：${s.log.skip(math.max(0, s.log.length - 12)).join(' → ')}';

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor e, List<TileId> ids, {bool transient = false}) async {
      final images = <TileId, ui.Image>{};
      await e.renderTiles(
        DocRenderRequest(
          document: s.doc,
          purpose: DocPurpose.viewport,
          source: source,
          outputLod: s.lod,
          transient: transient,
        ),
        ids,
        (id, img) => images[id] = img,
      );
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<void> whole(int i, DocPurpose purpose, {NodeId? mask, int lod = 1}) async {
      final r = DocRenderRequest(document: s.doc, purpose: purpose, source: source, outputLod: lod, maskLocal: mask);
      final a = await ex.render(r);
      final b = await plain.render(r);
      try {
        expect(listEquals(await _pixels(a.image), await _pixels(b.image)), isTrue, reason: '${purpose.name} 整图：${where(i)}');
      } finally {
        a.dispose();
        b.dispose();
      }
    }

    /// 实时的一笔：返回 false = 这份文档没有画笔组件，没有做
    Future<bool> liveStroke() async {
      final at = s.brushTarget();
      if (at == null) return false;
      final p = placeInto(at.local, at.comp);
      final ids = s.visible();
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, s.lod);
      final req = DocRenderRequest(document: s.doc, purpose: DocPurpose.viewport, source: source, outputLod: s.lod);
      // 目标上现在的图：都给 / 给一半 / 都不给（没有图的目标由会话整块画出来）
      final images = <TileId, ui.Image>{};
      final give = s.rnd.nextInt(3);
      if (give < 2) await ex.renderTiles(req, ids, (id, img) => images[id] = img);
      final LiveSession session;
      try {
        session = await ex.beginLive(
          req,
          apply: p.apply,
          targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: give == 0 || id.ix.isEven ? images[id] : null),
          ],
        );
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
      final points = 3 + s.rnd.nextInt(44);
      final stroke = s.liveStroke(points);
      for (var n = 0; n < points;) {
        n = math.min(points, n + 1 + s.rnd.nextInt(15));
        (await session.update(strokePrefix(stroke, n)))?.dispose();
      }
      if (s.rnd.nextInt(4) == 0) {
        session.cancel();
        s.log.add('实时的一笔：放弃');
        return true;
      }
      final fin = strokeCommitted(stroke);
      final promo = await session.commit(fin);
      await promo.coverageStored;
      promo.dispose();
      lives++;
      s.commit('实时的一笔（$points 点，晋升 ${promo.finals.length} 个 tile）', p.apply(s.doc, fin));
      return true;
    }

    for (var i = 0; i <= _steps; i++) {
      if (i > 0 && !(s.rnd.nextInt(6) == 0 && await liveStroke())) s.step();
      // 模拟内存：偶尔掉到「不让变大」「清空」以下，再恢复
      avail = switch (s.rnd.nextInt(12)) {
        0 => 1800 << 20,
        1 => 1200 << 20,
        _ => 6000 << 20,
      };
      cache.debugForgetMemoryReading();

      final ids = s.visible();
      // 拖动途中的渲染（transient）与正式的渲染像素可以不同（带降噪时前者在这一层上直接降噪，后者从全尺寸的
      // 结果缩小而来）：冷渲染要用同一个请求
      // 连着改同一笔的那几步：拖动途中的和正式的交替
      final dragging = s.strokeEditsLeft > 0 ? s.strokeEditsLeft.isOdd : s.rnd.nextInt(5) == 0;
      final a = await tiles(ex, ids, transient: dragging);
      final b = await tiles(plain, ids, transient: dragging);
      expect(a.keys.toSet(), ids.toSet(), reason: where(i));
      for (final id in ids) {
        tilesCompared++;
        if (!listEquals(a[id], b[id])) {
          fail('tile $id（LOD ${s.lod}）带缓存的渲染与冷渲染不同：${where(i)}');
        }
      }
      if (i % 4 == 0) {
        wholes++;
        await whole(i, DocPurpose.viewport, lod: 1 + s.rnd.nextInt(2));
      }
      if (i % 5 == 0) {
        // 蒙版显示：图里有蒙版的局部调整（刚新建、还没生效的也能看）
        final shown = [
          for (final l in s.editableLocals)
            if (DocGraphBuilder.build(s.doc, maskLocal: l.id).maskEnd.containsKey(l.id)) l.id,
        ];
        if (shown.isNotEmpty) {
          masks++;
          await whole(i, DocPurpose.maskView, mask: s.pick(shown));
        }
      }
    }
    // ignore: avoid_print
    print(
      '种子 $seed：$_steps 步（其中实时的一笔提交了 $lives 次），比了 $tilesCompared 个 tile、$wholes 次整图、$masks 次蒙版显示；'
      '缓存 ${cache.length} 项 ${(cache.bytes / (1 << 20)).toStringAsFixed(1)} MB，'
      '命中 ${cache.hits}，淘汰 ${cache.evictions}，内存下限拒绝 ${cache.refusedByMemory} / 清空 ${cache.clearedByMemory}',
    );
  }

  for (final seed in [1, 2, 3, 4]) {
    test('随机编辑序列（种子 $seed）：带缓存的渲染 ≡ 冷渲染', () async {
      await session(
        seed,
        make: (s, avail) => switch (seed % 4) {
          // 预算很小：一次渲染里不断淘汰
          2 => TileCache(budgetBytes: 600 << 10, availableMemory: () => null),
          // Android 的内存下限：可用内存忽高忽低
          3 => TileCache(
            budgetBytes: 64 << 20,
            stopBelowBytes: TileCache.androidStopBelowBytes,
            clearBelowBytes: TileCache.androidClearBelowBytes,
            availableMemory: avail,
          ),
          _ => TileCache(availableMemory: () => null),
        },
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  for (final seed in [5, 6]) {
    test('随机编辑序列（种子 $seed，画笔组件带颜色门）：带缓存的渲染 ≡ 冷渲染', () async {
      await session(
        seed,
        gated: true,
        strokeEdits: seed == 6,
        make: (s, avail) => seed.isEven
            ? TileCache(budgetBytes: 600 << 10, availableMemory: () => null)
            : TileCache(availableMemory: () => null),
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('随机编辑序列（种子 5，组件里有颜色范围）：带缓存的渲染 ≡ 冷渲染', () async {
    await session(5, componentKinds: 6, make: (s, avail) => TileCache(availableMemory: () => null));
  }, timeout: const Timeout(Duration(minutes: 30)));

  for (final seed in [6, 7, 8]) {
    test('随机编辑序列（种子 $seed，改画过的笔画：大小、硬度、流量，连着改同一笔）：带缓存的渲染 ≡ 冷渲染', () async {
      await session(
        seed,
        strokeEdits: true,
        make: (s, avail) => seed == 7
            ? TileCache(budgetBytes: 600 << 10, availableMemory: () => null)
            : TileCache(availableMemory: () => null),
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  // 恢复历史画面：新建 / 删掉、换快照、改当前的调色、往它的画笔里加一笔、快照里一笔污点修复写回、撤销重做，
  // 拖动途中和正式的渲染交替——每一步带缓存的渲染（tile 和整层）≡ 冷渲染
  group('恢复历史画面', () {
    const hr = NodeId('l_hr'), spotId = NodeId('s_hr_spot');

    EditDocument first() {
      final d = historyRestoreDocs(_w, _h)['restore']!;
      const id = NodeId('h_r1');
      final snap = d.snapshots[id]! as HistorySnapshot;
      final spot = RetouchStroke(
        stroke: strokeOf(spotId.value, [const Vec2(_w / 2 + 20, _h / 2 + 10)], radius: 9),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: SpotHealData.pending,
      );
      final retouch = EditDocument(source: d.source, retouch: snap.retouch).appendRetouchStroke(spot).retouch;
      return d.copyWith(snapshots: {...d.snapshots, id: snap.withRetouch(retouch)});
    }

    // [cells]：快照的画面按小格子算（子图的矩形比当前文档的小，键相同的检查点从当前文档的条目裁）
    for (final (seed, cells) in [(1, false), (2, false), (3, false), (4, true), (5, true)]) {
      test('随机编辑序列（种子 $seed${cells ? '，快照的画面按格子算' : ''}）：带缓存的渲染 ≡ 冷渲染', () async {
        if (cells) {
          DocRenderExecutor.debugHistoryCropCell = 32;
          DocRenderExecutor.debugSplitSnapshot = true;
          addTearDown(() {
            DocRenderExecutor.debugHistoryCropCell = null;
            DocRenderExecutor.debugSplitSnapshot = null;
          });
        }
        final rnd = math.Random(seed);
        final cache = TileCache();
        final warm = DocRenderExecutor(shaders, cache: cache);
        final history = [first()];
        var at = 0;
        final removed = <LocalAdjustment>[];
        var strokes = 0;
        for (var step = 0; step < 24; step++) {
          var d = history[at];
          final op = rnd.nextInt(7);
          final i = d.locals.indexWhere((l) => l.id == hr);
          EditDocument mapHr(LocalAdjustment Function(LocalAdjustment l) f) =>
              d.copyWith(locals: [for (final l in d.locals) l.id == hr ? f(l) : l]);
          switch (op) {
            case 0: // 删掉 / 放回（排在中间）
              if (i >= 0) {
                removed.add(d.locals[i]);
                d = d.copyWith(locals: [...d.locals]..removeAt(i));
              } else if (removed.isNotEmpty) {
                d = d.copyWith(locals: [...d.locals]..insert(1, removed.removeLast()));
              }
            case 1: // 换快照
              if (i >= 0) {
                final cur = (d.locals[i].effect as HistoryRestoreEffect).snapshotId.value;
                d = mapHr((l) => l.copyWith(effect: HistoryRestoreEffect(NodeId(cur == 'h_r1' ? 'h_r0' : 'h_r1'))));
              }
            case 2: // 改当前的调色
              d = d.copyWith(develop: d.develop.copyWith(exposure: rnd.nextDouble() * 2 - 1));
            case 3: // 往它的画笔里加一笔
              if (i >= 0) {
                final p = Vec2(rnd.nextDouble() * _w, rnd.nextDouble() * _h);
                final stroke = strokeOf('s_hr_x${strokes++}', [p, p + const Vec2(40, 25)], radius: 20 + rnd.nextDouble() * 30);
                d = mapHr((l) {
                  final b = l.components.first as BrushComponent;
                  return l.copyWith(components: [b.copyWith(strokes: [...b.strokes, stroke]), ...l.components.skip(1)]);
                });
              }
            case 4: // 快照里那一笔污点修复写回（只有第一次有东西可写）
              d = d.withSpotHealOffset(spotId, const Vec2(60, -30));
            case 5: // 撤销
              if (at > 0) at--;
              d = history[at];
            case 6: // 重做
              if (at < history.length - 1) at++;
              d = history[at];
          }
          if (!identical(d, history[at])) {
            history
              ..removeRange(at + 1, history.length)
              ..add(d);
            at = history.length - 1;
          }
          final transient = rnd.nextInt(4) == 0;
          DocRenderRequest req(DocPurpose purpose, int lod) =>
              DocRenderRequest(document: d, purpose: purpose, source: source, outputLod: lod, transient: transient);
          final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
          final ids = [for (final t in layer.tiles) if (rnd.nextInt(3) > 0) t];
          Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex) async {
            final out = <TileId, Uint8List>{};
            final images = <TileId, ui.Image>{};
            await ex.renderTiles(req(DocPurpose.viewport, 0), ids, (id, img) => images[id] = img);
            for (final e in images.entries) {
              out[e.key] = await _pixels(e.value);
              e.value.dispose();
            }
            return out;
          }

          final a = await tiles(warm), b = await tiles(DocRenderExecutor(shaders));
          expect(a.keys.toSet(), b.keys.toSet());
          for (final id in ids) {
            expect(a[id], b[id], reason: '种子 $seed 第 $step 步（操作 $op，transient $transient）tile $id');
          }
          final wa = await warm.render(req(DocPurpose.viewport, 1));
          final wb = await DocRenderExecutor(shaders).render(req(DocPurpose.viewport, 1));
          expect(await _pixels(wa.image), await _pixels(wb.image), reason: '种子 $seed 第 $step 步（操作 $op）整层');
          wa.dispose();
          wb.dispose();
        }
        expect(cache.sizesOf(CacheKind.snapshot), isNotEmpty);
        if (cells) expect(warm.debugSnapshotCrops, greaterThan(0));
        cache.clear();
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  });

  // ── 影响像素、却不在键里的请求属性（阶段 6 审查的收尾，第 4 项）──
  //
  // 规则：任何影响像素的请求属性，要么进键，要么由父请求传给子请求。这里是三种把它试出来的序列，
  // 每一步都与「同样的请求、不带缓存」逐位比较：
  //   ① 历史画笔引用的快照带降噪、当前文档不带：拖动途中（transient，在这一层上直接降噪）和正式的渲染
  //      （全尺寸上降噪再缩小）交替，按 tile 和整层都画；同一个请求下 tile ≡ 整层；
  //   ② 先在没有全尺寸像素时渲染，再把像素挂到同一张图上：与「一开始就有像素」的冷渲染相同；
  //   ③ 拖动途中的渲染、`prewarmIntermediates`（按拖动途中的请求算、按普通条目存）之后接正式的渲染。
  group('请求的属性与缓存', () {
    const lod = 1;
    final info = sourceOf(_w, _h);

    /// 每次调用都是新的对象（污点修复选源的备忘按笔画对象记：冷渲染要用另一份文档才是真的冷）
    RetouchStroke clone() => RetouchStroke(
      stroke: strokeOf('s_c', [const Vec2(120, 90), const Vec2(200, 130)], radius: 30),
      toolId: 'clone',
      toolVersion: 1,
      data: const OffsetToolData(Vec2(90, 40)),
    );

    /// 历史画笔引用的快照带降噪，当前文档不带
    EditDocument histDoc() => EditDocument(
      source: info,
      develop: const DevelopParams(exposure: 0.3),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r'),
            strokes: [
              clone(),
              RetouchStroke(
                stroke: strokeOf('s_h', [const Vec2(100, 100), const Vec2(380, 220)], radius: 40),
                toolId: 'history',
                toolVersion: 1,
                data: const HistoryToolData(snapshotId: NodeId('h')),
              ),
            ],
          ),
        ],
      ),
      snapshots: {
        const NodeId('h'): HistorySnapshot(
          label: 'h',
          at: DateTime.utc(2026, 11, 1),
          fromRevision: 1,
          develop: const DevelopParams(denoiseLuma: 70, denoiseColor: 50),
        ),
      },
    );

    /// 当前文档带降噪，有修饰和局部调整
    EditDocument denoiseDoc() => EditDocument(
      source: info,
      develop: const DevelopParams(exposure: 0.2, denoiseLuma: 60, denoiseColor: 40),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(id: const NodeId('r'), strokes: [clone()]),
        ],
      ),
      locals: sampleDocs(_w, _h)['locals']!.locals,
    );

    /// 还没有源点的污点修复（半径小：在全尺寸上搜索），几笔分散在画面上
    EditDocument spotDoc() => EditDocument(
      source: info,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r'),
            strokes: [
              for (final (i, at) in const [Vec2(101, 77), Vec2(233, 151), Vec2(350, 90), Vec2(160, 250), Vec2(410, 262)].indexed)
                RetouchStroke(
                  stroke: strokeOf('s_sp$i', [at], radius: 5 + i * 0.5),
                  toolId: 'spotHeal',
                  toolVersion: 1,
                  data: SpotHealData.pending,
                ),
            ],
          ),
        ],
      ),
    );

    /// 要重采样的文档（读细一层的规范层）
    EditDocument straightenDoc() => EditDocument(
      source: info,
      develop: const DevelopParams(exposure: 0.2),
      geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 3)),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(id: const NodeId('r'), strokes: [clone()]),
        ],
      ),
    );

    DocRenderRequest req(EditDocument d, CanonicalSource src, int k, {bool transient = false}) =>
        DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: src, outputLod: k, transient: transient);

    Future<Map<TileId, Uint8List>> tilesOf(DocRenderExecutor e, DocRenderRequest r) async {
      final layer = DocRenderExecutor.outputLayer(r.document, DocPurpose.viewport, r.outputLod!);
      final images = <TileId, ui.Image>{};
      await e.renderTiles(r, layer.tiles, (id, img) => images[id] = img);
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<Uint8List> wholeOf(DocRenderExecutor e, DocRenderRequest r) async {
      final res = await e.render(r);
      try {
        return await _pixels(res.image);
      } finally {
        res.dispose();
      }
    }

    void sameTiles(Map<TileId, Uint8List> a, Map<TileId, Uint8List> b, String what) {
      expect(a.keys.toSet(), b.keys.toSet(), reason: what);
      for (final id in a.keys) {
        if (!listEquals(a[id], b[id])) fail('$what：tile $id 不同');
      }
    }

    /// tile 与整层渲染 [whole] 在各自的位置上逐位相同
    void tilesMatchWhole(Map<TileId, Uint8List> t, Uint8List whole, DocRenderRequest r, String what) {
      final layer = DocRenderExecutor.outputLayer(r.document, DocPurpose.viewport, r.outputLod!);
      final lw = layer.bounds.width;
      for (final en in t.entries) {
        final rect = layer.rectOf(en.key);
        for (var y = 0; y < rect.height; y++) {
          for (var x = 0; x < rect.width * 4; x++) {
            if (whole[((rect.top + y) * lw + rect.left) * 4 + x] != en.value[y * rect.width * 4 + x]) {
              fail('$what：tile ${en.key} 与整层渲染在 (${rect.left + x ~/ 4}, ${rect.top + y}) 不同');
            }
          }
        }
      }
    }

    /// 同一个带缓存的执行器 [ex] 上按 [steps] 的顺序渲染（每一步：是不是拖动途中、按 tile 还是整层），
    /// 每一步与不带缓存的同一个请求比；[cold] 给冷渲染用的文档（默认同一份）
    Future<void> sequence(
      String what,
      DocRenderExecutor ex,
      EditDocument d,
      CanonicalSource src,
      List<(bool transient, bool whole)> steps, {
      EditDocument Function()? cold,
      int k = lod,
    }) async {
      for (final (i, (transient, whole)) in steps.indexed) {
        final r = req(d, src, k, transient: transient);
        final c = req(cold?.call() ?? d, src, k, transient: transient);
        final label = '$what，第 ${i + 1} 步（${transient ? '拖动途中' : '正式'}，${whole ? '整层' : 'tile'}）';
        if (whole) {
          expect(listEquals(await wholeOf(ex, r), await wholeOf(DocRenderExecutor(shaders), c)), isTrue, reason: label);
        } else {
          sameTiles(await tilesOf(ex, r), await tilesOf(DocRenderExecutor(shaders), c), label);
        }
      }
    }

    TileCache newCache() {
      final c = TileCache(availableMemory: () => null);
      addTearDown(c.clear);
      return c;
    }

    test('① 历史画笔引用带降噪的快照、当前文档不带降噪：拖动途中和正式的渲染交替，带缓存 ≡ 冷渲染；tile ≡ 整层', () async {
      final d = histDoc();
      // 快照的降噪在这一层上确实有两种做法（不然量不到东西）
      final a = await wholeOf(DocRenderExecutor(shaders), req(d, source, lod));
      final b = await wholeOf(DocRenderExecutor(shaders), req(d, source, lod, transient: true));
      expect(listEquals(a, b), isFalse, reason: '历史画笔恢复的内容：全尺寸上降噪再缩小 ≠ 在这一层上直接降噪');
      // 同一个请求下，按 tile 画与整层画相同
      for (final transient in [false, true]) {
        final r = req(d, source, lod, transient: transient);
        tilesMatchWhole(
          await tilesOf(DocRenderExecutor(shaders), r),
          transient ? b : a,
          r,
          transient ? '拖动途中' : '正式',
        );
      }
      const t = true, f = false;
      for (final (name, steps) in <(String, List<(bool, bool)>)>[
        ('先拖动、后正式（tile）', [(t, f), (f, f), (t, f)]),
        ('先正式、后拖动（tile）', [(f, f), (t, f), (f, f)]),
        ('先拖动、后正式（整层）', [(t, t), (f, t), (t, t)]),
        ('tile 和整层交替', [(t, f), (f, t), (t, t), (f, f)]),
        ('整层在前', [(f, t), (t, f), (f, f), (t, t)]),
      ]) {
        await sequence(name, DocRenderExecutor(shaders, cache: newCache()), d, source, steps);
      }
    });

    test('② 先在没有全尺寸像素时渲染，再把像素挂到同一张图上：≡ 一开始就有像素的冷渲染', () async {
      // RAW 的样子：界面上拿着的是金字塔的第 1 层，全尺寸的像素在内存里（这里先不挂）
      final px = await sourcePixelsOf(image);
      final level = await pyramidLevelFromPixels(shaders, px, 1);
      SourcePixels.attach(level, null);
      addTearDown(() {
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final src = CanonicalSource(level, info);
      const f = false, t = true;
      final docs = <(String, EditDocument Function())>[
        ('历史画笔 + 带降噪的快照', histDoc),
        ('带降噪的文档', denoiseDoc),
        ('还没有源点的污点修复', spotDoc),
        ('要重采样的文档', straightenDoc),
      ];
      // 每份文档一个缓存、一个执行器，先在没有像素时把各种请求都画一遍
      final sessions = <(String, EditDocument, EditDocument Function(), DocRenderExecutor)>[];
      const steps = [(f, f), (f, t), (t, f), (t, t)];
      for (final (name, make) in docs) {
        final d = make();
        final ex = DocRenderExecutor(shaders, cache: newCache());
        expect(src.pixels, isNull);
        for (final k in [1, 2]) {
          await sequence('$name，没有像素，LOD $k', ex, d, src, steps, cold: make, k: k);
        }
        sessions.add((name, d, make, ex));
      }
      // 像素到了：挂在同一张图上（源图身份不变，缓存不清）
      SourcePixels.attach(level, px);
      expect(src.pixels, isNotNull);
      for (final (name, d, make, ex) in sessions) {
        for (final k in [1, 2]) {
          await sequence('$name，像素挂上之后，LOD $k', ex, d, src, steps, cold: make, k: k);
        }
      }
    });

    test('③ 拖动途中的渲染、prewarmIntermediates 之后接正式的渲染：带缓存 ≡ 冷渲染', () async {
      const f = false, t = true;
      for (final (name, make) in <(String, EditDocument Function())>[
        ('历史画笔 + 带降噪的快照', histDoc),
        ('带降噪的文档', denoiseDoc),
        ('还没有源点的污点修复', spotDoc),
        ('要重采样的文档', straightenDoc),
      ]) {
        final d = make();
        // 备料：按拖动途中的请求算，按普通条目存
        final ex = DocRenderExecutor(shaders, cache: newCache());
        final r = req(d, source, lod, transient: true);
        final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
        final warmed = await ex.prewarmIntermediates(r, layer.tiles);
        expect(warmed.rendered, greaterThan(0), reason: name);
        await sequence('$name，备料之后', ex, d, source, [(f, f), (t, f), (f, t), (t, t)], cold: make);
        // 拖动途中的整层 / tile 在前
        await sequence(
          '$name，拖动在前',
          DocRenderExecutor(shaders, cache: newCache()),
          d,
          source,
          [(t, t), (t, f), (f, f), (f, t)],
          cold: make,
        );
      }
    });

    test('④ 实时会话的晋升按开会话时的请求：像素在涂抹中途才挂上、拖动途中的请求开的会话，松手之后带缓存 ≡ 冷渲染', () async {
      const f = false, t = true;
      const steps = [(f, f), (f, t), (t, f), (t, t)];
      const local = NodeId('l_brush'), comp = NodeId('c_brush');
      final locals = sampleDocs(_w, _h)['locals']!.locals;
      final place = placeInto(local, comp);
      final docs = <(String, EditDocument Function())>[
        ('带降噪的文档', denoiseDoc),
        ('要重采样的文档', () => straightenDoc().copyWith(locals: locals)),
      ];

      /// 在 [ex] 上对 [d] 开实时会话（[r] 的属性），画一笔（中途调 [midway]）、松手。返回提交后的文档
      Future<EditDocument> paint(
        DocRenderExecutor ex,
        EditDocument d,
        DocRenderRequest r,
        int seed, {
        void Function()? midway,
      }) async {
        final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, r.outputLod!);
        final session = await ex.beginLive(
          r,
          apply: place.apply,
          targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id))],
        );
        final stroke = walkStroke(
          seed,
          const Vec2(_w / 2, _h / 2),
          within: const ui.Rect.fromLTWH(40, 40, _w - 80, _h - 80),
          points: 40,
          radius: 14,
        );
        try {
          (await session.update(strokePrefix(stroke, 20)))?.dispose();
          midway?.call();
          (await session.update(strokePrefix(stroke, 40)))?.dispose();
          final fin = strokeCommitted(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          promo.dispose();
          return place.apply(d, fin);
        } finally {
          session.cancel();
        }
      }

      // 这里看的是晋升的键：每一帧都出真实结果（没备好时在 update 里等）
      LiveSession.debugWaitForCoverage = true;
      addTearDown(() => LiveSession.debugWaitForCoverage = false);

      // ⓐ 像素在涂抹中途才挂上（RAW：界面上拿着金字塔的第 1 层）
      final px = await sourcePixelsOf(image);
      final level = await pyramidLevelFromPixels(shaders, px, 1);
      addTearDown(() {
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final src = CanonicalSource(level, info);
      for (final (name, make) in docs) {
        SourcePixels.attach(level, null);
        final d = make();
        final ex = DocRenderExecutor(shaders, cache: newCache());
        // 落笔前的文档在没有像素时各种请求都画过（检查点在缓存里）
        await sequence('$name，没有像素', ex, d, src, steps, cold: make);
        final committed = await paint(ex, d, req(d, src, lod), 81, midway: () => SourcePixels.attach(level, px));
        expect(src.pixels, isNotNull);
        for (final k in [1, 2]) {
          await sequence('$name，像素在涂抹中途挂上，松手之后，LOD $k', ex, committed, src, steps, k: k);
        }
      }

      // ⓑ 拖动途中的请求开的会话（全尺寸的标准图：两种降噪的做法像素不同）
      for (final (name, make) in docs) {
        final d = make();
        final ex = DocRenderExecutor(shaders, cache: newCache());
        final committed = await paint(ex, d, req(d, source, lod, transient: true), 82);
        await sequence('$name，拖动途中开的会话，松手之后', ex, committed, source, steps);
        // 反过来：正式的请求开的会话，之后拖动途中的请求不能拿到它的像素
        final ex2 = DocRenderExecutor(shaders, cache: newCache());
        final committed2 = await paint(ex2, d, req(d, source, lod), 83);
        await sequence('$name，正式的请求开的会话，松手之后', ex2, committed2, source, [(t, f), (t, t), (f, f), (f, t)]);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('⑤ 一次渲染进行到一半全尺寸的像素才挂上：这一次的键和像素都按没有像素；之后有像素的渲染 ≡ 冷渲染', () async {
      // 「有没有像素」在一次请求里只读一次：键（规范层、源图的层级、历史快照的子渲染）和像素出自同一个时刻。
      // 途中再去问源图的话，这一次按没有像素算出来的层级（把缩小图放大）会存在「有像素」的键下面，之后有像素的
      // 渲染命中它，画面一直是放大的那一张
      final px = await sourcePixelsOf(image);
      final level = await pyramidLevelFromPixels(shaders, px, 1);
      SourcePixels.attach(level, null);
      addTearDown(() {
        DocRenderExecutor.debugStepDelay = null;
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final src = CanonicalSource(level, info);
      const f = false, t = true;
      for (final (name, make) in <(String, EditDocument Function())>[
        ('要重采样的文档', straightenDoc),
        ('带降噪的文档', denoiseDoc),
        ('历史画笔 + 带降噪的快照', histDoc),
      ]) {
        for (final whole in [true, false]) {
          for (final k in [0, 1, 2]) {
            final what = '$name，${whole ? '整层' : 'tile'}，LOD $k';
            SourcePixels.attach(level, null);
            final d = make();
            // 参照：没有像素时的冷渲染
            final coldWhole = whole ? await wholeOf(DocRenderExecutor(shaders), req(make(), src, k)) : null;
            final coldTiles = whole ? null : await tilesOf(DocRenderExecutor(shaders), req(make(), src, k));
            final ex = DocRenderExecutor(shaders, cache: newCache());
            // 这一次渲染的第一个检查点上像素挂上：它的执行状态是按没有像素建的
            var attached = false;
            DocRenderExecutor.debugStepDelay = () async {
              if (attached) return;
              attached = true;
              SourcePixels.attach(level, px);
            };
            final Uint8List? gotWhole;
            final Map<TileId, Uint8List>? gotTiles;
            try {
              gotWhole = whole ? await wholeOf(ex, req(d, src, k)) : null;
              gotTiles = whole ? null : await tilesOf(ex, req(d, src, k));
            } finally {
              DocRenderExecutor.debugStepDelay = null;
            }
            expect(attached, isTrue, reason: '$what：这一次渲染没有经过检查点');
            expect(src.pixels, isNotNull);
            if (whole) {
              expect(listEquals(gotWhole, coldWhole), isTrue, reason: '$what：途中挂上像素的那一次 ≠ 没有像素的冷渲染');
            } else {
              sameTiles(gotTiles!, coldTiles!, '$what：途中挂上像素的那一次与没有像素的冷渲染');
            }
            // 之后（像素在了）：同一个缓存上各种请求都 ≡ 一开始就有像素的冷渲染
            for (final k2 in [k, if (k != 1) 1]) {
              await sequence('$what，之后 LOD $k2', ex, d, src, [(f, whole), (f, !whole), (t, f), (t, t)], cold: make, k: k2);
            }
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
