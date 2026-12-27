// 实时会话在任何时刻被放弃（阶段 7b）：`LiveSession.cancel()` 是同步的，这时后台的备料（`prepare`）、一帧
// （`update`）、晋升（`commit`）可以正停在某个 await 上。规矩：**任何时刻 cancel，安静下来之后没有活着的图句柄，
// 进行中的那一次调用不抛异常**（`update` 交出 null，`commit` 交出空的晋升）。
//
// ① 备料途中、「还没出过帧就松手」的 commit 途中 cancel：缓存是空的（刚平移到没看过的区域），检查点、已提交的覆盖率
//    都要现备，是真的等待；样例文档带一个栅格组件（它的资产图由执行状态留着）。带恢复历史画面的两条：源图挂着
//    全尺寸的像素，安静下来之后没有执行状态留着它；另有几次放弃一定落在子图正在算快照的画面的检查点上。
// ② `update` 停在 `_settle` 的另存（`detachImage`）上时 cancel：整层的目标（按格子定）、tile 的目标各一个。另存只在
//    Skia 的 GPU 后端上是真的等待（一次读回）：主机的软件光栅化上它在定时器事件之前就完成、Impeller 上原样返回，
//    那里这一条只是走一遍；**在 `-d windows` 上它必须真的停在 `_settle` 里**（设备套件的 live 组）。
//
// ③ commit 往缓存里放东西的那一段：调用方在它中途不要了（换图、预览区销毁：请求的 isCancelled），就一样都不放——
//    要等的事（另存一张透明的覆盖率）都在开始放之前做完，放的那一段不再有 await。
//
// 也在真机上跑：`fvm flutter run test/render/v2/live_cancel_test.dart -d <设备>`
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/intermediate_format.dart' show debugDetachCount;
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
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

/// 另存（`detachImage`）在这个后端上是不是一次 `Picture.toImage`（Skia；Impeller 上原样返回）
bool get _detachCounts => !ui.ImageFilter.isShaderFilterSupported;

/// 另存（`detachImage`）在这个后端上是不是真的等待：Skia 的 GPU 后端（`toImageSync` 的路径、不是 flutter_tester）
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

    // 视口那样开会话：请求带着 isCancelled（`_LiveGroup.cancelled`），放弃时先置位、再 cancel。
    // [gated]：画笔组件带颜色门（检查点里多了导向图、参照色取的那一层）。[restore]：文档里加一个恢复历史画面的局部调整，这一笔画进它的蒙版（检查点里多了快照的画面，要现算子图），
    // 源图是一张缩小图、挂着全尺寸的像素。[subSteps]：再各放弃一次，落在子图的第几个检查点上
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
      DocGraphBuilder.debugAutoMask = gated;
      addTearDown(() => DocGraphBuilder.debugAutoMask = false);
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
      // 先开一次、画完、放弃：进程里共用的东西不算泄漏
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
          // 缓存是空的：检查点、已提交的覆盖率都要现备
          cache.clear();
          var cancelled = false;
          final session = await ex.beginLive(
            rq(base, isCancelled: () => cancelled),
            apply: apply,
            targets: targets(),
          );
          final Future<void> busy;
          if (next) {
            // 出过真实结果之后走出了手上那一块：在后台备下一块
            await session.prepare(strokePrefix(stroke, 6));
            (await session.update(strokePrefix(stroke, 6)))?.dispose();
            expect(session.realShown, isTrue);
            expect(session.readyForNext(stroke), isFalse);
            LiveSession.debugWhileDrawing = (_) => Future<void>.delayed(const Duration(milliseconds: 4));
            busy = session.prepareNext(stroke);
          } else if (viaCommit) {
            // 还没出过一帧就松手（很快的一点）：commit 里现备、现画
            busy = session.commit(strokeCommitted(strokePrefix(stroke, 40))).then((p) {
              // 放弃之前就晋升完了的：提交后的覆盖率还在后台存回去（一块正在画的会画完、放进缓存）
              stores.add(p.coverageStored);
              if (cancelled) expect(p.finals, isEmpty, reason: '途中被放弃的 commit 不晋升');
              p.dispose();
            });
          } else {
            // 第一帧没备好（画面出笔迹），调用方叫它在后台备
            final o = await session.update(strokePrefix(stroke, 40));
            expect(o?.pending, isTrue);
            busy = session.prepare(strokePrefix(stroke, 40));
          }
          var done = false;
          busy.then((_) => done = true, onError: (Object _) => done = true);
          if (nth == 0) {
            await Future<void>.delayed(Duration(milliseconds: ms));
          } else {
            // 子图的检查点：先报一声 `sub`，紧接着问最外层的检查点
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
          // 放弃（第二根手指、指针取消、松手时还是笔迹、换图）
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
    // 大一些：另存的读回要有可见的长度（整层 1.5 MP，按 512 的格子 3 × 2 格）
    const w = 1536, h = 1024;
    late ui.Image image;
    final docs = sampleDocs(w, h);
    setUpAll(() async => image = await photoLikeSource(w, h));
    tearDownAll(() => image.dispose());

    /// [whole]：整层一个目标（适应窗口：按格子定）；否则各个 tile 各一个目标（不按格子，整张另存）。
    /// [extraTurns]：进了 `_settle` 之后再让出几轮事件循环才 cancel（落在第几次另存上）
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
      // 每一帧都出真实结果（没备好的在 update 里等）：这里要的是 update 走到 `_settle`
      LiveSession.debugWaitForCoverage = true;
      final stroke = walkStroke(
        18,
        const Vec2(w / 2 - 200, h / 2),
        within: const ui.Rect.fromLTWH(60, 60, w - 120, h - 120),
        step: 9,
        radius: 18,
      );
      // 先开一次、画完、放弃：检查点、已提交的覆盖率进了缓存；进程里共用的东西不算泄漏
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
          // 下一帧攒够了：update 的结尾把补丁定下来（`_settle`）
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
          // 放弃（第二根手指、指针取消、涂抹中视口变了另开会话）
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
          // 一次来了很多点：一次 draw 装不下，当场折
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
      // 蒙版提示的会话、目标是各个 tile。组件已提交的只有左上角的一小笔，这一笔在右下角：中间的 tile 落笔前处处为 0、
      // 这一笔也没有碰到——晋升时要给它们各另存一张透明的覆盖率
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

      /// 画完、松手。[cancelAfter]：commit 开始之后第几次另存起调用方不要了（null = 一直要）。返回：commit 途中每次
      /// 问「还要不要」时已经另存了几次、commit 返回时调用方是不是已经不要了、缓存里多了几项、晋升出来几个目标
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
        // 各个 tile 落笔前的图（带键）；然后清掉缓存：检查点、这个组件在输出空间的覆盖率都不在缓存里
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
        // Impeller：另存原样返回，没有可以落进去的等待
        // ignore: avoid_print
        print('[live_cancel] ③ 这个后端上另存不是等待：核对不了');
        return;
      }
      // commit 开头问三次（把补丁定下来之前、各个目标另存成整图之后、解析完污点修复之后），之后才是放缓存的那一段：
      // 那一段里的第一次另存（一张透明的覆盖率）起，调用方不要了
      expect(dry.asked.length, greaterThanOrEqualTo(3));
      final cut = await run(dry.asked[2] + 1);
      expect(cut.goneAtReturn, isTrue, reason: '这个场景里晋升没有另存透明的覆盖率：没有测到东西');
      expect(cut.finals, 0, reason: '调用方不要了：没有可晋升的');
      expect(cut.added, 0, reason: '调用方不要了：缓存里不该多出东西');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
