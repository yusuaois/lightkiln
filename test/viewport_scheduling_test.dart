// Scheduling of the preview area: priorities and yielding (RenderScheduler), LOD and delay of the
// base layer (preview), preloading, and the order in which pictures change during continuous edits.
// For the rules of showing tiles see viewport_render_state_test.dart, for random sequences
// render/v2/schedule_random_test.dart.
//
// - RenderScheduler: a task waits at its checkpoints for those with higher priority. During an
//   interaction preloading is canceled and the limit of the per-frame backlog is lower. Detection
//   of the idle state.
// - Base layer: after it is attached it gives a draft, then the real frame, and tells the overlay.
//   Its LOD is the finer of the level of the preview quality and the one that covers the physical
//   pixels of the screen. During a drag it follows the dragging edge. The preview quality "low"
//   does not match the screen.
// - The document changes while tiles cover the viewport: the tiles change first (shownDoc is the
//   new document), and the base layer waits until idle, or is drawn at once when zooming out makes
//   it visible. When the output geometry changes while the preview is not on screen, the old base
//   layer is dropped and a new one drawn on return.
// - Preloading: when everything visible is sharp and the app is idle, the ring of tiles around the
//   viewport goes to the cache at preload priority, not to the screen. A pan shows them from the
//   cache without a render, and once shown they are normal entries. Nothing is preloaded during an
//   interaction. The side of the movement comes first, with one more row.
// - Continuous edits (the next stroke comes before the previous one is rendered): intermediate
//   states reach the screen too, and the document shown advances in the order of the commits,
//   instead of everything appearing when they stop.
// - Coarser tiles during a slider drag (the default on Android): only once parameters change. The
//   level changes only when the batch is complete, so the viewport stays covered. Tiles of the drag
//   equal the cold render of their level, and after the release the original level is back and
//   equals the cold render. Nothing is coarser when the next level is the base layer.
// - Preloading switches itself off by the measured time per tile, taken after each side. Above the
//   limit it stops drawing the ring and measures one side again after a while. Batches that add
//   newly visible tiles are recorded but not part of the estimate.
// - Photos with a level too large for one texture (very wide ones; wide-range photos at half that
//   size, since a pixel takes two texels): the base layer falls back to a level that fits, and the
//   visible tiles are complete as usual.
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

/// Display size: at zoom 1 the picture takes about 120×80 physical pixels (just enough for the base
/// at LOD 2), 2× needs LOD 1 and 4× LOD 0.
const _display = Size(40, 80 / 3);

