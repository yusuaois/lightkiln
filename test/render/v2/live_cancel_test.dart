// Cancelling a live session at any moment. `LiveSession.cancel()` is synchronous, and `prepare`,
// `update` or `commit` may be suspended at some await. The rule: **once things settle after a
// cancel at any moment, no image handles are alive, and the call in progress does not throw**
// (`update` returns null, `commit` returns an empty promotion).
//
// - Cancel during preparation and during the commit of a stroke released before its first frame.
//   The cache is empty, as after panning to a new area, so checkpoints and committed coverage are
//   computed and really waited for. The sample document has a raster component, whose asset image
//   is held by the execution. In the tests with history restore the source carries full-size
//   pixels, which no execution may hold afterwards, and some cancels land on a checkpoint while the
//   subgraph computes the snapshot picture.
// - Cancel while `update` waits for `detachImage` in `_settle`, once with a whole-layer target
//   (settled by cells) and once with tile targets. Detaching really waits (a readback) only on GPU
//   backends of Skia. The software rasterizer of the host finishes it before timers fire and
//   Impeller returns the image unchanged, so this only runs through there; **with `-d windows` it
//   must really stop in `_settle`** (live group of the device suite).
// - When the caller gives up while commit stores into the cache (isCancelled of the request, after
//   opening another photo or closing the preview), nothing is stored. Everything that waits, such
//   as detaching a transparent coverage, happens before storing starts, and storing has no await.
//
// Also runs on devices: `fvm flutter run test/render/v2/live_cancel_test.dart -d <device>`
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/intermediate_format.dart' show debugDetachCount;
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/raster/stroke_fold.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;

const _local = NodeId('l_brush'), _comp = NodeId('c_brush');
const _restore = NodeId('l_restore'), _restoreComp = NodeId('c_restore');

/// Whether detaching (`detachImage`) is a `Picture.toImage` on this backend. It is on Skia;
/// Impeller returns the image unchanged.
bool get _detachCounts => !ui.ImageFilter.isShaderFilterSupported;

/// Whether detaching (`detachImage`) really waits on this backend: GPU backends of Skia (with
/// `toImageSync`, not flutter_tester).
bool get _detachWaits => !ui.ImageFilter.isShaderFilterSupported && !Platform.environment.containsKey('FLUTTER_TEST');

