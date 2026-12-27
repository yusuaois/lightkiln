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
// ⑥ 拖滑块途中 tile 粗一层（Android 上默认开）：改了参数才降；整批到齐才换层，视口一直被盖着；拖动中的 tile ≡
//    那一层的冷渲染；松手后回到原来的层、≡ 冷渲染；粗一层就是基层时不降。
// ⑦ 预加载按实测的 tile 耗时自动关：预加载每画完一侧量一次；超过上限就停、之后不画视口外那一圈，隔一阵再画
//    一侧重新量；补画新 tile 的批只记下来备查，不进估计。
// ⑧ 整层放不进一张纹理的照片（很宽的；宽照片一个像素占两个纹素，早一半）：基层退到放得下的那一层，看得见的
//    tile 照样到齐。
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
import 'package:e4pix/render/gpu_limits.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/utils/monotonic.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';
import 'helpers/wide_samples.dart';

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

  final coarseDefault = ViewportRenderNotifier.dragCoarserTiles;
  final maxTileMsDefault = ViewportRenderNotifier.prefetchMaxTileMs;

  setUpAll(() async {
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    doc = sampleDocs(_w, _h)['locals']!;
    ViewportRenderNotifier.debugWarmup = false;
  });
  tearDownAll(() {
    ViewportRenderNotifier.debugWarmup = true;
    image.dispose();
  });
  // ①–⑤ 按「不降层、视口外那一圈一直画」跑（主机的软件光栅化画一个 tile 就超过自动关的上限；降层在 Android
  // 上默认开）；⑥ ⑦ 自己打开
  setUp(() {
    ViewportRenderNotifier.dragCoarserTiles = false;
    ViewportRenderNotifier.prefetchMaxTileMs = double.infinity;
    addTearDown(() {
      ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    });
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

  /// 选中输出 LOD [lod] 的缩放。随测试环境的 DPR 不同（主机 3.0、手机 2.75、Windows 的 GPU 上 1.25），不能写死
  double zoomFor(ViewportHarness h, EditDocument d, int lod) {
    for (var z = 1.0; z < 64; z *= 1.19) {
      if (h.displayLod(d, z) == lod) return z;
    }
    fail('找不到选中 LOD $lod 的缩放');
  }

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

    test('没有东西要上屏的任务结束（presents: false）：比它低的不留宽限，马上接着做', () async {
      final s = RenderScheduler();
      final visible = s.begin(RenderLane.visible);
      final preview = s.begin(RenderLane.preview);
      final wait = preview.pause();
      expect(wait, isNotNull);
      var woke = false;
      unawaited(wait!.then((_) => woke = true));
      visible.end(presents: false);
      await Future<void>.delayed(Duration.zero);
      expect(woke, isTrue, reason: '什么都没有换上的一批结束：等着的马上接着做');
      expect(preview.pause(), isNull);
      // 之前结束的任务留下的宽限不受它影响
      final again = s.begin(RenderLane.visible)..end();
      expect(preview.pause(), isNotNull, reason: '有东西要上屏的一批刚结束：照旧等');
      s.begin(RenderLane.visible).end(presents: false);
      expect(preview.pause(), isNotNull, reason: '前一批留下的宽限还在');
      again.end();
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 20));
      expect(preview.pause(), isNull);
      preview.end();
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

    test('宽限期、空闲按单调时钟算：与系统时间无关（第 14 项 b）', () async {
      // 原来这两处用 DateTime.now()：系统时间往回调一小时，「到这一刻之前都让着」就成立一小时，等着的直方图、
      // 预加载一直不恢复；「上一次忙到现在」是负的，一直不算空闲。这里把单调时钟换成假的，看调度器只认它
      var now = const Duration(seconds: 100);
      debugMonotonicNow = () => now;
      addTearDown(() => debugMonotonicNow = null);
      final s = RenderScheduler();
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isTrue, reason: '还没有忙过');

      final visible = s.begin(RenderLane.visible);
      final background = s.begin(RenderLane.background);
      expect(background.pause(), isNotNull, reason: '可见的在画');
      visible.end();
      // 刚结束：宽限期里还等着
      expect(background.pause(), isNotNull, reason: '显示它的那一帧先走');
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isFalse);
      // 过了宽限期（只动单调时钟；系统时间这时怎么变都不相干）
      now += RenderScheduler.kPresentGrace + const Duration(milliseconds: 1);
      expect(background.pause(), isNull, reason: '宽限期按单调时钟过去了');
      background.end();
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isFalse, reason: '离上一次忙还不到 500 ms');
      now += RenderScheduler.kIdleBeforePrefetch;
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isTrue);
      // 时钟不动：一直不算过了宽限期（不看 DateTime）
      final v2 = s.begin(RenderLane.visible);
      final b2 = s.begin(RenderLane.background);
      v2.end();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(b2.pause(), isNotNull, reason: '假的时钟没有走：宽限期没有过（真的时间过了 80 ms 不算）');
      now += const Duration(milliseconds: 50);
      expect(b2.pause(), isNull);
      b2.end();
    });

    test('宽限期正好在判断的那一刻到头：判成「要等」的任务一定有人叫醒（时钟在两次读之间走过了点）', () async {
      // 调度器先看「还在宽限期里，要等」，再算「定时器还要多久」。两处各读一次时钟的话，宽限期在这两次读之间到头时，
      // 前一次判成要等、后一次算出来已经过了点而不设定时器：等着的任务没有人叫醒，之后没有别的任务结束就一直停着
      // （随机测试里撞到过：基层、会话的备料停在检查点上，调度器里没有更高一档的任务）。时钟换成每读一次走 2 µs 的
      var now = const Duration(seconds: 100);
      var step = Duration.zero;
      debugMonotonicNow = () {
        final t = now;
        now += step;
        return t;
      };
      addTearDown(() => debugMonotonicNow = null);
      const us = Duration(microseconds: 1);

      // ① 问「要不要等」的那一刻（`pause`）
      final s = RenderScheduler();
      final visible = s.begin(RenderLane.visible);
      final preview = s.begin(RenderLane.preview);
      visible.end(); // 宽限期到 now + kPresentGrace
      now += RenderScheduler.kPresentGrace - us; // 离到头还差 1 µs
      step = us * 2;
      final wait = preview.pause();
      expect(wait, isNotNull, reason: '还在宽限期里：要等');
      step = Duration.zero;
      now += const Duration(seconds: 1);
      var woke = false;
      unawaited(wait!.then((_) => woke = true));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(woke, isTrue, reason: '① 判成要等之后宽限期到头了：没有人叫醒');
      preview.end();
      expect(s.debugWaiting, 0);
    });

    test('宽限期正好在定时器到点的那一刻到头（被后一个结束的任务延长过）：等着的任务照样有人叫醒', () async {
      var now = const Duration(seconds: 100);
      var step = Duration.zero;
      debugMonotonicNow = () {
        final t = now;
        now += step;
        return t;
      };
      addTearDown(() => debugMonotonicNow = null);
      const us = Duration(microseconds: 1);
      // 定时器到点叫醒的那一刻（`_wake`）：定时器是按延长之前的时刻设的
      final s2 = RenderScheduler();
      final v1 = s2.begin(RenderLane.visible);
      final p1 = s2.begin(RenderLane.preview), p2 = s2.begin(RenderLane.preview);
      v1.end();
      final w1 = p1.pause(), w2 = p2.pause(); // 定时器按这一刻的宽限期设下
      expect(w1 != null && w2 != null, isTrue);
      final v2 = s2.begin(RenderLane.visible);
      now += const Duration(microseconds: 1500);
      final extended = now + RenderScheduler.kPresentGrace;
      v2.end(); // 宽限期延长 1.5 ms
      // 真的定时器大约 41 ms 之后到点；那时假的时钟正好在延长后的宽限期到头前 1 µs，每读一次走 2 µs
      now = extended - us;
      step = us * 2;
      var woke2 = 0;
      unawaited(w1!.then((_) => woke2++));
      unawaited(w2!.then((_) => woke2++));
      await Future<void>.delayed(RenderScheduler.kPresentGrace + const Duration(milliseconds: 30));
      step = Duration.zero;
      now += const Duration(seconds: 1);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(woke2, 2, reason: '② 定时器到点时判成还要等、却没有再设定时器：没有人叫醒');
      p1.end();
      p2.end();
      expect(s2.debugWaiting, 0);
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

  test('② 补：从解码缓存取回的 RAW（像素后到）：细一层的源图在像素到了之后预热', () async {
    // 阶段 6 审查的收尾，第 11 项。RAW 的源图是「缩小图（金字塔的第 m 层）+ 全尺寸的像素」；第一帧正式的基层出来
    // 之后空闲时预热细一层（m − 1）。从解码缓存取回来的图开始时没有像素，预热什么都做不了——原来这时就记下
    // 「这张图预热过了」，像素之后挂到同一张图上，再也不重试
    const fw = 960, fh = 640;
    final info = sourceOf(fw, fh);
    final full = await photoLikeSource(fw, fh);
    final bytes = (await full.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    full.dispose();
    final px = SourcePixels.copyOf(bytes, fw, fh);
    final shaders = await loadShaderRegistry();
    // 界面上拿着的是第 2 层（240×160）：细一层是第 1 层
    final level = await pyramidLevelFromPixels(shaders, px, 2);
    SourcePixels.attach(level, null);
    addTearDown(() {
      SourcePixels.attach(level, null);
      level.dispose();
      px.release();
    });
    final h = await ViewportHarness.create(image: level, display: const Size(240, 160));
    addTearDown(h.dispose);
    final cache = h.container.read(renderCacheProvider);
    final d = EditDocument(source: info, develop: const DevelopParams(exposure: 0.2));
    h.setDoc(d);
    await h.quiet(what: '没有像素时的第一帧');
    expect(h.state.base, isNotNull);

    // 像素到了：挂在同一张图上（app 里这时 hiResSourceProvider 变了，基层再核对一遍；这里用另一个会让基层
    // 重来的入口代替）
    SourcePixels.attach(level, px);
    h.container.read(previewEdgesProvider.notifier).set((idle: 2400, dragging: 800, matchScreen: true));
    await h.quiet(what: '像素挂上之后');
    final again = await DocRenderExecutor(h.shaders, cache: cache).prewarmFinerLevel(CanonicalSource(level, info));
    expect(again, isFalse, reason: '细一层应当已经在缓存里（视口在像素到了之后预热过）');
    expect(cache.countOf(CacheKind.sourceLevel), greaterThan(0));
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

    test('放大着改一次文档：被 tile 盖住的基层画完之后预加载不重新等，可见的那一批到齐时安排的那一次照做', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(4, const Offset(0.5, 0.5));
      await h.quiet(what: '放大并预加载');
      expect(h.state.base, isNotNull);
      final arms = h.notifier.debugPrefetchArms;
      h.notifier.debugPrefetched = -1;
      final d1 = doc.copyWith(develop: doc.develop.copyWith(exposure: doc.develop.exposure + 0.2));
      h.setDoc(d1);
      await h.quiet(what: '改了曝光');
      expect(identical(h.state.baseDoc, d1), isTrue, reason: '被盖住的基层空闲之后画了');
      expect(h.notifier.debugPrefetchArms - arms, 1, reason: '被盖住的基层画完又安排了一次预加载');
      expect(h.notifier.debugPrefetched, isNot(-1), reason: '预加载没有做');
      await h.expectShowsCurrent('改了曝光');
      // 基层看得见的时候（缩小到适应窗口再改）照旧：它画完之后安排
      h.view(1);
      await h.quiet(what: '缩小');
      final arms1 = h.notifier.debugPrefetchArms;
      h.setDoc(doc);
      await h.quiet(what: '适应窗口改回去');
      expect(h.notifier.debugPrefetchArms - arms1, greaterThanOrEqualTo(1));
      await h.expectShowsCurrent('适应窗口改回去');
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

    test('整批替换进行中视口变了：画完一个 tile 之后就让位（按帧限量开着、整批一起交的时候也是）', () async {
      // 替换画面上过时 tile 的一批是整批一起交的；按帧限量开着时（Impeller）执行器把画好的 tile 留到最后才交给
      // onTile。原来「画过至少一个 tile 之后让位」数的是 onTile 的次数：这样的一批里它一直是 0，视口变了也要把
      // 旧视口的 tile 全部画完（阶段 6 审查的收尾，第 8 项 a）。主机上把按帧限量强制打开
      GpuPacer.debugEnabled = true;
      ViewportRenderNotifier.debugPrefetch = false; // 只看可见的那一批往缓存里放了什么
      addTearDown(() {
        GpuPacer.debugEnabled = null;
        ViewportRenderNotifier.debugPrefetch = true;
        DocRenderExecutor.debugStepDelay = null;
      });
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.3, 0.3));
      await h.quiet(what: '放大');
      final old = h.visible(doc, 0);
      if (old.length < 3) {
        markTestSkipped('这个环境里一屏只有 ${old.length} 个 tile（DPR 低）：量不到「画到一半」');
        return;
      }
      // 把渲染拖长，改一次文档：整批替换
      final next = exposed(doc, 0.3);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 10));
      final before = cache.putsOf(CacheKind.finalTile);
      h.setDoc(next);
      expect(await until(() => cache.putsOf(CacheKind.finalTile) > before), isTrue, reason: '这一批画完了第一个 tile');
      // 平移到另一处：旧视口的 tile 不再需要，这一批应当在下一个检查点结束
      h.view(z0, const Offset(0.7, 0.7));
      await h.quiet(what: '平移之后');
      DocRenderExecutor.debugStepDelay = null;
      // 旧视口里、新视口看不见的 tile 有几个被画出来放进了缓存
      final now = h.visible(next, 0).toSet();
      final keys = DocRenderExecutor(h.shaders).debugKeys(
        DocRenderRequest(
          document: next,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(h.image, next.source),
          outputLod: 0,
        ),
        tiles: old,
      );
      final gone = [for (final id in old) if (!now.contains(id)) id];
      final rendered = gone.where((id) => cache.contains(CacheKind.finalTile, keys['final:$id']!)).length;
      expect(gone.length, greaterThanOrEqualTo(3), reason: '平移得够远');
      expect(rendered, lessThanOrEqualTo(2), reason: '视口变了之后这一批还把旧视口的 tile 画完了（$rendered / ${gone.length}）');
      await h.expectShowsCurrent('平移之后');
    });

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

  group('⑥ 拖滑块途中 tile 粗一层', () {
    setUp(() => ViewportRenderNotifier.dragCoarserTiles = true);

    /// 视口是不是被 [st] 里某一层的 tile 盖满
    bool covered(ViewportHarness h, ViewportRenderState st, EditDocument d) =>
        [0, 1].any((lod) => h.visible(d, lod).every(st.tiles.containsKey));

    test('改了参数才降；整批换层、视口一直盖着；拖动中 ≡ 粗一层的冷渲染；松手后回到原来的层', () async {
      final h = await harness();
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0);
      await h.quiet(what: '放大');
      expect(h.displayLod(doc, z0), 0);
      expect(h.notifier.baseLodFor(doc, dragging: false), 2);
      expect(h.state.complete, isTrue);
      expect(h.state.levels, {0});
      final fine = h.visible(doc, 0), coarse = h.visible(doc, 1);
      // 视口很小的时候（DPR 低的环境）两层可见的 tile 可以一样多
      expect(coarse.length, lessThanOrEqualTo(fine.length), reason: '粗一层的 tile 不会更多');

      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);

      // 按下滑块、还没有改参数：什么都不变
      h.setDragging(true);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(h.state.levels, {0}, reason: '还没有改参数：不降');
      expect(h.state.complete, isTrue);

      // 拖动：连着改几次
      EditDocument? last;
      for (var i = 1; i <= 5; i++) {
        last = exposed(doc, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue, reason: '拖动中的最后一个值上屏');
      expect(h.state.levels, {1}, reason: '拖动中画的是粗一层');
      expect(h.state.tiles.keys.toSet(), coarse.toSet());
      for (final st in seen) {
        expect(covered(h, st, doc), isTrue, reason: '换层的途中视口不能露出基层：${st.tiles.keys}');
        // 两层同时在画面上的时候只能是一瞬间的中间状态；新的一层没有到齐之前不放旧的
        if (st.levels.length == 1 && st.levels.single == 1) {
          expect(coarse.every(st.tiles.containsKey), isTrue, reason: '粗一层整批到齐才换');
        }
      }
      // 拖动途中的 tile ≡ 粗一层按拖动途中的请求冷渲染
      final coldCoarse = await h.coldTiles(last!, 1, coarse, transient: true);
      for (final id in coarse) {
        expect(
          ViewportHarness.samePixels(await pixelsOf(h.state.tiles[id]!), coldCoarse[id]!),
          isTrue,
          reason: '拖动中的 tile $id 与冷渲染不同',
        );
      }

      // 松手：先不算清晰，原来那一层整批到齐再换回来
      seen.clear();
      final released = exposed(doc, 0.55);
      h.setDoc(released);
      h.setDragging(false);
      expect(h.state.complete, isFalse, reason: '画面上还是粗一层的 tile：不算清晰');
      await h.quiet(what: '松手之后');
      expect(h.state.levels, {0});
      expect(h.state.complete, isTrue);
      for (final st in seen) {
        expect(covered(h, st, doc), isTrue, reason: '松手换回去的途中视口不能露出基层：${st.tiles.keys}');
        if (st.complete) expect(st.levels, {0}, reason: '到齐 = 原来那一层');
      }
      await h.expectShowsCurrent('松手之后');
    });

    test('粗一层就是基层时不降；关掉开关时不降', () async {
      final h = await harness();
      h.setDoc(doc);
      // 放大到 LOD 1：再粗一层就是基层（LOD 2）
      h.view(zoomFor(h, doc, 1));
      await h.quiet(what: '放大 2 倍');
      expect(h.state.levels, {1});
      h.setDragging(true);
      final d1 = exposed(doc, 0.2);
      h.setDoc(d1);
      expect(await until(() => identical(h.state.shownDoc, d1)), isTrue);
      expect(h.state.levels, {1}, reason: '没有层可降');
      h.setDragging(false);
      await h.quiet(what: '松手');
      await h.expectShowsCurrent('没有层可降');

      ViewportRenderNotifier.dragCoarserTiles = false;
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: '放大到 LOD 0');
      h.setDragging(true);
      final d2 = exposed(doc, 0.4);
      h.setDoc(d2);
      expect(await until(() => identical(h.state.shownDoc, d2)), isTrue);
      expect(h.state.levels, {0}, reason: '开关关着：拖动中还是原来的层');
      h.setDragging(false);
      await h.quiet(what: '松手');
      await h.expectShowsCurrent('开关关着');
    });

    test('空闲时把粗一层的中间结果备好：拖动的每一步都不再算 warp 和蒙版；备好的不重备', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      // 蒙版不随曝光变的文档（带明亮度范围组件的局部调整读调色之后的图，它的蒙版每一步本来就要重算）
      final doc = sampleDocs(_w, _h)['locals']!;
      final plain = doc.copyWith(
        locals: [
          for (final l in doc.locals)
            if (!l.components.any((c) => c is LuminanceRangeComponent)) l,
        ],
      );
      expect(plain.locals.length, greaterThanOrEqualTo(2));
      h.setDoc(plain);
      h.view(zoomFor(h, plain, 0));
      await h.quiet(what: '放大，空闲');
      final coarse = h.visible(plain, 1);
      expect(h.notifier.debugCoarsePrewarm.tiles, coarse.length, reason: '粗一层可见的 tile 都备了');
      // 粗一层的 warp 结果、组件在输出空间的覆盖率都在缓存里了（按拖动途中的请求的键）。6i 起缓存里放的是
      // 每个带纹理的组件的覆盖率（`covO:`），蒙版本身不再是一张图
      final keys = DocRenderExecutor(h.shaders).debugKeys(
        DocRenderRequest(
          document: plain,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(h.image, plain.source),
          outputLod: 1,
          transient: true,
        ),
        tiles: coarse,
      );
      final masks = keys.keys.where((k) => k.startsWith('covO:')).toList();
      expect(masks, isNotEmpty, reason: '样例文档有带画笔的局部调整');
      for (final e in keys.entries) {
        if (e.key.startsWith('warped:')) expect(cache.contains(CacheKind.warped, e.value), isTrue, reason: e.key);
        if (e.key.startsWith('covO:')) expect(cache.contains(CacheKind.mask, e.value), isTrue, reason: e.key);
      }

      // 拖动：每一步只有调色之后的 pass，warp 的结果和蒙版一个都不用再放
      final warped = cache.putsOf(CacheKind.warped), mask = cache.putsOf(CacheKind.mask);
      h.setDragging(true);
      EditDocument? last;
      for (var i = 1; i <= 4; i++) {
        last = exposed(plain, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue);
      expect(h.state.levels, {1});
      expect(cache.putsOf(CacheKind.warped), warped, reason: '拖动中没有重算 warp');
      expect(cache.putsOf(CacheKind.mask), mask, reason: '拖动中没有重算蒙版');
      h.setDoc(plain);
      h.setDragging(false);
      await h.quiet(what: '松手，空闲');
      expect(h.notifier.debugCoarsePrewarm.tiles, 0, reason: '已经备好的不重备');
      await h.expectShowsCurrent('松手之后');
    });

    test('带恢复历史画面：空闲时备好的粗一层带上快照的画面；拖动中、松手后细一层到齐时子图一个矩形都不算', () async {
      final h = await harness();
      final d = historyRestoreDocs(_w, _h)['restore']!;
      h.setDoc(d);
      h.view(zoomFor(h, d, 0));
      await h.quiet(what: '放大，空闲');
      expect(h.state.levels, {0});
      expect(h.notifier.debugCoarsePrewarm.tiles, greaterThan(0), reason: '空闲时备了粗一层');
      final ex = h.notifier.debugExecutor!;
      final rects = ex.debugSnapshotRects;
      expect(rects, greaterThan(0));
      h.setDragging(true);
      EditDocument? last;
      for (var i = 1; i <= 5; i++) {
        last = exposed(d, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue);
      expect(h.state.levels, {1});
      expect(ex.debugSnapshotRects, rects, reason: '拖动中快照的画面都从缓存取');
      // 松手：细一层到齐时还没有空闲下来（预加载的一圈不存快照的画面，它之后会再算）
      h.setDoc(exposed(d, 0.55));
      h.setDragging(false);
      expect(await until(() => h.state.complete && h.state.levels.length == 1 && h.state.levels.contains(0)), isTrue);
      expect(ex.debugSnapshotRects, rects, reason: '细一层的快照的画面也从缓存取');
      await h.quiet(what: '松手之后');
      await h.expectShowsCurrent('松手之后');
    });

    test('备粗一层是客人（第 10 项 a）：缓存满的时候不挤掉不在画的组件的覆盖率，不提升预加载的条目', () async {
      // 执行器层面：一份带两个画笔局部调整的文档，先正式画一遍 LOD 0（缓存里有两个组件的覆盖率），把预算收到
      // 刚好放满，再按拖动途中的请求备 LOD 1 的中间结果
      final h = await harness();
      final base = sampleDocs(_w, _h)['locals']!;
      final brushes = [for (final l in base.locals) if (l.components.any((c) => c is BrushComponent)) l];
      expect(brushes, isNotEmpty);
      final d = base.copyWith(
        locals: [
          ...base.locals,
          localOf('l_second', [
            BrushComponent(
              id: const NodeId('c_second'),
              strokes: [strokeOf('s_second', const [Vec2(60, 200), Vec2(260, 240)], radius: 30)],
            ),
          ], {'exposure': -0.4}),
        ],
      );
      DocRenderRequest req(int lod, {bool transient = false}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(h.image, d.source),
        outputLod: lod,
        transient: transient,
      );
      final layer0 = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      final layer1 = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 1);
      Future<TileCache> filled(int? budget) async {
        final cache = budget == null
            ? TileCache(availableMemory: () => null)
            : TileCache(budgetBytes: budget, availableMemory: () => null);
        addTearDown(cache.clear);
        // 一个预加载档的条目（空闲时预热的细一层源图就是这一档）
        final rec = ui.PictureRecorder();
        ui.Canvas(rec).drawPaint(ui.Paint()..color = const ui.Color(0xFF336699));
        final pic = rec.endRecording();
        final small = pic.toImageSync(64, 64);
        pic.dispose();
        cache.put(CacheKind.sourceLevel, 424242, small, priority: CachePriority.prefetch);
        final images = <ui.Image>[];
        await DocRenderExecutor(h.shaders, cache: cache).renderTiles(req(0), layer0.tiles, (_, img) => images.add(img));
        for (final img in images) {
          img.dispose();
        }
        return cache;
      }

      // 量出放满是多少，再用这么大的预算重来一遍：缓存是满的
      final probe = await filled(null);
      final cache = await filled(probe.bytes + 1024);
      final coverage = cache.countOf(CacheKind.coverage);
      expect(coverage, greaterThanOrEqualTo(2), reason: '两个画笔组件各有覆盖率');
      expect(cache.priorityOf(CacheKind.sourceLevel, 424242), CachePriority.prefetch);
      final evictedBefore = cache.evictions;

      final warm = await DocRenderExecutor(h.shaders, cache: cache).prewarmIntermediates(req(1, transient: true), layer1.tiles);
      expect(warm.rendered, greaterThan(0));
      expect(cache.evictions, greaterThan(evictedBefore), reason: '缓存是满的：备料要让别的条目让出地方');
      expect(cache.countOf(CacheKind.coverage), coverage, reason: '备料不能把画笔覆盖率挤掉');
      final p = cache.priorityOf(CacheKind.sourceLevel, 424242);
      expect(p == null || p == CachePriority.prefetch, isTrue, reason: '预加载的条目没有被提成普通的（$p）');
    });

    test('备粗一层时已经在缓存里的 tile 算刚用过：缓存满的时候给别的 tile 放东西不先挤掉它们', () async {
      // 执行器层面：先备 LOD 1 的前一半 tile，再正式画一遍 LOD 0（比它们新），把预算收到刚好放满，然后备 LOD 1 的全部
      final h = await harness();
      final base = sampleDocs(_w, _h)['locals']!;
      final d = base.copyWith(
        locals: [
          for (final l in base.locals)
            if (!l.components.any((c) => c is LuminanceRangeComponent)) l,
        ],
      );
      DocRenderRequest req(int lod, {bool transient = false}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(h.image, d.source),
        outputLod: lod,
        transient: transient,
      );
      final layer0 = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      final tiles = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 1).tiles;
      expect(tiles.length, greaterThanOrEqualTo(4));
      final half = tiles.sublist(0, tiles.length ~/ 2);
      Future<TileCache> filled(int? budget) async {
        final cache = budget == null
            ? TileCache(availableMemory: () => null)
            : TileCache(budgetBytes: budget, availableMemory: () => null);
        addTearDown(cache.clear);
        final ex = DocRenderExecutor(h.shaders, cache: cache);
        final first = await ex.prewarmIntermediates(req(1, transient: true), half);
        expect(first.rendered, half.length);
        final images = <ui.Image>[];
        await ex.renderTiles(req(0), layer0.tiles, (_, img) => images.add(img));
        for (final img in images) {
          img.dispose();
        }
        return cache;
      }

      final probe = await filled(null);
      final cache = await filled(probe.bytes + 1024);
      final evictedBefore = cache.evictions;
      final warm = await DocRenderExecutor(h.shaders, cache: cache).prewarmIntermediates(req(1, transient: true), tiles);
      expect(warm.rendered, tiles.length - half.length, reason: '前一半已经备好');
      expect(cache.evictions, greaterThan(evictedBefore), reason: '缓存是满的：备料要让别的条目让出地方');
      final gone = [for (final k in warm.keys) if (!cache.contains(k.$1, k.$2)) k];
      expect(gone, isEmpty, reason: '备好的粗一层有 ${gone.length} / ${warm.keys.length} 个条目被挤掉了');
    });

    test('拖滑块途中不为粗一层备选中的局部调整的覆盖率（第 10 项 b）', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      final d = sampleDocs(_w, _h)['locals']!;
      final selected = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
      h.setDoc(d);
      h.container.read(selectedLocalIdProvider.notifier).set(selected.id);
      h.view(zoomFor(h, d, 0));
      await h.quiet(what: '放大、选中、空闲');
      expect(cache.countOf(CacheKind.coverage), greaterThan(0));
      // 拖动：粗一层的中间结果已经备好，这一段里不该再有人光栅化覆盖率
      final puts = cache.putsOf(CacheKind.coverage);
      h.setDragging(true);
      EditDocument? last;
      for (var i = 1; i <= 4; i++) {
        last = exposed(d, 0.1 * i);
        h.setDoc(last);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      expect(await until(() => identical(h.state.shownDoc, last)), isTrue);
      expect(h.state.levels, {1});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(cache.putsOf(CacheKind.coverage), puts, reason: '拖动途中按「正在画的」存了粗一层的覆盖率');
      h.setDoc(d);
      h.setDragging(false);
      await h.quiet(what: '松手');
      await h.expectShowsCurrent('松手之后');
    });

    test('拖自动蒙版的容差：来不及画的值跳过，不再读回、不再取参照色；松手后 ≡ 冷渲染', () async {
      final h = await harness();
      final d = sampleDocs(_w, _h)['locals']!;
      h.setDoc(withAutoMask(d));
      h.view(zoomFor(h, d, 0));
      await h.quiet(what: '放大');
      final ex = h.notifier.debugExecutor!;
      final reads = ex.debugRefLevelReads, points = ex.debugRefPoints;
      expect(reads, greaterThan(0));
      final shown = <EditDocument>{};
      final sub = h.container.listen(viewportRenderProvider, (_, s) {
        if (s.shownDoc case final doc?) shown.add(doc);
      });
      addTearDown(sub.close);
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 10));
      h.setDragging(true);
      const n = 12;
      late EditDocument last;
      for (var i = 1; i <= n; i++) {
        h.setDoc(last = withAutoMask(d, tolerance: 0.2 + 0.02 * i));
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
      h.setDragging(false);
      DocRenderExecutor.debugStepDelay = null;
      await h.quiet(what: '松手');
      expect(identical(h.state.shownDoc, last), isTrue);
      expect(shown.length, lessThan(n ~/ 2));
      await h.expectShowsCurrent('松手之后');
      expect((ex.debugRefLevelReads, ex.debugRefPoints), (reads, points));
    });

    test('松手时粗一层的那一批还在画：不等它，直接按原来的层画；过时的不上屏', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: '放大');
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      // 把渲染拖长，松手落在粗一层那一批的中途
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      h.setDragging(true);
      final d1 = exposed(doc, 0.3);
      h.setDoc(d1);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final released = exposed(doc, 0.35);
      h.setDoc(released);
      h.setDragging(false);
      DocRenderExecutor.debugStepDelay = null;
      await h.quiet(what: '松手之后');
      expect(h.state.levels, {0});
      await h.expectShowsCurrent('中途松手');
    });

    // ── 松手落在粗一层那一批的最后一个检查点之后（阶段 6 审查的收尾，第 7 项）──
    //
    // 粗一层的一批靠 isCancelled（`coarse && !_coarse`）在松手时结束，但 isCancelled 只在检查点上问。松手落在最后
    // 一个检查点之后时这一批正常返回：原来照样把粗一层的 tile 换上去（松手之后闪回粗一层）、再报「已清晰」；
    // 接下来细的一批出错时，这些粗的 tile 就一直留在画面上。两种落法：
    //   - 整批命中缓存（拖回一个画过的值）：这一批没有任何检查点；
    //   - 最后一个 tile 画完之后、交出来之前（真机上等 GPU 做完的那一段，`GpuPacer.whenDone`）：用钩子落进去。

    /// 松手之后的状态 [seen]：不能再有新的粗一层（LOD 1）的 tile 上屏（[before]：松手那一刻画面上的图），
    /// 画面上有粗一层的 tile 时不算清晰
    void expectNoCoarseAfterRelease(List<ViewportRenderState> seen, Set<ui.Image> before) {
      for (final st in seen) {
        for (final e in st.tiles.entries) {
          if (e.key.lod == 1 && !before.contains(e.value)) {
            fail('松手之后又有粗一层的 tile 上屏：${e.key}（这一刻画面上的 tile：${st.tiles.keys}）');
          }
        }
        if (st.complete) expect(st.levels, {0}, reason: '画面上有粗一层的 tile 时不算清晰');
      }
    }

    test('松手落在整批命中缓存的粗一层那一批上：不闪回粗一层，不报清晰', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: '放大');
      h.setDragging(true);
      final d1 = exposed(doc, 0.2), d2 = exposed(doc, 0.4);
      h.setDoc(d1);
      expect(await until(() => identical(h.state.shownDoc, d1)), isTrue);
      expect(h.state.levels, {1});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      h.setDoc(d2);
      expect(await until(() => identical(h.state.shownDoc, d2)), isTrue);
      // 过了拖动途中 33 ms 的节流：下一次修改马上到调度那里
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final before = Set<ui.Image>.identity()..addAll(h.state.tiles.values);
      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      // 拖回 d1（它粗一层的 tile 都在缓存里：这一批一个检查点都没有），同一刻松手
      h.setDoc(d1);
      h.setDragging(false);
      await h.quiet(what: '松手之后');
      expectNoCoarseAfterRelease(seen, before);
      expect(h.state.levels, {0});
      await h.expectShowsCurrent('松手之后');
    });

    test('松手落在最后一个检查点之后（tile 画完、还没交出来）：不上屏、不报清晰；细的一批出错时旧的 tile 被逐出', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: '放大');
      addTearDown(() {
        DocRenderExecutor.debugAfterLastTile = null;
        DocRenderExecutor.debugStepDelay = null;
      });

      final before = Set<ui.Image>.identity()..addAll(h.state.tiles.values);
      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      // 粗一层的那一批画完最后一个 tile、还没交出来时松手；接下来细的一批让它出错
      var armed = true, released = false;
      DocRenderExecutor.debugAfterLastTile = () async {
        if (!armed) return;
        armed = false;
        h.setDragging(false);
        released = true;
        DocRenderExecutor.debugStepDelay = () => throw StateError('测试注入的失败');
      };
      h.setDragging(true);
      final d1 = exposed(doc, 0.3);
      h.setDoc(d1);
      expect(await until(() => released), isTrue, reason: '粗一层的那一批画到了最后');
      // 细的一批出错：画面上内容过时的 tile 不能留着（原来留下的是刚换上去的粗一层，还报着「已清晰」）
      expect(await until(() => h.state.tiles.isEmpty), isTrue, reason: '画面上的 tile：${h.state.tiles.keys}，complete = ${h.state.complete}');
      expect(h.state.complete, isFalse);
      expectNoCoarseAfterRelease(seen, before);

      // 恢复：下一次修改照常画出来
      DocRenderExecutor.debugStepDelay = null;
      h.setDoc(exposed(doc, 0.5));
      await h.quiet(what: '恢复之后');
      expect(h.state.levels, {0});
      await h.expectShowsCurrent('恢复之后');
    });
  });

  group('⑦ 预加载按 tile 耗时自动关', () {
    final probeDefault = ViewportRenderNotifier.ringProbeInterval;
    tearDown(() => ViewportRenderNotifier.ringProbeInterval = probeDefault);

    /// 一侧的记账：画出来 [rendered] 个，一共用了 [ms]，第一个画完时 [firstMs]，最后一个画完的画完时 [lastMs]
    /// （不给 = 结束时：没有画到一半的 tile）
    TileBatchStats stats({required int rendered, required int ms, int? firstMs, int? lastMs}) => TileBatchStats()
      ..rendered = rendered
      ..renderTime = Duration(milliseconds: ms)
      ..firstTileTime = firstMs == null ? null : Duration(milliseconds: firstMs)
      ..lastTileTime = firstMs == null ? null : Duration(milliseconds: lastMs ?? ms);

    test('被打断的一侧怎么估：准备的时间摊到整侧上，不压在头一个 tile 上', () {
      // 还在准备（覆盖率）就被打断：用掉的时间摊到整侧
      expect(stats(rendered: 0, ms: 300).estimatedMsPerTile(6), closeTo(50, 0.01));
      // 刚画完头一个（准备 270 + 一个 tile 60）：分不出准备和单个 tile，仍按下界
      expect(stats(rendered: 1, ms: 330, firstMs: 330).estimatedMsPerTile(6), closeTo(55, 0.01));
      // 画完三个：后面每个 60，准备 240 摊到 6 个上 → 100（按「用掉的 ÷ 画完的」是 140，超过 120 的上限）
      expect(stats(rendered: 3, ms: 420, firstMs: 300).estimatedMsPerTile(6), closeTo(100, 0.01));
      // 真的贵的文档（准备 700，每个 70）：画完两个时就估得出超过上限
      expect(stats(rendered: 2, ms: 840, firstMs: 770).estimatedMsPerTile(6), greaterThan(120));
      // 画完了的一侧：两种算法相同
      final done = stats(rendered: 6, ms: 600, firstMs: 300);
      expect(done.estimatedMsPerTile(6), closeTo(done.msPerTile!, 0.01));

      // 时间不落在 tile 的边界上（阶段 6 审查的收尾，第 9 项 a）：7 个 tile、准备 230、每个 70，画到第 3 个的
      // 65 ms 时被打断。正在画的那一个已经花掉的 65 ms 不算进「后面每个的耗时」：实际平均 102.9
      // （原来估成 158.6，超过 120 的上限，把那一圈关掉）
      expect(stats(rendered: 2, ms: 435, firstMs: 300, lastMs: 370).estimatedMsPerTile(7), closeTo(720 / 7, 0.01));
      // 正在画的那一个已经比别的慢得多：按它已经花掉的算
      expect(
        stats(rendered: 2, ms: 670, firstMs: 300, lastMs: 370).estimatedMsPerTile(7),
        closeTo((370 + 300 + 4 * 70) / 7, 0.01),
      );
      // 只画了一部分就正常结束的一侧（其余的在缓存里）：没有「正在画的那一个」
      expect(
        stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370).estimatedMsPerTile(7, interrupted: false),
        closeTo((370 + 5 * 70) / 7, 0.01),
      );
    });

    test('一圈的记账：四个情形都不把便宜的一圈关掉，贵的照样关', () {
      const limit = 120.0;
      ({double? value, bool counted}) after(double? old, TileBatchStats s, {required bool interrupted, int total = 7}) =>
          ViewportRenderNotifier.ringEstimateAfter(old, s, total, interrupted: interrupted, limit: limit);

      // 便宜的文档：一侧 7 个 tile，准备 230 ms，每个 70 ms（平均 102.9，低于上限 120）
      // a. 被打断，时间不在 tile 的边界上：推算不超过上限，不算数
      final a = after(null, stats(rendered: 2, ms: 435, firstMs: 300, lastMs: 370), interrupted: true);
      expect(a, (value: null, counted: false));
      // b. 这一侧只剩一个没缓存的 tile：准备 + 一个 tile = 300 ms 不能全算在这一个头上（原来记成 300）
      final b1 = stats(rendered: 1, ms: 300, firstMs: 300);
      expect(after(null, b1, interrupted: false), (value: null, counted: false));
      expect(after(60, b1, interrupted: false).value, 60, reason: '已有的估计不动');
      //    剩两个：分得出准备和单个 tile，量到的就是整侧的平均
      final b2 = after(null, stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370), interrupted: false);
      expect(b2.counted, isTrue);
      expect(b2.value, closeTo(720 / 7, 0.01));
      //    缓存不收了、画了两个就停：同上
      expect(after(null, stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370), interrupted: false).value, lessThan(limit));
      // c. 还在准备就被打断：便宜的不算数
      expect(after(null, stats(rendered: 0, ms: 200), interrupted: true), (value: null, counted: false));
      // d. 全在缓存里的一侧：什么都没量到，估计和「量过没有」都不变
      expect(after(300, TileBatchStats(), interrupted: false), (value: 300.0, counted: false));
      expect(after(null, TileBatchStats(), interrupted: false), (value: null, counted: false));

      // 贵的文档（准备 300 ms，每个 tile 125 ms）：画完的、被打断的、光是准备就很久的，都量得出超过上限
      final full = after(null, stats(rendered: 7, ms: 1175, firstMs: 425), interrupted: false);
      expect(full.counted, isTrue);
      expect(full.value, greaterThan(limit));
      final cut = after(null, stats(rendered: 2, ms: 600, firstMs: 425, lastMs: 550), interrupted: true);
      expect(cut.counted, isTrue);
      expect(cut.value, greaterThan(limit));
      final prep = after(null, stats(rendered: 0, ms: 2000), interrupted: true);
      expect(prep.counted, isTrue, reason: '准备 2 s 摊到 7 个 tile 上已经超过上限：在准备阶段被打断也要记');
      expect(prep.value, closeTo(2000 / 7, 0.01));
      // 被打断的贵的一侧不会被之前便宜的估计冲淡；量得准的便宜的一侧与旧的各占一半
      expect(after(60, stats(rendered: 2, ms: 600, firstMs: 425, lastMs: 550), interrupted: true).value, greaterThan(limit));
      expect(
        after(300, stats(rendered: 7, ms: 720, firstMs: 300), interrupted: false).value,
        closeTo((300 + 720 / 7) / 2, 0.01),
      );
    });

    test('重新量的那一侧全在缓存里：不算量过，接着用下一侧量', () async {
      final limit = ViewportRenderNotifier.prefetchMaxTileMs;
      addTearDown(() => ViewportRenderNotifier.prefetchMaxTileMs = limit);
      final h = await harness();
      final n = h.notifier;
      int rings() => n.debugTileCosts.where((c) => c.from == 'ring').length;
      // 上限设成 0：第一侧量到的耗时就超过它，剩下的几侧不画
      ViewportRenderNotifier.prefetchMaxTileMs = 0;
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.4, 0.5));
      await h.quiet(what: '放大');
      expect(rings(), 1);
      expect(n.debugRingSkipped, isTrue);
      // 到了重新量的时候，视口几乎没动：排在最前的还是刚才画过的那一侧，全在缓存里。原来探测的机会被它用掉
      // （什么都量不到，「上一次量的时刻」也不刷新）：那一圈一直关着
      ViewportRenderNotifier.ringProbeInterval = Duration.zero;
      h.view(z0, const Offset(0.4004, 0.5));
      await h.quiet(what: '重新量');
      expect(rings(), 2, reason: '全在缓存里的一侧量不到东西：用下一侧量');
      expect(n.debugRingSkipped, isTrue, reason: '量到一侧（仍然太贵）之后剩下的不画');
    });

    test('在准备阶段（规范层的区域）就被取消的一批：用掉的时间照样留下', () async {
      // 一批的准备（规划、规范层的区域、修饰层的补丁、合用的覆盖率）原来在计时之外：在这一段被取消的批什么都
      // 不留，很贵的文档里每一侧都在准备阶段被打断时，预加载永远量不到它有多贵（第 9 项 c）
      final h = await harness();
      final d = sampleDocs(_w, _h)['retouch']!; // 有几笔修饰：准备里有检查点
      final cache = TileCache(availableMemory: () => null);
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(h.shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      var asked = 0;
      final stats = TileBatchStats();
      await expectLater(
        ex.prefetchTiles(
          DocRenderRequest(
            document: d,
            purpose: DocPurpose.viewport,
            source: CanonicalSource(h.image, d.source),
            outputLod: 0,
            prefetch: true,
            // 第二个检查点上取消：还在准备
            isCancelled: () => ++asked >= 2,
          ),
          layer.tiles,
          stats: stats,
        ),
        throwsA(isA<DocRenderCancelled>()),
      );
      expect(stats.rendered, 0, reason: '一个 tile 都还没有画');
      expect(stats.renderTime, greaterThan(Duration.zero), reason: '准备用掉的时间要留下');
    });

    test('预加载每画完一侧量一次每个 tile 的耗时；补画的批只记下来备查；替换、拖动途中的批不记', () async {
      final h = await harness();
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.4, 0.5));
      await h.quiet(what: '放大并预加载');
      final n = h.notifier;
      expect(n.prefetchTileMs, isNotNull);
      expect(n.prefetchTileMs, greaterThan(0));
      expect(n.debugTileCosts.map((c) => c.from).toSet(), {'fill', 'ring'});
      expect(n.debugRingSkipped, isFalse);
      expect(n.debugPrefetched, greaterThan(0));

      ViewportRenderNotifier.debugPrefetch = false;
      addTearDown(() => ViewportRenderNotifier.debugPrefetch = true);
      // 平移到没有预加载过的地方（补画的批）：记下来，但不进估计
      final before = n.prefetchTileMs;
      var count = n.debugTileCosts.length;
      h.view(z0, const Offset(0.75, 0.75));
      await h.quiet(what: '平移');
      expect(n.debugTileCosts.length, greaterThan(count));
      expect(n.debugTileCosts.last.from, 'fill');
      expect(n.prefetchTileMs, before, reason: '补画的批不进预加载的估计');
      // 改一次曝光（替换画面上的 tile）、拖动途中的批：不记
      count = n.debugTileCosts.length;
      h.setDoc(exposed(doc, 0.3));
      await h.quiet(what: '改曝光');
      h.setDragging(true);
      h.setDoc(exposed(doc, 0.5));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      h.setDragging(false);
      await h.quiet(what: '拖动');
      expect(n.debugTileCosts.length, count, reason: '替换过时 tile 的批、拖动途中的批不是「新画一个 tile」');
      expect(n.prefetchTileMs, before);
    });

    test('超过上限：画完一侧就停，之后不画；隔一阵再画一侧重新量；上限放开之后又画一整圈', () async {
      final h = await harness();
      final cache = h.container.read(renderCacheProvider);
      final n = h.notifier;
      int rings() => n.debugTileCosts.where((c) => c.from == 'ring').length;
      // 上限设成 0：第一侧量到的耗时就超过它
      ViewportRenderNotifier.prefetchMaxTileMs = 0;
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.4, 0.5));
      await h.quiet(what: '放大');
      final lod = h.displayLod(doc, z0);
      expect(lod, 0);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
      final strips = prefetchStrips(layer, h.visible(doc, lod), Offset.zero);
      expect(strips.length, greaterThan(1));
      expect(n.prefetchTileMs, greaterThan(0));
      expect(rings(), 1, reason: '只画了一侧');
      expect(n.debugPrefetched, strips.first.length);
      expect(n.debugRingSkipped, isTrue, reason: '太贵：剩下的几侧不画');

      // 平移（之后又空闲）：已经知道太贵，一侧也不画
      h.view(z0, const Offset(0.6, 0.5));
      await h.quiet(what: '平移');
      expect(rings(), 1);
      expect(n.debugPrefetched, 0);
      expect(n.debugRingSkipped, isTrue);

      // 到了重新量的时候：再画一侧（仍然太贵，剩下的不画）
      ViewportRenderNotifier.ringProbeInterval = Duration.zero;
      h.view(z0, const Offset(0.5, 0.6));
      await h.quiet(what: '重新量');
      expect(rings(), 2);
      expect(n.debugRingSkipped, isTrue);
      ViewportRenderNotifier.ringProbeInterval = probeDefault;

      // 上限放开，平移：画一整圈
      ViewportRenderNotifier.prefetchMaxTileMs = double.infinity;
      h.view(z0, const Offset(0.4, 0.4));
      await h.quiet(what: '放开上限');
      expect(n.debugRingSkipped, isFalse);
      expect(rings(), greaterThan(3), reason: '在两次只画一侧之后，又画了不止一侧');
      expect(cache.prioritiesOf(CacheKind.finalTile), contains(CachePriority.prefetch));
      await h.expectShowsCurrent('平移之后');
    });
  });

  group('⑧ 整层放不进一张纹理', () {
    for (final wide in [false, true]) {
      test(wide ? '宽照片' : '普通照片', () async {
        // 源图的区域按 512 对齐：两格放得下，整层放不下
        const w = 1100, h = 160;
        TileLayer.debugTileEdge = 256;
        TileLayer.debugSingleTileMaxEdge = 512;
        final photo = await photoLikeSource(w, h);
        final shown = wide
            ? await wideShown(await loadShaderRegistry(), widened(await bytesOf(photo), w, h), w, h, level: 1)
            : photo;
        GpuLimits.debugMaxTextureSize = wide ? 2120 : 1060;
        addTearDown(() => GpuLimits.debugMaxTextureSize = null);
        final dpr = WidgetsBinding.instance.platformDispatcher.views.first.devicePixelRatio;
        final v = await ViewportHarness.create(
          image: shown,
          display: Size(1000 / dpr, 1000 / dpr * h / w),
          matchScreen: true,
        );
        addTearDown(() {
          v.dispose();
          SourcePixels.of(shown)?.release();
          shown.dispose();
          if (wide) photo.dispose();
        });
        final d = EditDocument(
          source: wide ? wideSourceOf(w, h) : sourceOf(w, h),
          geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 1)),
        );
        v.setDoc(d);
        await v.quiet(what: '打开');
        expect(v.state.tiles.length, greaterThan(1));
        await v.expectShowsCurrent('打开');
        v.setDoc(exposed(d, 0.5));
        await v.quiet(what: '改曝光');
        await v.expectShowsCurrent('改曝光');
      }, skip: !wide && kWideGain != null);
    }
  });
}
