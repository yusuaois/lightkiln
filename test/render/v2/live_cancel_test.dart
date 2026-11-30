// 实时会话在任何时刻被放弃（阶段 7b）：`LiveSession.cancel()` 是同步的，这时后台的备料（`prepare`）、一帧
// （`update`）、晋升（`commit`）可以正停在某个 await 上。规矩：**任何时刻 cancel，安静下来之后没有活着的图句柄，
// 进行中的那一次调用不抛异常**（`update` 交出 null，`commit` 交出空的晋升）。
//
// ① 备料途中、「还没出过帧就松手」的 commit 途中 cancel：缓存是空的（刚平移到没看过的区域），检查点、已提交的覆盖率
//    都要现备，是真的等待；样例文档带一个栅格组件（它的资产图由执行状态留着）。
// ② `update` 停在 `_settle` 的另存（`detachImage`）上时 cancel：整层的目标（按格子定）、tile 的目标各一个。另存只在
//    Skia 的 GPU 后端上是真的等待（一次读回）：主机的软件光栅化上它在定时器事件之前就完成、Impeller 上原样返回，
//    那里这一条只是走一遍；**在 `-d windows` 上它必须真的停在 `_settle` 里**（设备套件的 live 组）。
//
// 也在真机上跑：`fvm flutter run test/render/v2/live_cancel_test.dart -d <设备>`
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;

const _local = NodeId('l_brush'), _comp = NodeId('c_brush');

/// 另存（`detachImage`）在这个后端上是不是真的等待：Skia 的 GPU 后端（`toImageSync` 的路径、不是 flutter_tester）
bool get _detachWaits => !ui.ImageFilter.isShaderFilterSupported && !Platform.environment.containsKey('FLUTTER_TEST');

void main() {
  late ShaderRegistry shaders;
  final apply = placeInto(_local, _comp).apply;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });
  tearDown(() {
    LiveSession.debugSettleAfter = null;
    LiveSession.debugWaitForCoverage = false;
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

    // 视口那样开会话：请求带着 isCancelled（`_LiveGroup.cancelled`），放弃时先置位、再 cancel
    Future<void> run({required bool viaCommit, required List<int> delaysMs}) async {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 128;
      final base = docs['crop']!.copyWith(develop: docs['locals']!.develop, locals: docs['locals']!.locals);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final source = CanonicalSource(image, sourceOf(w, h));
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
        for (final ms in delaysMs) {
          // 缓存是空的：检查点、已提交的覆盖率都要现备
          cache.clear();
          var cancelled = false;
          final session = await ex.beginLive(
            rq(base, isCancelled: () => cancelled),
            apply: apply,
            targets: targets(),
          );
          final Future<void> busy;
          if (viaCommit) {
            // 还没出过一帧就松手（很快的一点）：commit 里现备、现画
            busy = session.commit(strokeCommitted(strokePrefix(stroke, 40))).then((p) {
              // 放弃之前就晋升完了的：提交后的覆盖率还在后台存回去（一块正在画的会画完、放进缓存）
              stores.add(p.coverageStored);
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
          await Future<void>.delayed(Duration(milliseconds: ms));
          if (!done) busyAtCancel++;
          // 放弃（第二根手指、指针取消、松手时还是笔迹、换图）
          cancelled = true;
          session.cancel();
          try {
            await busy;
          } catch (e) {
            errors.add('等 $ms ms 后 cancel：抛出 ${e.runtimeType}: $e');
          }
          expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        }
        await Future.wait(stores);
        cache.clear();
        await live.settle();
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(busyAtCancel, greaterThan(0), reason: '没有一次落在进行当中：这条用例没有测到东西');
        expect(errors, isEmpty, reason: errors.join('\n'));
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe(frames: 12)}');
      } finally {
        live.stop();
        for (final img in tiles.values) {
          img.dispose();
        }
        cache.clear();
      }
    }

    test('后台备料（prepare）途中 cancel', () async {
      await run(viaCommit: false, delaysMs: [0, 1, 2, 3, 4, 6, 8, 12]);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('松手时还没出过帧（commit 里现备）途中 cancel', () async {
      await run(viaCommit: true, delaysMs: [0, 1, 2, 3, 4, 6, 8, 12]);
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('② update 停在 _settle 的另存上时 cancel', () {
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

    test('整层的目标（按格子定）', () async {
      await run(whole: true, extraTurns: [0, 0, 1, 1, 2, 3, 5, 8]);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('tile 的目标（整张另存）', () async {
      await run(whole: false, extraTurns: [0, 0, 1, 1, 2, 3, 5, 8]);
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