void main() {
  late ShaderRegistry shaders;
  final into = placeInto(_local, _comp).apply;
  final apply = into;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });
  tearDown(() {
    LiveSession.debugSettleAfter = null;
    LiveSession.debugTipMargin = null;
    LiveSession.debugWhileDrawing = null;
    LiveSession.debugWaitForCoverage = false;
    DocRenderExecutor.debugStepDelay = null;
    DocRenderExecutor.debugStepTrace = null;
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  TileCache newCache() => TileCache(budgetBytes: 512 << 20, availableMemory: () => null);

  group('① 备料途中、晋升途中 cancel', () {
    const w = 768, h = 512;
    late ui.Image image;
    final docs = sampleDocs(w, h);
    setUpAll(() async => image = await photoLikeSource(w, h));
    tearDownAll(() => image.dispose());

    // Opens a session like the viewport does, with a request that has isCancelled
    // (`_LiveGroup.cancelled`), set before the cancel.
    //
    // [gated] gives the brush component a color gate, which adds the guide and the layer with the
    // reference colors to the checkpoint. [restore] adds a history restore whose mask the stroke
    // paints, so the checkpoint includes the snapshot picture computed by the subgraph; the source
    // is then a small image with full-size pixels attached. For each value in [subSteps] the
    // session is cancelled once more at that checkpoint of the subgraph.
    Future<void> run({
      required bool viaCommit,
      required List<int> delaysMs,
      bool restore = false,
      bool next = false,
      bool gated = false,
      List<int> subSteps = const [],
    }) async {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 128;
      final cropped = docs['crop']!.copyWith(develop: docs['locals']!.develop, locals: docs['locals']!.locals);
      final plain = gated ? withAutoMask(cropped) : cropped;
      final base = !restore
          ? plain
          : plain.copyWith(
              locals: [
                ...plain.locals,
                LocalAdjustment(
                  id: _restore,
                  components: [
                    BrushComponent(
                      id: _restoreComp,
                      strokes: [strokeOf('s_h', const [Vec2(w / 2 - 150, h / 2 - 60), Vec2(w / 2, h / 2 + 20)], radius: 40)],
                    ),
                  ],
                  effect: const HistoryRestoreEffect(NodeId('h_s')),
                ),
              ],
              snapshots: {
                const NodeId('h_s'): HistorySnapshot(
                  label: 's',
                  at: DateTime.utc(2026, 3, 1),
                  fromRevision: 1,
                  develop: const DevelopParams(exposure: -0.8, contrast: 30, denoiseLuma: 20),
                  locals: plain.locals,
                ),
              },
            );
      final apply = restore ? placeInto(_restore, _restoreComp).apply : into;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      SourcePixels? px;
      var shown = image;
      if (restore) {
        px = await sourcePixelsOf(image);
        shown = await pyramidDown(shaders, image, layer: const TileRect(0, 0, w, h));
        SourcePixels.attach(shown, px);
      }
      final source = CanonicalSource(shown, sourceOf(w, h));
      final running = DocRenderExecutor.debugLiveRuns;
      DocRenderRequest rq(EditDocument d, {bool Function()? isCancelled}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: source,
        outputLod: 1,
        isCancelled: isCancelled,
      );
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final keys = <TileId, int>{};
      final tiles = <TileId, ui.Image>{};
      await ex.renderTiles(rq(base), layer.tiles, (id, img) => tiles[id] = img, want: (id, key) {
        keys[id] = key;
        return true;
      });
      List<LiveTarget> targets() => [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!, key: keys[id]),
      ];
      final stroke = walkStroke(
        18,
        const Vec2(w / 2 - 60, h / 2),
        within: const ui.Rect.fromLTWH(30, 30, w - 60, h - 60),
        step: 5,
        radius: 12,
      );
      // Open, paint and cancel once first, so that things shared by the process do not count as
      // leaks.
      LiveSession.debugWaitForCoverage = true;
      final first = await ex.beginLive(rq(base), apply: apply, targets: targets());
      (await first.update(strokePrefix(stroke, 30)))?.dispose();
      first.cancel();
      LiveSession.debugWaitForCoverage = false;
      final errors = <String>[];
      final stores = <Future<void>>[];
      var busyAtCancel = 0;
      final live = LiveImages(traces: true);
      try {
        for (final (ms, nth) in [for (final ms in delaysMs) (ms, 0), for (final n in subSteps) (0, n)]) {
          // The cache is empty, so checkpoints and committed coverage have to be computed.
          cache.clear();
          var cancelled = false;
          final session = await ex.beginLive(
            rq(base, isCancelled: () => cancelled),
            apply: apply,
            targets: targets(),
          );
          final Future<void> busy;
          if (next) {
            // After a real result the stroke leaves the current region and the next one is prepared
            // in the background.
            await session.prepare(strokePrefix(stroke, 6));
            (await session.update(strokePrefix(stroke, 6)))?.dispose();
            expect(session.realShown, isTrue);
            expect(session.readyForNext(stroke), isFalse);
            LiveSession.debugWhileDrawing = (_) => Future<void>.delayed(const Duration(milliseconds: 4));
            busy = session.prepareNext(stroke);
          } else if (viaCommit) {
            // Released before the first frame, as with a very quick tap: commit prepares and draws
            // everything.
            busy = session.commit(strokeCommitted(strokePrefix(stroke, 40))).then((p) {
              // If the promotion finished before the cancel, the committed coverage is still being
              // stored in the background, and a block in progress is finished and cached.
              stores.add(p.coverageStored);
              if (cancelled) expect(p.finals, isEmpty, reason: '途中被放弃的 commit 不晋升');
              p.dispose();
            });
          } else {
            // The first frame is not ready (the canvas shows the trace) and the caller asks to
            // prepare it in the background.
            final o = await session.update(strokePrefix(stroke, 40));
            expect(o?.pending, isTrue);
            busy = session.prepare(strokePrefix(stroke, 40));
          }
          var done = false;
          busy.then((_) => done = true, onError: (Object _) => done = true);
          if (nth == 0) {
            await Future<void>.delayed(Duration(milliseconds: ms));
          } else {
            // Checkpoints of the subgraph: it reports `sub` first and then asks the outermost
            // checkpoint.
            var inSub = false, seen = 0;
            DocRenderExecutor.debugStepTrace = (_, what, _) => inSub = what == 'sub' || (inSub && what == 'step');
            DocRenderExecutor.debugStepDelay = () async {
              if (!inSub) return;
              inSub = false;
              if (++seen != nth) return;
              cancelled = true;
              session.cancel();
            };
            await busy.catchError((Object _) {});
            DocRenderExecutor.debugStepDelay = null;
            DocRenderExecutor.debugStepTrace = null;
            expect(cancelled, isTrue, reason: '备料里没有算到子图的第 $nth 个检查点');
          }
          if (!done || nth > 0) busyAtCancel++;
          // Cancel, as for a second finger, a pointer cancel, a release while only the trace shows,
          // or another photo.
          cancelled = true;
          session.cancel();
          try {
            await busy;
          } catch (e) {
            errors.add('${nth > 0 ? '子图的第 $nth 个检查点上' : '等 $ms ms 后'} cancel：抛出 ${e.runtimeType}: $e');
          }
          expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        }
        await Future.wait(stores);
        cache.clear();
        await live.settle();
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(DocRenderExecutor.debugLiveRuns, running, reason: '还有没有放掉的执行状态');
        px?.release();
        expect(px?.isFreed ?? true, isTrue, reason: '还有执行状态留着全尺寸的像素');
        expect(busyAtCancel, greaterThan(0), reason: '没有一次落在进行当中：这条用例没有测到东西');
        expect(errors, isEmpty, reason: errors.join('\n'));
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe(frames: 12)}');
      } finally {
        live.stop();
        for (final img in tiles.values) {
          img.dispose();
        }
        cache.clear();
        if (px != null) {
          SourcePixels.attach(shown, null);
          if (!px.isFreed) px.release();
          shown.dispose();
        }
      }
    }

    test('后台备料（prepare）途中 cancel', () async {
      await run(viaCommit: false, delaysMs: [0, 1, 2, 3, 4, 6, 8, 12]);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('出过真实结果之后备下一块（prepareNext）途中 cancel', () async {
      LiveSession.debugTipMargin = 0;
      await run(viaCommit: false, next: true, delaysMs: [0, 1, 2, 3, 4, 6, 8, 12]);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('松手时还没出过帧（commit 里现备）途中 cancel', () async {
      await run(viaCommit: true, delaysMs: [0, 1, 2, 3, 4, 6, 8, 12]);
    }, timeout: const Timeout(Duration(minutes: 10)));

    for (final viaCommit in [false, true]) {
      test('画笔组件带颜色门：${viaCommit ? '松手时还没出过帧（commit 里现备）' : '后台备料（读回参照色取的那一层）'}途中 cancel', () async {
        await run(viaCommit: viaCommit, gated: true, delaysMs: [0, 1, 2, 3, 4, 6, 8, 12, 20]);
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('恢复历史画面：后台备料（现算快照的画面）途中 cancel', () async {
      await run(
        viaCommit: false,
        restore: true,
        delaysMs: [0, 1, 2, 3, 4, 6, 8, 12, 20, 32],
        subSteps: [1, 2, 3, 5, 8],
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('恢复历史画面：松手时还没出过帧（commit 里现备）途中 cancel', () async {
      await run(
        viaCommit: true,
        restore: true,
        delaysMs: [0, 1, 2, 3, 4, 6, 8, 12, 20, 32],
        subSteps: [1, 2, 3, 5, 8],
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('② update 停在 _settle 的另存上、折的 pass 上时 cancel', () {
    // Larger, so that the readback of detaching takes noticeable time (1.5 MP for the whole layer,
    // 3 × 2 cells of 512).
    const w = 1536, h = 1024;
    late ui.Image image;
    final docs = sampleDocs(w, h);
    setUpAll(() async => image = await photoLikeSource(w, h));
    tearDownAll(() => image.dispose());

    /// [whole] uses one target for the whole layer, as in fit view (settled by cells); otherwise
    /// each tile has its own target, detached as a whole.
    ///
    /// [extraTurns] are the turns of the event loop to yield inside `_settle` before the cancel,
    /// which select the detach it lands on.
    Future<void> run({required bool whole, required List<int> extraTurns}) async {
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final source = CanonicalSource(image, sourceOf(w, h));
      DocRenderRequest rq(EditDocument d, {bool Function()? isCancelled}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: source,
        outputLod: 0,
        isCancelled: isCancelled,
      );
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final shown = await ex.render(rq(base));
      final keys = <TileId, int>{};
      final tiles = <TileId, ui.Image>{};
      await ex.renderTiles(rq(base), layer.tiles, (id, img) => tiles[id] = img, want: (id, key) {
        keys[id] = key;
        return true;
      });
      List<LiveTarget> targets() => whole
          ? [LiveTarget(layer.bounds, image: shown.image, key: shown.contentKey)]
          : [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!, key: keys[id])];
      // Every frame gives a real result, waiting in update for what is not ready, because update
      // has to reach `_settle`.
      LiveSession.debugWaitForCoverage = true;
      final stroke = walkStroke(
        18,
        const Vec2(w / 2 - 200, h / 2),
        within: const ui.Rect.fromLTWH(60, 60, w - 120, h - 120),
        step: 9,
        radius: 18,
      );
      // Open, paint and cancel once first: checkpoints and committed coverage enter the cache, and
      // things shared by the process do not count as leaks.
      final first = await ex.beginLive(rq(base), apply: apply, targets: targets());
      (await first.update(strokePrefix(stroke, 30)))?.dispose();
      first.cancel();
      final errors = <String>[];
      var inside = 0;
      final live = LiveImages(traces: true);
      try {
        for (final turns in extraTurns) {
          var cancelled = false;
          final session = await ex.beginLive(
            rq(base, isCancelled: () => cancelled),
            apply: apply,
            targets: targets(),
          );
          LiveSession.debugSettleAfter = null;
          (await session.update(strokePrefix(stroke, 10)))?.dispose();
          // The next frame has enough: the end of update settles the patches (`_settle`).
          LiveSession.debugSettleAfter = 1;
          final settles0 = session.debugSettles;
          var done = false;
          Object? error;
          final busy = session
              .update(strokePrefix(stroke, 40))
              .then<void>((o) => o?.dispose(), onError: (Object e) => error = e)
              .whenComplete(() => done = true);
          var spins = 0;
          while (!done && session.debugSettles == settles0 && spins < 5000) {
            await Future<void>.delayed(Duration.zero);
            spins++;
          }
          for (var i = 0; i < turns && !done; i++) {
            await Future<void>.delayed(Duration.zero);
          }
          if (!done && session.debugSettles > settles0) inside++;
          // Cancel, as for a second finger, a pointer cancel or another session after the viewport
          // changed.
          cancelled = true;
          session.cancel();
          await busy;
          if (error != null) errors.add('+$turns 轮后 cancel：update 抛出 ${error.runtimeType}: $error');
        }
        cache.clear();
        await live.settle();
        // ignore: avoid_print
        print('[live_cancel] ${whole ? '整层' : 'tile'}：停在 _settle 里 $inside / ${extraTurns.length} 次（另存是真的等待：$_detachWaits）');
        expect(DocRenderExecutor.debugLiveSessions, 0);
        if (_detachWaits) {
          expect(inside, greaterThan(0), reason: '这个后端上另存是真的等待，却没有一次停在 _settle 里：这条用例没有测到东西');
        }
        expect(errors, isEmpty, reason: errors.join('\n'));
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe(frames: 12)}');
      } finally {
        live.stop();
        shown.dispose();
        for (final img in tiles.values) {
          img.dispose();
        }
        cache.clear();
      }
    }

    test('停在折「已经定下来的块」的那个 pass 上时 cancel', () async {
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final rq = DocRenderRequest(
        document: base,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(image, sourceOf(w, h)),
        outputLod: 0,
      );
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final shown = await ex.render(rq);
      List<LiveTarget> targets() => [LiveTarget(layer.bounds, image: shown.image, key: shown.contentKey)];
      LiveSession.debugWaitForCoverage = true;
      final stroke = walkStroke(
        19,
        const Vec2(w / 2, h / 2),
        points: 700,
        within: const ui.Rect.fromLTWH(w / 2 - 120, h / 2 - 90, 240, 180),
        step: 8,
        radius: 18,
      );
      final first = await ex.beginLive(rq, apply: apply, targets: targets());
      (await first.update(strokePrefix(stroke, 700)))?.dispose();
      first.cancel();
      var inside = 0;
      final live = LiveImages(traces: true);
      try {
        for (final turns in [0, 0, 1, 1, 2, 3, 5, 8]) {
          final session = await ex.beginLive(rq, apply: apply, targets: targets());
          (await session.update(strokePrefix(stroke, 200)))?.dispose();
          // Many points at once do not fit into one draw and are folded right away.
          final folds = StrokeFold.debugFolds;
          var done = false;
          Object? error;
          final busy = session
              .update(stroke)
              .then<void>((o) => o?.dispose(), onError: (Object e) => error = e)
              .whenComplete(() => done = true);
          for (var i = 0; !done && StrokeFold.debugFolds == folds && i < 5000; i++) {
            await Future<void>.delayed(Duration.zero);
          }
          for (var i = 0; i < turns && !done; i++) {
            await Future<void>.delayed(Duration.zero);
          }
          expect(StrokeFold.debugFolds, greaterThan(folds));
          if (!done) inside++;
          session.cancel();
          await busy;
          expect(error, isNull, reason: '+$turns 轮后 cancel');
        }
        cache.clear();
        await live.settle();
        // ignore: avoid_print
        print('[live_cancel] 停在折的 pass 里 $inside / 8 次（另存是真的等待：$_detachWaits）');
        expect(DocRenderExecutor.debugLiveSessions, 0);
        if (_detachWaits) expect(inside, greaterThan(0), reason: '没有一次停在折的 pass 里：这条用例没有测到东西');
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe(frames: 12)}');
      } finally {
        live.stop();
        shown.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('整层的目标（按格子定）', () async {
      await run(whole: true, extraTurns: [0, 0, 1, 1, 2, 3, 5, 8]);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('tile 的目标（整张另存）', () async {
      await run(whole: false, extraTurns: [0, 0, 1, 1, 2, 3, 5, 8]);
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('③ commit 途中调用方不要了', () {
    const w = 768, h = 512;
    late ui.Image image;
    setUpAll(() async => image = await photoLikeSource(w, h));
    tearDownAll(() => image.dispose());

    test('落在「另存一张透明的覆盖率」的等待上：缓存里一样都不多', () async {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 128;
      LiveSession.debugWaitForCoverage = true;
      // Session for the mask hint with tile targets. The component has one small committed stroke
      // in the top left corner and this stroke is at the bottom right, so the tiles in between are
      // 0 before the stroke and not touched by it. The promotion has to detach a transparent
      // coverage for each of them.
      Stroke dot(String id, double x, double y) => Stroke(
        id: NodeId(id),
        radius: 8,
        points: StrokePoints.fromVecs([Vec2(x, y), Vec2(x + 6, y + 4)]),
      );
      final base = sampleDocs(w, h)['locals']!.updateLocal(
        _local,
        (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).copyWith(strokes: [dot('s_old', 40, 40)])),
      );
      final stroke = dot('s_live', w - 60, h - 50);
      final source = CanonicalSource(image, sourceOf(w, h));
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.maskView, 1);

      /// Paints and releases. The caller gives up from detach number [cancelAfter] after the start
      /// of commit; null means never.
      ///
      /// Returns how many detaches had happened at each check for cancellation during commit,
      /// whether the caller had given up when commit returned, how many entries the cache gained
      /// and how many targets were promoted.
      Future<({List<int> asked, bool goneAtReturn, int added, int finals})> run(int? cancelAfter) async {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        DocRenderRequest rq({bool Function()? isCancelled}) => DocRenderRequest(
          document: base,
          purpose: DocPurpose.maskView,
          maskLocal: _local,
          source: source,
          outputLod: 1,
          isCancelled: isCancelled,
        );
        // Renders the tiles before the stroke with their keys and clears the cache, so neither
        // checkpoints nor the coverage of this component in output space are cached.
        final keys = <TileId, int>{};
        final tiles = <TileId, ui.Image>{};
        await ex.renderTiles(rq(), layer.tiles, (id, img) => tiles[id] = img, want: (id, key) {
          keys[id] = key;
          return true;
        });
        cache.clear();
        var armed = false;
        var start = 0;
        final asked = <int>[];
        bool gone() {
          if (!armed) return false;
          final n = debugDetachCount - start;
          asked.add(n);
          return cancelAfter != null && n >= cancelAfter;
        }

        final session = await ex.beginLive(
          rq(isCancelled: gone),
          apply: apply,
          targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id], key: keys[id])],
        );
        try {
          (await session.update(stroke))?.dispose();
          final entries = cache.length;
          start = debugDetachCount;
          armed = true;
          final promo = await session.commit(stroke);
          final askedInCommit = List.of(asked);
          final goneAtReturn = cancelAfter != null && debugDetachCount - start >= cancelAfter;
          final finals = promo.finals.length;
          final added = cache.length - entries;
          await promo.coverageStored;
          promo.dispose();
          return (asked: askedInCommit, goneAtReturn: goneAtReturn, added: added, finals: finals);
        } finally {
          session.cancel();
          for (final img in tiles.values) {
            img.dispose();
          }
          cache.clear();
        }
      }

      final dry = await run(null);
      expect(dry.finals, greaterThan(0));
      expect(dry.added, greaterThan(0), reason: '照常晋升时缓存里多了东西');
      if (!_detachCounts) {
        // Impeller: detaching returns the image unchanged, so there is no wait to land in.
        //
        // ignore: avoid_print
        print('[live_cancel] ③ 这个后端上另存不是等待：核对不了');
        return;
      }
      // Commit checks three times before it stores anything: before settling the patches, after
      // detaching the targets as whole images and after resolving spot heals. The caller gives up
      // from the first detach (a transparent coverage) of the storing part.
      expect(dry.asked.length, greaterThanOrEqualTo(3));
      final cut = await run(dry.asked[2] + 1);
      expect(cut.goneAtReturn, isTrue, reason: '这个场景里晋升没有另存透明的覆盖率：没有测到东西');
      expect(cut.finals, 0, reason: '调用方不要了：没有可晋升的');
      expect(cut.added, 0, reason: '调用方不要了：缓存里不该多出东西');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
