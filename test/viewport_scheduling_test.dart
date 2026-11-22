// 预览区的调度（阶段 6 子步骤 h）：优先级和让路（RenderScheduler）、基层（整图预览）的 LOD 和推迟、预加载、
// 连续修改时画面按顺序换上去。tile 本身的显示规则在 viewport_render_state_test.dart，随机序列在
// render/v2/schedule_random_test.dart。
//
// ① RenderScheduler：低优先级的任务在检查点等高优先级的结束；交互期间预加载取消、按帧限量的积压上限调小；空闲的判断。
// ② 基层：挂上之后先出草稿再出正式的一帧，并通知 overlay；LOD = 预览质量的那一层与「不低于屏幕上的物理像素」里
//    更细的；拖动中按拖动的边长；预览质量「低」不按屏幕补。
// ③ 视口被 tile 盖住时改文档：tile 先换上去（shownDoc 是新文档），基层推迟到空闲才画；缩小回去（基层重新看得见）
//    时马上画。主预览不在画面上时输出的几何变了：旧的基层放掉，回来先出新的。
// ④ 预加载：可见的都清晰、空闲之后，视口外一圈的 tile 进缓存（预加载的优先级）、不上屏；平移过去直接从缓存显示，
//    不重新渲染，显示过的变成普通条目；交互期间不做。前进方向那一侧先、多一排。
// ⑤ 连续的修改（上一笔还没渲染完就来下一笔）：中间的状态也换得上去，画面显示的文档按提交的顺序前进——不会
//    等到全部停下才一起出现。
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/viewport_harness.dart';

const int _w = 480, _h = 320;

/// 显示尺寸：缩放 1 时画面占 120×80 个物理像素上下（基层 LOD 2 正好够），放大 2 倍要 LOD 1，4 倍要 LOD 0
const _display = Size(40, 80 / 3);