/// Waits until [ok] is true. Returns false on a timeout.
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
  // Most cases run without coarser tiles and with the ring always drawn, since on the host the
  // software rasterizer needs more time per tile than the limit that switches preloading off, and
  // coarser tiles are the default on Android. The cases for these two turn them on.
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

  /// The zoom that selects output LOD [lod]. It depends on the DPR of the test environment (3.0 on
  /// the host, others on phones and Windows), so it cannot be a constant.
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
      prefetch.end(); // An extra call does no harm.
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
      // It does not affect the grace period left by tasks that ended before.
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
      // Background renders do not count as busy.
      final b = s.begin(RenderLane.background);
      expect(s.idleFor(const Duration(milliseconds: 40)), isTrue);
      b.end();
    });

    test('宽限期、空闲按单调时钟算：与系统时间无关（第 14 项 b）', () async {
      // With DateTime.now(), setting the system time back by an hour would extend the grace period
      // by an hour, so that histograms and preloading stay paused, and the time since the last work
      // would be negative and never count as idle. Replace the monotonic clock by a fake one to see
      // that the scheduler uses only it.
      var now = const Duration(seconds: 100);
      debugMonotonicNow = () => now;
      addTearDown(() => debugMonotonicNow = null);
      final s = RenderScheduler();
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isTrue, reason: '还没有忙过');

      final visible = s.begin(RenderLane.visible);
      final background = s.begin(RenderLane.background);
      expect(background.pause(), isNotNull, reason: '可见的在画');
      visible.end();
      // Just ended: still waits during the grace period.
      expect(background.pause(), isNotNull, reason: '显示它的那一帧先走');
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isFalse);
      // The grace period is over. Only the monotonic clock has moved, and the system time does not
      // matter.
      now += RenderScheduler.kPresentGrace + const Duration(milliseconds: 1);
      expect(background.pause(), isNull, reason: '宽限期按单调时钟过去了');
      background.end();
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isFalse, reason: '离上一次忙还不到 500 ms');
      now += RenderScheduler.kIdleBeforePrefetch;
      expect(s.idleFor(RenderScheduler.kIdleBeforePrefetch), isTrue);
      // The clock stands still, so the grace period never ends (DateTime is not used).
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
      // The scheduler checks whether the grace period is still running and then computes how long
      // the timer needs. If each read the clock on its own and the grace period ended in between,
      // the first would say "wait" and the second would set no timer, since the time has passed.
      // The waiting task would then never be woken unless another task ended. Use a clock that
      // advances 2 µs per read.
      var now = const Duration(seconds: 100);
      var step = Duration.zero;
      debugMonotonicNow = () {
        final t = now;
        now += step;
        return t;
      };
      addTearDown(() => debugMonotonicNow = null);
      const us = Duration(microseconds: 1);

      // At the moment of asking whether to wait (`pause`).
      final s = RenderScheduler();
      final visible = s.begin(RenderLane.visible);
      final preview = s.begin(RenderLane.preview);
      visible.end(); // the grace period ends at now + kPresentGrace
      now += RenderScheduler.kPresentGrace - us; // 1 µs before the end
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
      // At the moment when the timer fires (`_wake`). It was set for the end before the extension.
      final s2 = RenderScheduler();
      final v1 = s2.begin(RenderLane.visible);
      final p1 = s2.begin(RenderLane.preview), p2 = s2.begin(RenderLane.preview);
      v1.end();
      final w1 = p1.pause(), w2 = p2.pause(); // the timer is set for the grace period at this moment
      expect(w1 != null && w2 != null, isTrue);
      final v2 = s2.begin(RenderLane.visible);
      now += const Duration(microseconds: 1500);
      final extended = now + RenderScheduler.kPresentGrace;
      v2.end(); // extends the grace period by 1.5 ms
      // The real timer fires after about 41 ms. The fake clock is then 1 µs before the end of the
      // extended grace period and advances 2 µs per read.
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
      // A visible batch starts when the preview ends: keep waiting.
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
      // The preloading task that asked before: the background level has just ended, so it is
      // released a little later.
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

      // The dragging edge applies during a drag (70 → LOD 3).
      expect(h.notifier.baseLodFor(doc, dragging: false), 2);
      expect(h.notifier.baseLodFor(doc, dragging: true), 3);

      // The picture has more physical pixels on screen than this level, so it matches the screen
      // with a finer one.
      c.read(previewEdgesProvider.notifier).set((idle: 130, dragging: 70, matchScreen: true));
      // The screen needs 180×120 physical pixels: LOD 2 has 120×80, which is not enough, and LOD 1
      // has 240×160. Derive the display size from the DPR of this device, since a fixed size would
      // need too few pixels at a low DPR.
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

      // Preview quality "low" saves power on purpose and does not match the screen.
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
      // Off screen with only a change of the adjustments: the base layer is kept to bridge the
      // return.
      h.setDoc(exposed(doc, 0.4));
      await h.quiet();
      expect(identical(h.state.base, before), isTrue, reason: '不在画面上：不画');
      // Crop: the frame has changed, and the old base layer must not be stretched into it.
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
    // The source of a RAW is a reduced image (level m of the pyramid) plus the full-size pixels.
    // After the first real frame of the base layer, the next finer level (m − 1) is warmed up when
    // idle. An image from the decode cache has no pixels at first, so nothing can be warmed up. It
    // must not count as done then, since the pixels are attached to the same image later.
    const fw = 960, fh = 640;
    final info = sourceOf(fw, fh);
    final full = await photoLikeSource(fw, fh);
    final bytes = (await full.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    full.dispose();
    final px = SourcePixels.copyOf(bytes, fw, fh);
    final shaders = await loadShaderRegistry();
    // The UI holds level 2 (240×160), so the next finer level is 1.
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

    // The pixels arrive, attached to the same image. In the app hiResSourceProvider changes then,
    // and the base layer checks again. Here another way makes it run again.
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

      // Zoom out right after the change: the base layer is visible again and does not wait for idle
      // time.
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

      // Pan by one tile: what becomes visible is all in the ring and is shown from the cache.
      final puts = cache.putsOf(CacheKind.finalTile);
      final step = 64 / layer.bounds.width;
      h.view(4, Offset(0.5 + step, 0.5));
      expect(await until(() => h.state.complete, timeoutMs: 5000), isTrue);
      final now = h.visible(doc, lod).toSet();
      expect(now.difference(visible.toSet()), isNotEmpty, reason: '平移露出了新的 tile');
      expect(now.difference(visible.toSet()).difference(ring), isEmpty, reason: '新露出来的都预加载过');
      expect(cache.putsOf(CacheKind.finalTile), puts, reason: '没有重新渲染');
      await h.expectShowsCurrent('平移到预加载过的地方');
      // Shown before, so evicted like normal entries, after preloaded ones that were never shown.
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
      // With the base layer visible (a change after zooming out to fit), it is scheduled after the
      // base layer as usual.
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
      final layer = TileLayer.output(const Size2i(640, 640), 0); // 10×10 tiles of 64
      List<TileId> t(Iterable<(int, int)> cells) => [for (final c in cells) TileId(TileSpace.output, 0, c.$1, c.$2)];
      final visible = t([(4, 4), (5, 4), (4, 5), (5, 5)]);
      final still = prefetchStrips(layer, visible, Offset.zero);
      final all = still.expand((s) => s).toSet();
      expect(all.length, 12, reason: '2×2 外面一圈是 12 个');
      expect(all.every((id) => id.ix >= 3 && id.ix <= 6 && id.iy >= 3 && id.iy <= 6), isTrue);
      // Pan to the right: the column on the right comes first, and there are two.
      final right = prefetchStrips(layer, visible, const Offset(10, 0));
      expect(right.first.map((id) => id.ix).toSet(), {6, 7});
      expect(right.first.map((id) => id.iy).toSet(), {4, 5});
      // At the edge of the level: a side without tiles outside does not appear.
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
      // A document that needs hundreds of milliseconds per tile level: lens correction plus a local
      // adjustment with a raster.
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
      // A batch that replaces outdated tiles is handed over as a whole, and with the per-frame
      // limit on (Impeller) the executor keeps finished tiles until the end before calling onTile.
      // Counting onTile calls for "yield after at least one tile" would give 0 for such a batch,
      // and all tiles of the old viewport would be drawn. Force the per-frame limit on for the
      // host.
      GpuPacer.debugEnabled = true;
      ViewportRenderNotifier.debugPrefetch = false; // only the visible batch puts something in the cache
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
      // Slow down rendering and change the document: the whole batch is replaced.
      final next = exposed(doc, 0.3);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 10));
      final before = cache.putsOf(CacheKind.finalTile);
      h.setDoc(next);
      expect(await until(() => cache.putsOf(CacheKind.finalTile) > before), isTrue, reason: '这一批画完了第一个 tile');
      // Pan elsewhere: the tiles of the old viewport are not needed, so the batch must end at the
      // next checkpoint.
      h.view(z0, const Offset(0.7, 0.7));
      await h.quiet(what: '平移之后');
      DocRenderExecutor.debugStepDelay = null;
      // How many tiles that are only in the old viewport were drawn and put in the cache.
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
      // Base layer at LOD 2 (400×300), zoomed in to LOD 0, where the whole level is one tile
      // (1600×1200).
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

      // Time to render a tile level once, slowed down because GPU backends are fast.
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      final renderMs = await slowRendersTo(
        120,
        () => h.coldTiles(docs[1], 0, [const TileId(TileSpace.output, 0, 0, 0)]),
      );
      expect(renderMs, greaterThanOrEqualTo(120), reason: '渲染太快（$renderMs ms），测不到');

      // Documents shown on screen, in order.
      final shown = <int>[];
      final sub = h.container.listen(viewportRenderProvider.select((s) => s.shownDoc), (_, next) {
        final i = docs.indexWhere((d) => identical(d, next));
        if (i >= 0 && (shown.isEmpty || shown.last != i)) shown.add(i);
      });
      addTearDown(sub.close);
      // Four strokes in a row, half a render apart, so that each one comes in the middle of the
      // render of the previous one.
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

    /// Whether the tiles of one level in [st] cover the viewport completely.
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
      // In a very small viewport (low DPR) both levels can have the same number of visible tiles.
      expect(coarse.length, lessThanOrEqualTo(fine.length), reason: '粗一层的 tile 不会更多');

      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);

      // The slider is held without a change of parameters: nothing changes.
      h.setDragging(true);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(h.state.levels, {0}, reason: '还没有改参数：不降');
      expect(h.state.complete, isTrue);

      // Drag: several changes in a row.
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
        // Both levels are on screen together only for a moment. The old one is not released before
        // the new one is complete.
        if (st.levels.length == 1 && st.levels.single == 1) {
          expect(coarse.every(st.tiles.containsKey), isTrue, reason: '粗一层整批到齐才换');
        }
      }
      // Tiles of the drag equal the cold render of the coarser level with the request used while
      // dragging.
      final coldCoarse = await h.coldTiles(last!, 1, coarse, transient: true);
      for (final id in coarse) {
        expect(
          ViewportHarness.samePixels(await pixelsOf(h.state.tiles[id]!), coldCoarse[id]!),
          isTrue,
          reason: '拖动中的 tile $id 与冷渲染不同',
        );
      }

      // Release: it does not count as sharp yet, and the original level comes back when its batch
      // is complete.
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
      // Zoom in to LOD 1: the next coarser level is the base layer (LOD 2).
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
      // A document whose masks do not depend on the exposure. A local adjustment with a luminance
      // range component reads the image after the adjustments, so its mask has to be computed in
      // every step anyway.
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
      // The warp results of the coarser level and the coverage of the components in output space
      // are in the cache, under the keys of the request used while dragging. The cache holds the
      // coverage of each textured component (`covO:`), not the mask itself.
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

      // Drag: every step has only the passes after the adjustments, and no warp result or mask is
      // stored again.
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
      // Release: the finer level is complete before the app is idle (the preloaded ring does not
      // store the picture of the snapshot and computes it again later).
      h.setDoc(exposed(d, 0.55));
      h.setDragging(false);
      expect(await until(() => h.state.complete && h.state.levels.length == 1 && h.state.levels.contains(0)), isTrue);
      expect(ex.debugSnapshotRects, rects, reason: '细一层的快照的画面也从缓存取');
      await h.quiet(what: '松手之后');
      await h.expectShowsCurrent('松手之后');
    });

    test('备粗一层是客人（第 10 项 a）：缓存满的时候不挤掉不在画的组件的覆盖率，不提升预加载的条目', () async {
      // On the level of the executor: a document with two brush adjustments renders LOD 0 normally,
      // which leaves the coverage of both components in the cache. Then limit the budget to exactly
      // that size and prepare the intermediate results of LOD 1 with the request used while
      // dragging.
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
        // An entry at preload priority, like the finer source level that is warmed up when idle.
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

      // Measure the full size and repeat with a budget of that size, so that the cache is full.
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
      // On the level of the executor: prepare the first half of the LOD 1 tiles, then render LOD 0
      // normally, which is newer. Limit the budget to exactly that size and prepare all of LOD 1.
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
      // Drag: the intermediate results of the coarser level are prepared, so nothing must rasterize
      // coverage in this time.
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
      // Slow down rendering, so that the release comes in the middle of the coarser batch.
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

    // ---- Released after the last checkpoint of a coarser batch ----
    //
    // A coarser batch ends at the release through isCancelled (`coarse && !_coarse`), which is only
    // asked at checkpoints. When the release comes after the last one, the batch returns normally.
    // Its tiles must not reach the screen or be reported as sharp, or the picture would flash back
    // to the coarser level and stay there if the finer batch failed.
    //
    // Two ways to get there:
    // - The whole batch hits the cache (dragged back to a value drawn before), so it has no
    //   checkpoints.
    // - Between the end of the last tile and the handover, where a device waits for the GPU
    //   (`GpuPacer.whenDone`). A hook puts the release there.

    /// States [seen] after the release must not bring new tiles of the coarser level (LOD 1) to the
    /// screen, where [before] are the images on screen at the release. While coarser tiles are on
    /// screen it does not count as sharp.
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
      // Past the 33 ms throttle of the drag, so that the next change reaches the scheduling at
      // once.
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final before = Set<ui.Image>.identity()..addAll(h.state.tiles.values);
      final seen = <ViewportRenderState>[];
      final sub = h.container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      // Drag back to d1, whose coarser tiles are all in the cache so that the batch has no
      // checkpoint, and release at the same moment.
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
      // Release when the coarser batch has drawn its last tile but not handed it over, then make
      // the finer batch fail.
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
      // The finer batch failed: outdated tiles must not stay on screen.
      expect(await until(() => h.state.tiles.isEmpty), isTrue, reason: '画面上的 tile：${h.state.tiles.keys}，complete = ${h.state.complete}');
      expect(h.state.complete, isFalse);
      expectNoCoarseAfterRelease(seen, before);

      // Recovery: the next change is drawn as usual.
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

    /// Record of one side: [rendered] tiles in [ms], the first one done at [firstMs] and the last
    /// finished one at [lastMs]. Without the latter it is the end, with no tile left half drawn.
    TileBatchStats stats({required int rendered, required int ms, int? firstMs, int? lastMs}) => TileBatchStats()
      ..rendered = rendered
      ..renderTime = Duration(milliseconds: ms)
      ..firstTileTime = firstMs == null ? null : Duration(milliseconds: firstMs)
      ..lastTileTime = firstMs == null ? null : Duration(milliseconds: lastMs ?? ms);

    test('被打断的一侧怎么估：准备的时间摊到整侧上，不压在头一个 tile 上', () {
      // Interrupted during the preparation (coverage): the time used is spread over the whole side.
      expect(stats(rendered: 0, ms: 300).estimatedMsPerTile(6), closeTo(50, 0.01));
      // Only the first tile is done (270 of preparation + 60): preparation and tile cannot be told
      // apart, so the lower bound still applies.
      expect(stats(rendered: 1, ms: 330, firstMs: 330).estimatedMsPerTile(6), closeTo(55, 0.01));
      // Three are done: each later one takes 60, and the preparation of 240 is spread over 6 → 100.
      // Time used ÷ tiles done would give 140, above the limit of 120.
      expect(stats(rendered: 3, ms: 420, firstMs: 300).estimatedMsPerTile(6), closeTo(100, 0.01));
      // A really expensive document (700 of preparation, 70 per tile): two tiles are enough to
      // estimate more than the limit.
      expect(stats(rendered: 2, ms: 840, firstMs: 770).estimatedMsPerTile(6), greaterThan(120));
      // A finished side: both ways give the same.
      final done = stats(rendered: 6, ms: 600, firstMs: 300);
      expect(done.estimatedMsPerTile(6), closeTo(done.msPerTile!, 0.01));

      // The time does not fall on the end of a tile: 7 tiles, 230 of preparation, 70 each,
      // interrupted after 65 ms of the third. Those 65 ms are not part of the time per later tile.
      // The real mean is 102.9; counting them would give 158.6, above the limit of 120, and switch
      // the ring off.
      expect(stats(rendered: 2, ms: 435, firstMs: 300, lastMs: 370).estimatedMsPerTile(7), closeTo(720 / 7, 0.01));
      // The tile in progress is already much slower than the others: count the time it has used.
      expect(
        stats(rendered: 2, ms: 670, firstMs: 300, lastMs: 370).estimatedMsPerTile(7),
        closeTo((370 + 300 + 4 * 70) / 7, 0.01),
      );
      // A side that ends normally with only some tiles drawn (the others are cached) has no tile in
      // progress.
      expect(
        stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370).estimatedMsPerTile(7, interrupted: false),
        closeTo((370 + 5 * 70) / 7, 0.01),
      );
    });

    test('一圈的记账：四个情形都不把便宜的一圈关掉，贵的照样关', () {
      const limit = 120.0;
      ({double? value, bool counted}) after(double? old, TileBatchStats s, {required bool interrupted, int total = 7}) =>
          ViewportRenderNotifier.ringEstimateAfter(old, s, total, interrupted: interrupted, limit: limit);

      // A cheap document has 7 tiles per side, 230 ms of preparation and 70 ms per tile (mean
      // 102.9, below the limit of 120).
      //
      // Interrupted in the middle of a tile: the estimate is below the limit, so it does not count.
      final a = after(null, stats(rendered: 2, ms: 435, firstMs: 300, lastMs: 370), interrupted: true);
      expect(a, (value: null, counted: false));
      // Only one tile of this side is not cached: preparation + one tile = 300 ms must not be
      // charged to that tile alone.
      final b1 = stats(rendered: 1, ms: 300, firstMs: 300);
      expect(after(null, b1, interrupted: false), (value: null, counted: false));
      expect(after(60, b1, interrupted: false).value, 60, reason: '已有的估计不动');
      // Two are left: preparation and tile can be told apart, and the measurement is the mean of
      // the whole side.
      final b2 = after(null, stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370), interrupted: false);
      expect(b2.counted, isTrue);
      expect(b2.value, closeTo(720 / 7, 0.01));
      // The cache accepts nothing more, and it stops after two tiles: the same.
      expect(after(null, stats(rendered: 2, ms: 372, firstMs: 300, lastMs: 370), interrupted: false).value, lessThan(limit));
      // Interrupted during the preparation: a cheap one does not count.
      expect(after(null, stats(rendered: 0, ms: 200), interrupted: true), (value: null, counted: false));
      // A side entirely in the cache: nothing is measured, and neither the estimate nor "has been
      // measured" changes.
      expect(after(300, TileBatchStats(), interrupted: false), (value: 300.0, counted: false));
      expect(after(null, TileBatchStats(), interrupted: false), (value: null, counted: false));

      // An expensive document (300 ms of preparation, 125 ms per tile) is found to exceed the limit
      // when finished, when interrupted, and when the preparation alone takes long.
      final full = after(null, stats(rendered: 7, ms: 1175, firstMs: 425), interrupted: false);
      expect(full.counted, isTrue);
      expect(full.value, greaterThan(limit));
      final cut = after(null, stats(rendered: 2, ms: 600, firstMs: 425, lastMs: 550), interrupted: true);
      expect(cut.counted, isTrue);
      expect(cut.value, greaterThan(limit));
      final prep = after(null, stats(rendered: 0, ms: 2000), interrupted: true);
      expect(prep.counted, isTrue, reason: '准备 2 s 摊到 7 个 tile 上已经超过上限：在准备阶段被打断也要记');
      expect(prep.value, closeTo(2000 / 7, 0.01));
      // An expensive side that was interrupted is not diluted by an earlier cheap estimate. A
      // reliable cheap side and the old value count half each.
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
      // With a limit of 0, the first side exceeds it and the others are not drawn.
      ViewportRenderNotifier.prefetchMaxTileMs = 0;
      h.setDoc(doc);
      final z0 = zoomFor(h, doc, 0);
      h.view(z0, const Offset(0.4, 0.5));
      await h.quiet(what: '放大');
      expect(rings(), 1);
      expect(n.debugRingSkipped, isTrue);
      // It is time to measure again, with the viewport nearly unchanged: the first side is the one
      // just drawn, entirely in the cache. If it used up the attempt, nothing would be measured,
      // the time of the last measurement would not change, and the ring would stay off.
      ViewportRenderNotifier.ringProbeInterval = Duration.zero;
      h.view(z0, const Offset(0.4004, 0.5));
      await h.quiet(what: '重新量');
      expect(rings(), 2, reason: '全在缓存里的一侧量不到东西：用下一侧量');
      expect(n.debugRingSkipped, isTrue, reason: '量到一侧（仍然太贵）之后剩下的不画');
    });

    test('在准备阶段（规范层的区域）就被取消的一批：用掉的时间照样留下', () async {
      // The preparation of a batch covers the plan, the region of the canonical layer, retouch
      // patches and shared coverage. If a batch canceled in this part recorded nothing, preloading
      // could never learn how expensive a document is whose every side is interrupted there.
      final h = await harness();
      final d = sampleDocs(_w, _h)['retouch']!; // has some retouch strokes, so the preparation has checkpoints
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
            // Cancel at the second checkpoint, during the preparation.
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
      // Pan to an area that was not preloaded (a batch that adds tiles): recorded, but not part of
      // the estimate.
      final before = n.prefetchTileMs;
      var count = n.debugTileCosts.length;
      h.view(z0, const Offset(0.75, 0.75));
      await h.quiet(what: '平移');
      expect(n.debugTileCosts.length, greaterThan(count));
      expect(n.debugTileCosts.last.from, 'fill');
      expect(n.prefetchTileMs, before, reason: '补画的批不进预加载的估计');
      // A change of the exposure (replaces the tiles on screen) and batches of a drag are not
      // recorded.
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
      // With a limit of 0, the first side exceeds it.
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

      // Pan and wait until idle: known to be too expensive, so no side is drawn.
      h.view(z0, const Offset(0.6, 0.5));
      await h.quiet(what: '平移');
      expect(rings(), 1);
      expect(n.debugPrefetched, 0);
      expect(n.debugRingSkipped, isTrue);

      // Time to measure again: draws one more side, which is still too expensive, and leaves out
      // the others.
      ViewportRenderNotifier.ringProbeInterval = Duration.zero;
      h.view(z0, const Offset(0.5, 0.6));
      await h.quiet(what: '重新量');
      expect(rings(), 2);
      expect(n.debugRingSkipped, isTrue);
      ViewportRenderNotifier.ringProbeInterval = probeDefault;

      // Lift the limit and pan: draws the whole ring.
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
        // Source regions are aligned to 512: two cells fit in a texture, the whole level does not.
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