/// 等到 [ok] 为真；超时返回 false
Future<bool> until(bool Function() ok, {int timeoutMs = 20000}) async {
  final sw = Stopwatch()..start();
  while (!ok()) {
    if (sw.elapsedMilliseconds > timeoutMs) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ui.Image image;
  late EditDocument doc;

  setUpAll(() async {
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    doc = sampleDocs(_w, _h)['locals']!;
    ViewportRenderNotifier.debugWarmup = false;
  });
  tearDownAll(() {
    ViewportRenderNotifier.debugWarmup = true;
    image.dispose();
  });
  setUp(() {
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
  });

  Future<ViewportHarness> harness({bool attach = true, bool matchScreen = false}) async {
    final h = await ViewportHarness.create(
      image: image,
      display: _display,
      idleEdge: 130,
      draggingEdge: 70,
      matchScreen: matchScreen,
      attach: attach,
    );
    addTearDown(h.dispose);
    return h;
  }

  EditDocument exposed(EditDocument d, double v) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  group('① RenderScheduler', () {
    test('低优先级的任务在检查点等高优先级的结束；同级、更低的不用等', () async {
      final s = RenderScheduler();
      final preview = s.begin(RenderLane.preview);
      final prefetch = s.begin(RenderLane.prefetch);
      expect(preview.pause(), isNull);
      final wait = prefetch.pause();
      expect(wait, isNotNull, reason: '整图预览在画：预加载等');
      final visible = s.begin(RenderLane.visible);
      final previewWait = preview.pause();
      expect(previewWait, isNotNull, reason: '可见的 tile 在画：整图预览等');
      expect(visible.pause(), isNull);
      var prefetchWoke = false, previewWoke = false;
      unawaited(wait!.then((_) => prefetchWoke = true));
      unawaited(previewWait!.then((_) => previewWoke = true));
      visible.end();
      await Future<void>.delayed(Duration.zero);
      expect(previewWoke, isFalse, reason: '可见的一批刚结束：显示它的那一帧先走');
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(previewWoke, isTrue);
      expect(prefetchWoke, isFalse, reason: '整图预览还没结束');
      preview.end();
      await Future<void>.delayed(Duration.zero);
      expect(prefetchWoke, isFalse);
      expect(prefetch.pause(), isNotNull, reason: '整图预览刚结束：新来问的也要等');
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(prefetchWoke, isTrue);
      expect(prefetch.pause(), isNull);
      prefetch.end();
      prefetch.end(); // 多调一次没有关系
      expect(s.debugActiveTasks, 0);
      expect(s.debugWaiting, 0);
    });

    test('交互：预加载取消、可见的不取消；画笔期间按帧限量的积压上限调小，拖滑块时不调', () {
      final s = RenderScheduler();
      addTearDown(() => GpuPacer.backlogMs = GpuPacer.kDefaultBacklogMs);
      final prefetch = s.begin(RenderLane.prefetch);
      final visible = s.begin(RenderLane.visible);
      expect(prefetch.cancelled, isFalse);
      s.interactionBegan();
      expect(s.interacting, isTrue);
      expect(prefetch.cancelled, isTrue);
      expect(visible.cancelled, isFalse);
      expect(GpuPacer.backlogMs, GpuPacer.kInteractiveBacklogMs);
      s.interactionEnded();
      expect(prefetch.cancelled, isFalse);
      expect(GpuPacer.backlogMs, GpuPacer.kDefaultBacklogMs);
      s.setDragging(true);
      expect(s.interacting, isTrue);
      expect(prefetch.cancelled, isTrue);
      expect(GpuPacer.backlogMs, GpuPacer.kDefaultBacklogMs);
      s.setDragging(false);
      visible.end();
      expect(GpuPacer.backlogMs, GpuPacer.kInteractiveBacklogMs, reason: '只剩预加载在画：积压上限调小');
      prefetch.end();
      expect(GpuPacer.backlogMs, GpuPacer.kDefaultBacklogMs);
    });

    test('空闲：没有交互、没有可见的渲染和整图预览，并且这样持续了一段时间', () async {
      final s = RenderScheduler();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(s.idleFor(const Duration(milliseconds: 20)), isTrue);
      final t = s.begin(RenderLane.visible);
      expect(s.canPrefetch, isFalse);
      expect(s.idleFor(Duration.zero), isFalse);
      t.end();
      expect(s.canPrefetch, isTrue);
      expect(s.idleFor(const Duration(milliseconds: 40)), isFalse, reason: '刚结束：还没空闲够久');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(s.idleFor(const Duration(milliseconds: 40)), isTrue);
      // 后台的渲染不算「忙」
      final b = s.begin(RenderLane.background);
      expect(s.idleFor(const Duration(milliseconds: 40)), isTrue);
      b.end();
    });

    test('直方图、缩略图（后台一档）：等可见的 tile 和整图预览，不等预加载；交互不取消它；turn() 等到轮到自己', () async {
      final s = RenderScheduler();
      final prefetch = s.begin(RenderLane.prefetch);
      final background = s.begin(RenderLane.background);
      expect(background.pause(), isNull, reason: '预加载在画：后台的不用等');
      expect(prefetch.pause(), isNotNull, reason: '后台的在画：预加载等');
      s.interactionBegan();
      expect(background.cancelled, isFalse);
      expect(prefetch.cancelled, isTrue);
      s.interactionEnded();
      final preview = s.begin(RenderLane.preview);
      var turned = false;
      unawaited(background.turn().then((_) => turned = true));
      await Future<void>.delayed(Duration.zero);
      expect(turned, isFalse, reason: '整图预览在画');
      // 整图预览结束的同时可见的一批开始了：接着等
      final visible = s.begin(RenderLane.visible);
      preview.end();
      await Future<void>.delayed(Duration.zero);
      expect(turned, isFalse, reason: '可见的 tile 在画');
      visible.end();
      await Future<void>.delayed(Duration.zero);
      expect(turned, isFalse, reason: '显示这一批的那一帧先走');
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(turned, isTrue);
      background.end();
      prefetch.end();
      expect(s.debugActiveTasks, 0);
      // 前面问过一次的那个预加载的等待：后台的刚结束，过了这一小段才放
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(s.debugWaiting, 0);
    });
  });

  group('② 基层', () {
    test('挂上之后出图并通知 overlay；LOD 的规则', () async {
      final h = await harness();
      final c = h.container;
      final gen0 = c.read(renderedPreviewGenerationProvider);
      h.setDoc(doc);
      await h.quiet(what: '第一帧');

      expect(h.state.base, isNotNull);
      expect(identical(h.state.baseDoc, doc), isTrue);
      expect(identical(h.state.shownDoc, doc), isTrue, reason: '没有 tile：画面就是基层');
      expect(identical(c.read(lastRenderedDocumentProvider), doc), isTrue);
      expect(c.read(developOutputProvider), isNotNull);
      expect(c.read(renderedPreviewGenerationProvider) - gen0, greaterThanOrEqualTo(2), reason: '草稿一帧、正式一帧');
      expect((h.state.base!.width, h.state.base!.height), (120, 80), reason: '预览边长 130：LOD 2');
      await h.expectShowsCurrent('第一帧');

      // 拖动中按拖动的边长（70 → LOD 3）
      expect(h.notifier.baseLodFor(doc, dragging: false), 2);
      expect(h.notifier.baseLodFor(doc, dragging: true), 3);

      // 画面在屏幕上占的物理像素比这一层多：按屏幕补（更细的一层）
      c.read(previewEdgesProvider.notifier).set((idle: 130, dragging: 70, matchScreen: true));
      // 屏幕上要 180×120 个物理像素（LOD 2 是 120×80，不够；LOD 1 是 240×160，够）：显示尺寸按这台设备的 DPR 取
      // （主机测试 3.0，手机 2.75，Windows 1.25——写死 90×60 时 Windows 上只要 112 个像素，LOD 2 就够了）
      final big = Size(180 / h.dpr, 120 / h.dpr);
      c.read(hiResDisplaySizeProvider.notifier).set(big);
      final need = (big.width * h.dpr, big.height * h.dpr);
      final lod = h.notifier.baseLodFor(doc, dragging: false);
      expect(lod, lessThan(2), reason: '屏幕上要 ${need.$1}×${need.$2} 个像素');
      expect(_w / (1 << lod), greaterThanOrEqualTo(need.$1), reason: '基层不低于屏幕上的物理像素');
      expect(_w / (1 << (lod + 1)), lessThan(need.$1), reason: '也不多一层');
      await h.quiet(what: '按屏幕补');
      expect(h.state.base!.width, (_w / (1 << lod)).ceil());
      expect(h.notifier.baseLodFor(doc, dragging: true), 3, reason: '拖动中可以临时粗几层');

      // 预览质量「低」：用户要的省电档，不按屏幕补
      c.read(previewEdgesProvider.notifier).set((idle: 130, dragging: 70, matchScreen: false));
      expect(h.notifier.baseLodFor(doc, dragging: false), 2);
      await h.quiet(what: '低质量');
      expect(h.state.base!.width, 120);
    });

    test('主预览不在画面上时不画基层；这期间输出的几何变了，旧的基层放掉', () async {
      final h = await harness();
      h.setDoc(doc);
      await h.quiet();
      final before = h.state.base;
      expect(before, isNotNull);
      h.notifier.detachBase();
      // 不在画面上：只是调色，基层留着（回来时顶一下）
      h.setDoc(exposed(doc, 0.4));
      await h.quiet();
      expect(identical(h.state.base, before), isTrue, reason: '不在画面上：不画');
      // 裁剪：画幅变了，旧的基层不能拉伸到新的画幅里
      final cropped = doc.copyWith(
        geometry: doc.geometry.copyWith(crop: const CropBox(x: 0.1, y: 0.1, width: 0.5, height: 0.8)),
      );
      h.setDoc(cropped);
      expect(h.state.base, isNull);
      h.notifier.attachBase();
      await h.quiet();
      expect(identical(h.state.baseDoc, cropped), isTrue);
      await h.expectShowsCurrent('回到主预览');
    });
  });

  group('③ 被 tile 盖住时的基层', () {
    test('tile 先换上去，基层推迟到空闲；缩小回去时马上画', () async {
      final h = await harness();
      final p1 = doc, p2 = exposed(doc, 0.3), p3 = exposed(doc, 0.6);
      h.setDoc(p1);
      h.view(4);
      await h.quiet(what: '放大');
      expect(h.state.complete, isTrue);
      expect(identical(h.state.baseDoc, p1), isTrue);

      final sw = Stopwatch()..start();
      h.setDoc(p2);
      expect(await until(() => h.state.complete), isTrue);
      expect(identical(h.state.shownDoc, p2), isTrue, reason: '看得见的是 tile：它们已经是新文档');
      if (sw.elapsed < ViewportRenderNotifier.kHiddenBaseDelay) {
        expect(identical(h.state.baseDoc, p1), isTrue, reason: '基层被盖着：不急着画');
      }
      await h.quiet(what: '空闲之后');
      expect(sw.elapsed, greaterThanOrEqualTo(ViewportRenderNotifier.kHiddenBaseDelay));
      expect(identical(h.state.baseDoc, p2), isTrue, reason: '空闲了：基层补上');
      await h.expectShowsCurrent('空闲之后');

      // 改完马上缩小：基层重新看得见，不等空闲
      h.setDoc(p3);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final sw2 = Stopwatch()..start();
      h.view(1);
      expect(await until(() => identical(h.state.baseDoc, p3)), isTrue);
      expect(sw2.elapsed, lessThan(ViewportRenderNotifier.kHiddenBaseDelay), reason: '重新看得见：马上画');
      await h.quiet();
      await h.expectShowsCurrent('缩小之后');
    });
  });

  group('④ 预加载', () {
    DocRenderRequest req(ViewportHarness h, EditDocument d, int lod) => DocRenderRequest(
      document: d,
      purpose: DocPurpose.viewport,
      source: CanonicalSource(h.image, d.source),
      outputLod: lod,
    );

    test('视口外一圈的 tile 进缓存、不上屏；平移过去直接显示，显示过的变成普通条目', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      h.setDoc(doc);
      h.view(4, const Offset(0.5, 0.5));
      await h.quiet(what: '放大并预加载');
      final lod = h.displayLod(doc, 4);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
      final visible = h.visible(doc, lod);
      expect(h.state.tiles.keys.toSet(), visible.toSet());
      final ring = prefetchStrips(layer, visible, Offset.zero).expand((s) => s).toSet();
      expect(ring, isNotEmpty);
      expect(ring.intersection(visible.toSet()), isEmpty);
      expect(h.notifier.debugPrefetched, greaterThan(0));
      final keys = await DocRenderExecutor(h.shaders).tileKeys(req(h, doc, lod), ring);
      for (final id in ring) {
        expect(cache.contains(CacheKind.finalTile, keys[id]!), isTrue, reason: '$id 应当预加载好了');
        expect(h.state.tiles.containsKey(id), isFalse, reason: '$id 不在视口里：不上屏');
      }
      expect(cache.prioritiesOf(CacheKind.finalTile), contains(CachePriority.prefetch));

      // 平移一个 tile 的距离：新露出来的都在那一圈里，直接从缓存显示
      final puts = cache.putsOf(CacheKind.finalTile);
      final step = 64 / layer.bounds.width;
      h.view(4, Offset(0.5 + step, 0.5));
      expect(await until(() => h.state.complete, timeoutMs: 5000), isTrue);
      final now = h.visible(doc, lod).toSet();
      expect(now.difference(visible.toSet()), isNotEmpty, reason: '平移露出了新的 tile');
      expect(now.difference(visible.toSet()).difference(ring), isEmpty, reason: '新露出来的都预加载过');
      expect(cache.putsOf(CacheKind.finalTile), puts, reason: '没有重新渲染');
      await h.expectShowsCurrent('平移到预加载过的地方');
      // 显示过了：按普通条目淘汰（没显示过的预加载条目先走）
      final shownKeys = await DocRenderExecutor(h.shaders).tileKeys(req(h, doc, lod), now);
      for (final id in now) {
        expect(cache.contains(CacheKind.finalTile, shownKeys[id]!), isTrue);
      }
      await h.quiet(what: '平移之后');
    });

    test('交互期间不预加载；结束、空闲之后才做', () async {
      final h = await harness();
      h.setDoc(doc);
      h.scheduler.interactionBegan();
      h.view(4, const Offset(0.4, 0.5));
      expect(await until(() => h.state.complete), isTrue);
      h.notifier.debugPrefetched = -1;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(h.notifier.debugPrefetched, -1, reason: '画笔期间不预加载');
      h.scheduler.interactionEnded();
      await h.quiet(what: '交互结束之后');
      expect(h.notifier.debugPrefetched, greaterThan(0));
    });

    test('一圈按侧分批：前进方向那一侧排在最前、多一排；单 tile 的层没有', () {
      final layer = TileLayer.output(const Size2i(640, 640), 0); // 10×10 个 64 的 tile
      List<TileId> t(Iterable<(int, int)> cells) => [for (final c in cells) TileId(TileSpace.output, 0, c.$1, c.$2)];
      final visible = t([(4, 4), (5, 4), (4, 5), (5, 5)]);
      final still = prefetchStrips(layer, visible, Offset.zero);
      final all = still.expand((s) => s).toSet();
      expect(all.length, 12, reason: '2×2 外面一圈是 12 个');
      expect(all.every((id) => id.ix >= 3 && id.ix <= 6 && id.iy >= 3 && id.iy <= 6), isTrue);
      // 往右平移：右边那一列先，而且是两列
      final right = prefetchStrips(layer, visible, const Offset(10, 0));
      expect(right.first.map((id) => id.ix).toSet(), {6, 7});
      expect(right.first.map((id) => id.iy).toSet(), {4, 5});
      // 靠着层的边：外面没有 tile 的那一侧不出现
      final corner = prefetchStrips(layer, t([(0, 0)]), Offset.zero).expand((s) => s).toSet();
      expect(corner, t([(1, 0), (0, 1), (1, 1)]).toSet());
      expect(prefetchStrips(TileLayer.output(const Size2i(90, 60), 0), t([(0, 0)]), Offset.zero), isEmpty);
    });
  });

  group('⑤ 连续的修改', () {
    late ui.Image big;
    late EditDocument p0;
    const bw = 1600, bh = 1200;

    setUpAll(() async {
      big = await photoLikeSource(bw, bh, sensorNoise: 2);
      // 渲染一个 tile 层要几百毫秒的文档：镜头 + 栅格局部调整（与「复用旧参数」的回归用例同一种组合）
      const mw = 512, mh = 384;
      final mask = Uint8List(mw * mh);
      for (var y = 0; y < mh; y++) {
        for (var x = 0; x < mw ~/ 2; x++) {
          mask[y * mw + x] = 255;
        }
      }
      final asset = MaskAsset(mask, mw, mh);
      p0 = EditDocument(
        source: sourceOf(bw, bh),
        geometry: const DocumentGeometry(
          lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: 0.1),
        ),
        locals: [
          LocalAdjustment(
            id: const NodeId('l_sam'),
            components: [
              RasterComponent(
                id: const NodeId('c_sam'),
                asset: AssetRef(asset.id, mw, mh, mask),
                frame: RasterFrame.covering(bw.toDouble(), bh.toDouble(), mw, mh),
              ),
            ],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
          ),
        ],
      );
    });
    tearDownAll(() => big.dispose());

    EditDocument withClones(int n) => p0.copyWith(
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_test'),
            strokes: [
              for (var i = 0; i < n; i++)
                RetouchStroke(
                  stroke: Stroke(
                    id: NodeId('s_$i'),
                    radius: 0.04 * bw,
                    hardness: 1,
                    points: StrokePoints.fromVecs([Vec2((0.3 + 0.12 * i) * bw, 0.6 * bh)]),
                  ),
                  toolId: 'clone',
                  toolVersion: 1,
                  data: const OffsetToolData(Vec2(0, -0.3 * bh)),
                ),
            ],
          ),
        ],
      ),
    );

    test('上一笔还没渲染完就来下一笔：中间的状态也换得上去，按提交的顺序', () async {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      // 基层 LOD 2（400×300），放大到 LOD 0：整层一个 tile（1600×1200）
      final h = await ViewportHarness.create(image: big, display: const Size(100, 75), idleEdge: 400, draggingEdge: 200);
      addTearDown(h.dispose);
      final docs = [for (var i = 0; i <= 4; i++) withClones(i)];
      h.setDoc(docs[0]);
      var zoom = 1.0;
      while (h.displayLod(docs[0], zoom) > 0) {
        zoom *= 1.25;
      }
      h.view(zoom);
      await h.quiet(what: '放大', timeoutMs: 180000);
      expect(h.state.complete, isTrue);

      // 一个 tile 层渲染一次要多久（GPU 后端上画得快：拖长）
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      final renderMs = await slowRendersTo(
        120,
        () => h.coldTiles(docs[1], 0, [const TileId(TileSpace.output, 0, 0, 0)]),
      );
      expect(renderMs, greaterThanOrEqualTo(120), reason: '渲染太快（$renderMs ms），测不到');

      // 画面显示过哪些文档（按出现的顺序）
      final shown = <int>[];
      final sub = h.container.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, next) {
        final i = docs.indexWhere((d) => identical(d, next));
        if (i >= 0 && (shown.isEmpty || shown.last != i)) shown.add(i);
      });
      addTearDown(sub.close);
      // 连画四笔，间隔是渲染时间的一半：每一笔都落在上一笔的渲染中间
      for (var i = 1; i <= 4; i++) {
        h.setDoc(docs[i]);
        await Future<void>.delayed(Duration(milliseconds: renderMs ~/ 2));
      }
      await h.quiet(what: '画完', timeoutMs: 180000);
      expect(shown.last, 4, reason: '最后是全部四笔');
      for (var i = 1; i < shown.length; i++) {
        expect(shown[i], greaterThan(shown[i - 1]), reason: '按提交的顺序前进：$shown');
      }
      expect(shown.length, greaterThanOrEqualTo(2), reason: '中间的状态也换上去过：$shown');
      expect(shown.first, lessThan(4), reason: '不是等到全部画完才一起出现：$shown');
      await h.expectShowsCurrent('画完');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
