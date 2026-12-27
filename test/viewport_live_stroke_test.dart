// 涂抹中的画面经过预览区调度（阶段 7b）：`ViewportRenderNotifier` 的 liveArm / liveStart / liveUpdate /
// liveCommit / liveCancel。会话本身（每帧的补丁、晋升）在 render/v2/live_session_test.dart；这里看它接进调度之后：
//
// ① 要 tile 时：提前备好（落笔时用的就是备好的那一个）；涂抹中每帧的画面（实时的 tile 盖在原来的上面）≡「文档 +
//    这一笔的前缀」的冷渲染，shownDoc 仍是落笔前的文档；松手后画面 ≡ 提交后的文档的冷渲染，期间**一个节点都不
//    执行**（晋升出来的图连同键换进画面，提交后的那一批全部命中；接着备的下一个会话也全部命中）。
// ② 只有基层时：同上，实时的那一张代替基层显示，松手后留着显示到基层换成提交后的文档的。
// ③ 没有提前备就落笔：现开，结果一样。
// ④ 取消（待定的一笔被放弃、指针取消）：画面回到落笔前，缓存里没有多出东西。
// ⑤ 提交之后撤销（预览区先后看到提交后的文档和撤销；晋升还在进行 / 已经做完）：画面是落笔前的文档，没有残留。
// ⑥ 涂抹中文档变了（别处改了调色）：按新的文档接着出，≡ 冷渲染；松手后 ≡ 提交后的文档。
// ⑦ 涂抹中视口变了（平移到别处、缩小到只剩基层）：停稳之后按新的目标接着出。
// ⑧ 连着两笔，上一笔还在晋升就落下一笔：第二笔的画面带着第一笔。
// ⑨ 提交被拒绝（liveCommit 之后文档没有变）：liveCancelCommitted 之后画面回到原来的文档。
// ⑩ 蒙版提示：实时的那一张 ≡ 蒙版的冷渲染；松手后留着到 overlay 说换好了。
// ⑪ 效果是中性的局部调整：效果的会话不出图（画面不动），蒙版的照出。
// ⑫ 涂抹中 / 晋升中销毁，⑫′ 涂抹中 / 晋升中换图：没有泄漏的图句柄、没有没结束的渲染、调度器里没有任务。
// ⑱ 涂抹中全尺寸的像素才挂到源图上：会话按有像素重开，之后每帧、松手后都 ≡ 有像素的冷渲染，照常晋升。
// ⑲ 松手到晋升换进画面之间：画面上一直是这一笔的最后一帧（效果和蒙版提示）——提交进文档、下一笔落下、下一笔被
//    放弃都不把它撤掉。
// ⑳ 第一帧之前就松手（很快的一点）：会话没备好时走「留着笔迹」那条路（不在晋升里现备），备好时照常晋升。
// ㉑ 一帧出错之后：这一笔余下的部分退回笔迹（每一次状态更新都有反馈），松手后照常渲染。
// ㉒ 备料做完之后没有新的点（笔按着不动）：自己补一帧，换成真实结果。
// ㉓ 松手后留着的那张基层不盖住拖滑块途中的基层：落地的基层里有这一笔就放掉它。
// ㉔ 会话在涂抹中才开出来：换成真实结果的那一次更新里，画面上这一笔的点数不比上一帧的笔迹少。
// ㉕ 蒙版提示隔帧更新、正好欠着一帧时松手：松手后留着的那一张 ≡ 提交后的蒙版的冷渲染。
// ㉖ 一笔按着不动超过 `liveIdleYield`（指针可以一直不抬起也不取消）：让出调度器里实时那一档，等着它的渲染接着
//    做完；来了新的点重新登记；会话和画面留着，松手照常晋升。
// ㉙ 「备好」（`debugLiveReady`）⇒ 这时落笔，第一帧就是真实结果：目标的检查点被淘汰之后重开的会话不算备好。
//
// 也在真机上跑（设备套件的 live 组）。
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart' show OrientGeometry;
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/input/stroke_input_sampler.dart';
import 'package:e4pix/input/stroke_smoother.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/utils/monotonic.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/live_strokes.dart';
import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';

const int _w = 480, _h = 320;
const _display = Size(40, 80 / 3);
const _local = NodeId('l_brush'), _comp = NodeId('c_brush');

/// 画面上的蒙版提示是哪一种（不算涂抹中的那一层）：`'none'`、`'whole'`（整图）、`'tiles'`（蒙版 tile 盖在整图上面，更清晰的那一种）
String _maskKind(ViewportRenderState st) => st.maskTiles.isNotEmpty ? 'tiles' : (st.maskBase != null ? 'whole' : 'none');

Future<bool> _until(bool Function() ok, {int timeoutMs = 30000}) async {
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
  final idleYieldDefault = ViewportRenderNotifier.liveIdleYield;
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
    // 预加载、拖动降层与这里无关；关掉之后「松手后一个节点都不执行」才数得准
    ViewportRenderNotifier.debugPrefetch = false;
    ViewportRenderNotifier.dragCoarserTiles = false;
    // 这里核对的是每一帧的真实结果：没备好时在会话里等（笔迹兜底的用例自己关掉）
    LiveSession.debugWaitForCoverage = true;
    // 一笔按着不动很久就让出实时那一档（㉖ 自己打开）：这里每交一个点都拿冷渲染核对一遍画面，两个点之间隔的真实
    // 时间由它们定（⑭ 还把渲染拖长），而 ⑦、⑭ 断言的正是涂抹期间那一档一直占着
    ViewportRenderNotifier.liveIdleYield = const Duration(hours: 1);
    addTearDown(() {
      ViewportRenderNotifier.liveIdleYield = idleYieldDefault;
      LiveSession.debugWaitForCoverage = false;
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      ViewportRenderNotifier.debugPrefetch = true;
      ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
    });
  });

  /// [doc]；[gated] 时它的画笔组件都带颜色门（自动蒙版）
  EditDocument docWith({required bool gated}) {
    DocGraphBuilder.debugAutoMask = gated;
    addTearDown(() => DocGraphBuilder.debugAutoMask = false);
    return gated ? withAutoMask(doc) : doc;
  }

  Future<ViewportHarness> harness({bool attach = true}) async {
    final h = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70, attach: attach);
    addTearDown(h.dispose);
    return h;
  }

  /// 要显示 [lod] 这一层的缩放（按这台设备的像素比）
  double zoomFor(ViewportHarness h, EditDocument d, int lod) {
    for (final z in const [1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0, 12.0, 16.0]) {
      if (h.displayLod(d, z) == lod) return z;
    }
    fail('没有显示 LOD $lod 的缩放');
  }

  /// 缩放 [zoom]、画面正中时看得见的那一块（C 坐标；样例文档没有几何），四周再宽出一些：笔画会伸到视口外
  ui.Rect around(double zoom, [Offset center = const Offset(0.5, 0.5)]) => ui.Rect.fromCenter(
    center: Offset(_w * center.dx, _h * center.dy),
    width: _w / zoom * 1.3,
    height: _h / zoom * 1.3,
  ).intersect(const ui.Rect.fromLTWH(12, 12, _w - 24, _h - 24));

  Stroke walk(int seed, double zoom, {Offset center = const Offset(0.5, 0.5), StrokeMode mode = StrokeMode.paint, String id = 's_live'}) {
    final r = around(zoom, center);
    return walkStroke(
      seed,
      Vec2(r.center.dx, r.center.dy),
      within: r,
      id: id,
      radius: (r.shortestSide / 9).clamp(3.0, 14.0),
      step: (r.shortestSide / 22).clamp(1.5, 6.0),
      mode: mode,
    );
  }

  /// 把 [s] 的前 n 个点（[frames] 里的各个 n）一帧一帧交上去；[on] 不为 null 时每帧核对画面 ≡「[on] + 前缀」的冷渲染
  Future<void> paint(
    ViewportHarness h,
    Stroke s,
    List<int> frames,
    BrushStrokePlacement p, {
    EditDocument? on,
    String where = '',
    bool trace = false,
  }) async {
    for (final n in frames) {
      final part = strokePrefix(s, n);
      if (trace) {
        // 像 overlay 那样连同显示坐标交上去（样例文档没有几何：显示坐标 = C × 显示宽度 / 输出宽度）
        final k = _display.width / _w;
        h.notifier.liveUpdate(
          part,
          display: [for (var i = 0; i < part.points.length; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
          displayWidth: 2 * part.radius * k,
        );
      } else {
        h.notifier.liveUpdate(part);
      }
      await h.liveFrame();
      if (on != null) await h.expectLiveShows(p.apply(on, part), '$where 前 $n 个点');
    }
  }

  const frames = [1, 2, 5, 12, 23, 37, 48, 60];

  for (final gated in [false, true]) {
    test('① 要 tile 时：提前备好；每帧 ≡ 冷渲染；松手后 ≡ 提交后的文档，一个节点都不执行${gated ? '（画笔组件带颜色门）' : ''}', () async {
      final doc = docWith(gated: gated);
      // 不挂基层：被 tile 盖住的基层会在空闲之后重画（那是另一层的渲染），这里只数 tile 的
      final h = await harness(attach: false);
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      expect(h.state.complete, isTrue);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveArmed, isTrue, reason: '空闲时应该已经把会话备好');
      final armed = h.notifier.debugLiveSession;

      // 落笔：另一个内容相同的放法（overlay 每次都是新建的）——用的是备好的那一个会话和它的放法
      final p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      expect(identical(p, intent.placement), isTrue, reason: '备好的会话对得上时返回备它时的放法');
      expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: '落笔时不应该重开会话');
      expect(h.scheduler.debugActiveTasks, greaterThan(0), reason: '涂抹期间登记在调度器里');
      final s = walk(11, zoom);
      await paint(h, s, frames, p, on: doc, where: '①');
      expect(h.state.liveTiles, isNotEmpty);
      expect(identical(h.state.shownDoc, doc), isTrue, reason: '涂抹中的画面不算文档的内容');
      expect(armed!.debugFullTargets, 0, reason: '目标都有图：不用整块重画');
      expect(armed.debugPatches, greaterThan(0));

      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.complete, isTrue);
      expect(identical(h.state.shownDoc, committed), isTrue);
      await h.expectLiveShows(committed, '① 提交后');
      expect(ex.debugNodeRuns, runs, reason: '提交后的 tile、接着备的会话都应该全部命中');
      expect(h.notifier.debugLiveArmed, isTrue, reason: '提交之后按新的文档又备好了');
      expect(identical(h.notifier.debugLiveSession, armed), isFalse);
    });
  }

  test('① 补：放大到 8:1 画一笔：每帧 ≡ 冷渲染；松手后 ≡ 提交后的文档，一个节点都不执行', () async {
    final h = await harness(attach: false);
    h.setDoc(doc);
    final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
    final zoom = 8 * _w / (_display.width * dpr);
    expect(h.displayLod(doc, zoom), 0);
    h.view(zoom);
    await h.quiet(what: '打开');
    expect(h.state.complete, isTrue);
    h.notifier.liveArm(LiveBrushIntent(placeInto(_local, _comp)));
    await h.quiet(what: '备会话');
    expect(h.notifier.debugLiveArmed, isTrue);
    final p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
    final s = walk(83, zoom);
    await paint(h, s, frames, p, on: doc, where: '8:1');
    expect(h.state.liveTiles, isNotEmpty);

    final ex = h.notifier.debugExecutor!;
    final runs = Map.of(ex.debugNodeRuns);
    final fin = strokeCommitted(s);
    final committed = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: '提交');
    expect(h.state.liveTiles, isEmpty);
    expect(identical(h.state.shownDoc, committed), isTrue);
    await h.expectLiveShows(committed, '8:1 提交后');
    expect(ex.debugNodeRuns, runs, reason: '晋升之后应该全部命中');
    // 这一笔在画面上看得出来：不然上面的比较什么都没有比
    final seen = h.visible(doc, 0);
    final before = await h.coldTiles(doc, 0, seen), after = await h.coldTiles(committed, 0, seen);
    expect(seen.any((id) => !listEquals(before[id], after[id])), isTrue);
  });

  test('② 只有基层时：实时的那一张代替基层；松手后一个节点都不执行，基层换成提交后的文档的', () async {
    final h = await harness();
    h.setDoc(doc);
    h.view(1);
    await h.quiet(what: '打开');
    expect(h.state.tiles, isEmpty);
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: '备会话');
    expect(h.notifier.debugLiveArmed, isTrue);

    final p = h.notifier.liveStart(intent);
    final s = walk(12, 1.6);
    await paint(h, s, frames, p, on: doc, where: '②');
    expect(h.state.liveBase, isNotNull);
    expect(h.state.liveTiles, isEmpty);
    expect(identical(h.state.baseDoc, doc), isTrue);

    final ex = h.notifier.debugExecutor!;
    final runs = Map.of(ex.debugNodeRuns);
    final fin = strokeCommitted(s);
    final committed = p.apply(doc, fin);
    // 基层先卸下（不渲染）：晋升出来的那一张留在画面上，直接比它——不卸的话它命中缓存、一两帧就把留着的换掉了
    h.notifier.detachBase();
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    expect(await _until(() => h.notifier.debugLastPromotionMs != null), isTrue, reason: '晋升完');
    await pumpFrame();
    expect(identical(h.state.baseDoc, doc), isTrue, reason: '基层还是落笔前的');
    expect(h.state.liveBase, isNotNull, reason: '晋升出来的那一张留着显示');
    expect(
      ViewportHarness.samePixels(
        await pixelsOf(h.state.liveBase!),
        await h.coldWhole(committed, h.notifier.baseLodFor(committed, dragging: false)),
      ),
      isTrue,
      reason: '② 晋升后留着的那一张与提交后的冷渲染不同',
    );
    h.notifier.attachBase();
    await h.quiet(what: '提交');
    expect(h.state.liveBase, isNull, reason: '基层换成提交后的文档的之后，留着的那一张放掉');
    await h.expectShowsCurrent('② 提交后');
    expect(ex.debugNodeRuns, runs, reason: '提交后的基层、接着备的会话都应该全部命中');
  });

  for (final fit in [false, true]) {
    test('平滑的一笔（点从采样器来，${fit ? '适应窗口' : '1:1'}）：每帧 ≡ 冷渲染；松手时补的点和提交紧挨着，照常晋升，'
        '之后一个节点都不执行，≡ 提交后的文档', () async {
      final h = await harness(attach: fit);
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveArmed, isTrue);

      // 指针的轨迹：随机游走换到显示坐标；样例文档没有几何，C = 显示坐标 × 输出宽度 / 显示宽度
      final path = walk(74, fit ? 1.6 : zoom);
      const k = _w / 40;
      final sampler = StrokeInputSampler(
        toCanonical: (d) => Vec2(d.dx * k, d.dy * k),
        smoother: StrokeSmoother.of(0.5, zoom),
      );
      Stroke now(StrokePoints points) => path.copyWith(points: points);
      void hand() => h.notifier.liveUpdate(
        now(sampler.points),
        display: sampler.displayOffsets,
        displayWidth: 2 * path.radius / k,
      );
      final p = h.notifier.liveStart(intent);
      late Offset at;
      for (var i = 0; i < path.points.length; i++) {
        at = Offset(path.points[i].x / k, path.points[i].y / k);
        final t = Duration(milliseconds: 1000 + 8 * i);
        const pen = PointerDeviceKind.stylus;
        final pressure = path.points.pressure[i] / 255;
        sampler.add(
          i == 0
              ? PointerDownEvent(kind: pen, position: at, timeStamp: t, pressure: pressure, pressureMin: 0, pressureMax: 1)
              : PointerMoveEvent(kind: pen, position: at, timeStamp: t, pressure: pressure, pressureMin: 0, pressureMax: 1),
        );
        hand();
        if (!frames.contains(i + 1)) continue;
        await h.liveFrame();
        await h.expectLiveShows(p.apply(doc, now(sampler.points)), '平滑 前 ${i + 1} 个点');
      }
      expect((sampler.displayOffsets.last - at).distance, greaterThan(1 / zoom));

      expect(sampler.finish(const Duration(milliseconds: 1500)), isTrue);
      expect(sampler.length, path.points.length + 1);
      hand();
      final fin = now(sampler.toStrokePoints());
      final committed = p.apply(doc, fin);
      final promoted = h.notifier.debugLastPromotionMs;
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      // 补上的点由会话在晋升里画；之后的渲染全部命中
      expect(await _until(() => h.notifier.debugLastPromotionMs != promoted), isTrue, reason: '照常晋升');
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      await h.quiet(what: '提交');
      expect(ex.debugNodeRuns, runs, reason: '晋升之后应该全部命中');
      if (fit) {
        await h.expectShowsCurrent('平滑 提交后');
      } else {
        expect(identical(h.state.shownDoc, committed), isTrue);
        await h.expectLiveShows(committed, '平滑 提交后');
      }
    });
  }

  test('③ 没有提前备就落笔（擦除）：现开，每帧 ≡ 冷渲染，松手后 ≡ 提交后的文档', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: '打开');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    final p = h.notifier.liveStart(intent);
    expect(identical(p, intent.placement), isTrue);
    final s = walk(13, zoom, mode: StrokeMode.erase);
    await paint(h, s, frames, p, on: doc, where: '③');
    final fin = strokeCommitted(s);
    final committed = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: '提交');
    await h.expectShowsCurrent('③ 提交后');
  });

  test('④ 取消：画面回到落笔前，缓存里没有多出东西；之后还能接着画', () async {
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final cache = h.container.read(renderCacheProvider);
      final entries = cache.length;
      final p = h.notifier.liveStart(intent);
      final s = walk(14, fit ? 1.6 : zoom);
      await paint(h, s, const [1, 9, 30], p);
      expect(fit ? h.state.liveBase : h.state.liveTiles.isNotEmpty ? h.state.liveTiles : null, isNotNull);
      h.notifier.liveCancel();
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull);
      await h.quiet(what: '取消');
      expect(cache.length, entries, reason: '取消的一笔不往缓存里放东西（fit=$fit）');
      await h.expectShowsCurrent('④ 取消后（fit=$fit）');
      // 接着画一笔：照常
      expect(h.notifier.debugLiveArmed, isTrue, reason: '取消之后重新备好');
      final p2 = h.notifier.liveStart(intent);
      await paint(h, s, const [3, 20], p2, on: doc, where: '④ 取消后再画');
      h.notifier.liveCancel();
      await h.quiet(what: '再取消');
      await h.dispose();
    }
  });

  test('⑤ 提交之后撤销（预览区两次文档变化都看到了；晋升还在进行 / 已经做完）：画面是落笔前的文档', () async {
    addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
    for (final (fit, gated) in [(false, true), (false, false), (true, true), (true, false)]) {
      final where = 'fit=$fit，晋升${gated ? '还在进行' : '照常'}';
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      final p = h.notifier.liveStart(intent);
      final s = walk(15, fit ? 1.6 : zoom);
      await paint(h, s, const [1, 14, 40, 60], p);
      final fin = strokeCommitted(s);
      final gate = Completer<void>();
      if (gated) ViewportRenderNotifier.debugBeforePromote = () => gate.future;
      var changes = 0;
      final sub = h.container.listen(debouncedDocumentProvider, (_, _) => changes++);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(doc, fin));
      // 两次 setDoc 之间要让出事件循环：连着设的话 Riverpod 并成一次、前后的值相同，预览区一次变化都看不到
      await pumpFrame();
      // 撤销：回到落笔前的那一份（同一个对象）
      h.setDoc(doc);
      await pumpFrame();
      sub.close();
      expect(changes, 2, reason: '预览区应该先后看到提交后的文档和撤销（$where）');
      if (gated) {
        gate.complete();
        ViewportRenderNotifier.debugBeforePromote = null;
      }
      await h.quiet(what: '撤销');
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull, reason: '撤销之后不该还留着晋升出来的那一张（$where）');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('⑤ 撤销后（$where）');
      // 重做：命中晋升时放进缓存的
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final redo = p.apply(doc, fin);
      h.setDoc(redo);
      await _until(() => fit ? identical(h.state.baseDoc, redo) : identical(h.state.shownDoc, redo));
      if (!fit) expect(ex.debugNodeRuns, runs, reason: '重做命中晋升时放进缓存的 tile');
      await h.quiet(what: '重做');
      await h.expectShowsCurrent('⑤ 重做后（fit=$fit）');
      await h.dispose();
    }
  });

  test('⑥ 涂抹中文档变了：按新的文档接着出；松手后 ≡ 提交后的文档', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: '打开');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    final p = h.notifier.liveStart(intent);
    final s = walk(16, zoom);
    await paint(h, s, const [1, 10, 25], p, on: doc, where: '⑥ 之前');
    final first = h.notifier.debugLiveSession;
    final doc2 = doc.copyWith(develop: doc.develop.copyWith(exposure: doc.develop.exposure + 0.35));
    h.setDoc(doc2);
    // 新的会话把到目前为止的整笔补上（不用再交点）
    await h.liveFrame();
    expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: '文档变了：另开一个会话');
    await h.expectLiveShows(p.apply(doc2, strokePrefix(s, 25)), '⑥ 文档变了之后');
    await paint(h, s, const [33, 47, 60], p, on: doc2, where: '⑥ 之后');
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    h.setDoc(p.apply(doc2, fin));
    await h.quiet(what: '提交');
    await h.expectShowsCurrent('⑥ 提交后');
  });

  test('⑥ 补：涂抹中撤掉同一项里的上一笔：接着出，松手后 ≡ 提交后的文档；撤掉的是这一项：松手后画面 ≡ 撤销后的文档', () async {
    final h = await harness();
    final placed = placeInto(_local, _comp);
    final zoom = zoomFor(h, doc, 0);
    final older = placed.apply(doc, strokeCommitted(walk(17, zoom, id: 's_older')));
    h.setDoc(older);
    h.view(zoom);
    await h.quiet(what: '打开');
    final s = walk(18, zoom);
    var p = h.notifier.liveStart(LiveBrushIntent(placed));
    await paint(h, s, const [1, 10, 25], p, on: older, where: '⑥ 补 撤销之前');
    h.setDoc(doc);
    await h.liveFrame();
    await paint(h, s, const [33, 60], p, on: doc, where: '⑥ 补 撤销之后');
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    final committed = p.apply(doc, fin);
    h.setDoc(committed);
    await h.quiet(what: '提交');
    await h.expectShowsCurrent('⑥ 补 提交后');

    // 这一项整个没了：提交什么都改不了，预览区收到的是「没有提交」
    final gone = committed.copyWith(locals: [for (final l in committed.locals) if (l.id != _local) l]);
    p = h.notifier.liveStart(LiveBrushIntent(placed));
    await paint(h, s, const [1, 10], p, where: '⑥ 补 去掉之前');
    h.setDoc(gone);
    for (final n in const [20, 40, 60]) {
      h.notifier.liveUpdate(strokePrefix(s, n));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    h.notifier.liveCommit(fin);
    h.notifier.liveCancelCommitted();
    await h.quiet(what: '去掉之后');
    await h.expectShowsCurrent('⑥ 补 去掉之后');
  });

  test('⑦ 涂抹中视口变了：平移到别处、缩小到只剩基层，停稳之后按新的目标接着出', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: '打开');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    final p = h.notifier.liveStart(intent);
    // 这一笔横跨两个视口
    const wide = ui.Rect.fromLTRB(_w * 0.3, _h * 0.3, _w * 0.8, _h * 0.7);
    final s = walkStroke(17, const Vec2(_w * 0.5, _h * 0.5), within: wide, radius: 7, step: 5, points: 70);
    await paint(h, s, const [1, 12, 30], p, on: doc, where: '⑦ 之前');
    final first = h.notifier.debugLiveSession;
    // 平移（涂抹中鼠标滚轮、窗口大小变了……）
    h.view(zoom, const Offset(0.62, 0.55));
    expect(await _until(() => !identical(h.notifier.debugLiveSession, first) && h.notifier.debugLiveSession != null), isTrue);
    await h.quiet(what: '平移', stroking: true);
    await h.liveFrame();
    await h.expectLiveShows(p.apply(doc, strokePrefix(s, 30)), '⑦ 平移之后');
    await paint(h, s, const [41, 52], p, on: doc, where: '⑦ 平移之后');
    // 缩小到只剩基层
    h.view(1);
    final second = h.notifier.debugLiveSession;
    expect(await _until(() => !identical(h.notifier.debugLiveSession, second) && h.notifier.debugLiveSession != null), isTrue);
    await h.liveFrame();
    expect(await _until(() => h.state.liveBase != null), isTrue);
    await paint(h, s, const [61, 70], p);
    final part = p.apply(doc, strokePrefix(s, 70));
    final baseLod = h.notifier.baseLodFor(doc, dragging: false);
    expect(
      ViewportHarness.samePixels(await pixelsOf(h.state.liveBase!), await h.coldWhole(part, baseLod)),
      isTrue,
      reason: '⑦ 缩小之后实时的基层与冷渲染不同',
    );
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    h.setDoc(p.apply(doc, fin));
    await h.quiet(what: '提交');
    await h.expectShowsCurrent('⑦ 提交后');
  });

  for (final gated in [false, true]) {
    test('⑧ 连着两笔，上一笔还在晋升就落下一笔：第二笔的画面带着第一笔${gated ? '（画笔组件带颜色门）' : ''}', () async {
      final doc = docWith(gated: gated);
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = LiveBrushIntent(placeInto(_local, _comp));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        final p1 = h.notifier.liveStart(intent);
        final s1 = walk(18, fit ? 1.6 : zoom, id: 's_one');
        await paint(h, s1, const [1, 20, 60], p1);
        final f1 = strokeCommitted(s1);
        final d1 = p1.apply(doc, f1);
        h.notifier.liveCommit(f1);
        h.setDoc(d1);
        // 不等：马上第二笔
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s2 = walk(19, fit ? 1.6 : zoom, id: 's_two');
        await paint(h, s2, const [1, 8, 30, 60], p2, on: d1, where: '⑧ 第二笔（fit=$fit）');
        final f2 = strokeCommitted(s2);
        final d2 = p2.apply(d1, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        await h.quiet(what: '提交');
        await h.expectShowsCurrent('⑧ 两笔之后（fit=$fit）');
        await h.dispose();
      }
    });
  }

  // 松手、晋升换进画面之后，覆盖率还在存回去（`LivePromotion.coverageStored`）：实时那一档已经放开，下一笔的会话不等它
  group('⑧ 补：上一笔的覆盖率还在存回去', () {
    late Completer<void> gate;
    setUp(() {
      gate = Completer<void>();
      LiveSession.debugBeforeStore = () => gate.future;
      ViewportRenderNotifier.debugRecordSelEvents = true;
      addTearDown(() {
        LiveSession.debugBeforeStore = null;
        ViewportRenderNotifier.debugRecordSelEvents = false;
        if (!gate.isCompleted) gate.complete();
      });
    });

    /// 画一笔、松手，等晋升换进画面；存回去的那一段停在 [gate] 上。返回提交后的文档
    Future<(ViewportHarness, EditDocument, double)> afterFirst(bool fit) async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p1 = h.notifier.liveStart(intent);
      final s1 = walk(81, fit ? 1.6 : zoom, id: 's_store_1');
      await paint(h, s1, const [1, 20, 60], p1);
      final f1 = strokeCommitted(s1);
      final d1 = p1.apply(doc, f1);
      h.notifier.debugSelEvents.clear();
      h.notifier.liveCommit(f1);
      h.setDoc(d1);
      expect(
        await _until(() => h.notifier.debugSelEvents.any((e) => e.$1 == 'promoted')),
        isTrue,
        reason: '⑧ 补：第一笔没有晋升完（${h.notifier.debugBusy}）',
      );
      expect(h.notifier.debugSelEvents.any((e) => e.$1 == 'liveEnd'), isFalse, reason: '⑧ 补：存回去的那一段应当还停着');
      return (h, d1, fit ? 1.6 : zoom);
    }

    for (final fit in [false, true]) {
      test('下一笔的会话不等它就开，也不等它就备好（fit=$fit）', () async {
        final (h, d1, _) = await afterFirst(fit);
        expect(
          await _until(() => h.notifier.debugLiveArmed, timeoutMs: 8000),
          isTrue,
          reason: '⑧ 补：覆盖率还在存回去时，下一笔的会话应当已经开出来（${h.notifier.debugBusy}）',
        );
        expect(
          await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000),
          isTrue,
          reason: '⑧ 补：覆盖率还在存回去时，下一笔应当已经备好（${h.notifier.debugNotReadyWhy}）',
        );
        expect(h.notifier.debugSelEvents.any((e) => e.$1 == 'liveEnd'), isFalse, reason: '⑧ 补：存回去的那一段应当还停着');
        gate.complete();
        await h.quiet(what: '⑧ 补 存完');
        expect(h.notifier.debugLiveReady, isTrue, reason: '⑧ 补：存完之后下一笔备好');
        await h.expectShowsCurrent('⑧ 补 存完之后（fit=$fit）');
        expect(identical(h.state.shownDoc ?? h.state.baseDoc, d1), isTrue);
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('这时落下一笔：不等存完，每帧 ≡ 冷渲染，松手后 ≡ 提交后的文档（fit=$fit）', () async {
        // 没备好的帧不在会话里等：出不了真实结果的那一帧对不上冷渲染
        LiveSession.debugWaitForCoverage = false;
        final (h, d1, z) = await afterFirst(fit);
        expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: '⑧ 补：下一笔没有备好');
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s2 = walk(82, z, id: 's_store_2');
        await paint(h, s2, const [1, 8, 30, 60], p2, on: d1, where: '⑧ 补 第二笔（fit=$fit）');
        expect(h.notifier.debugSelEvents.any((e) => e.$1 == 'liveEnd'), isFalse, reason: '⑧ 补：存回去的那一段应当还停着');
        final f2 = strokeCommitted(s2);
        final d2 = p2.apply(d1, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        gate.complete();
        await h.quiet(what: '⑧ 补 提交');
        await h.expectShowsCurrent('⑧ 补 两笔之后（fit=$fit）');
        // 两笔存回去的覆盖率：再落一笔，每帧照样 ≡ 冷渲染
        expect(h.notifier.debugLiveReady, isTrue, reason: '⑧ 补：两笔都存完之后没有备好');
        final p3 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s3 = walk(85, z, id: 's_store_2b');
        await paint(h, s3, const [1, 20, 60], p3, on: d2, where: '⑧ 补 第三笔（fit=$fit）');
        final f3 = strokeCommitted(s3);
        h.notifier.liveCommit(f3);
        h.setDoc(p3.apply(d2, f3));
        await h.quiet(what: '⑧ 补 第三笔 提交');
        await h.expectShowsCurrent('⑧ 补 三笔之后（fit=$fit）');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('这时撤销、重做：画面 ≡ 那一步的文档（fit=$fit）', () async {
        final (h, d1, _) = await afterFirst(fit);
        h.setDoc(doc);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        gate.complete();
        await h.quiet(what: '⑧ 补 撤销');
        await h.expectShowsCurrent('⑧ 补 撤销之后（fit=$fit）');
        h.setDoc(d1);
        await h.quiet(what: '⑧ 补 重做');
        await h.expectShowsCurrent('⑧ 补 重做之后（fit=$fit）');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('这时换到另一个组件再画一笔：每帧 ≡ 冷渲染（fit=$fit）', () async {
        final (h, d1, z) = await afterFirst(fit);
        final other = LiveBrushIntent(placeNew(const NodeId('l_other'), const NodeId('c_other'), const {'exposure': 0.6}));
        h.notifier.liveArm(other);
        final p2 = h.notifier.liveStart(other);
        final s2 = walk(83, z, id: 's_store_other');
        await paint(h, s2, const [1, 12, 40], p2, on: d1, where: '⑧ 补 另一个组件（fit=$fit）');
        gate.complete();
        final f2 = strokeCommitted(strokePrefix(s2, 40));
        final d2 = p2.apply(d1, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        await h.quiet(what: '⑧ 补 另一个组件 提交');
        await h.expectShowsCurrent('⑧ 补 另一个组件之后（fit=$fit）');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('连着两笔都还没存完时再画一笔、松手（还没有真实结果：留着笔迹）：之后画面 ≡ 三笔之后的文档（fit=$fit）', () async {
        LiveSession.debugWaitForCoverage = false;
        final (h, d1, z) = await afterFirst(fit);
        expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: '⑧ 补：第二笔没有备好');
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s2 = walk(84, z, id: 's_store_3');
        await paint(h, s2, const [1, 15, 40], p2, on: d1, where: '⑧ 补 第二笔（fit=$fit）');
        final f2 = strokeCommitted(strokePrefix(s2, 40));
        final d2 = p2.apply(d1, f2);
        h.notifier.debugSelEvents.clear();
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        expect(
          await _until(() => h.notifier.debugSelEvents.any((e) => e.$1 == 'promoted')),
          isTrue,
          reason: '⑧ 补：第二笔没有晋升完（${h.notifier.debugBusy}）',
        );
        expect(await _until(() => h.notifier.debugLiveArmed, timeoutMs: 8000), isTrue, reason: '⑧ 补：第三笔的会话没有开出来');
        expect(h.notifier.debugLiveReady, isFalse, reason: '⑧ 补：手头的覆盖率差着两笔，这时落笔第一帧出不了真实结果');
        final p3 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
        final s3 = walk(86, z, id: 's_store_3b');
        await paint(h, s3, const [1, 15, 40], p3, trace: true);
        expect(h.state.liveTraces, isNotEmpty, reason: '⑧ 补：前两笔的覆盖率都还没存完，这一笔应当先出笔迹');
        final f3 = strokeCommitted(strokePrefix(s3, 40));
        final d3 = p3.apply(d2, f3);
        h.notifier.liveCommit(f3);
        h.setDoc(d3);
        gate.complete();
        await h.quiet(what: '⑧ 补 第三笔 提交');
        await h.expectShowsCurrent('⑧ 补 三笔之后（fit=$fit）');
        expect(h.state.liveTraces, isEmpty, reason: '⑧ 补：画面上的文档有了这一笔，笔迹应当撤掉');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  });

  test('⑨ 提交被拒绝：liveCancelCommitted 之后画面回到原来的文档', () async {
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      final p = h.notifier.liveStart(intent);
      final s = walk(20, fit ? 1.6 : zoom);
      await paint(h, s, const [1, 30, 60], p);
      h.notifier.liveCommit(strokeCommitted(s));
      // 文档没有变
      h.notifier.liveCancelCommitted();
      await h.quiet(what: '拒绝');
      expect(h.state.liveBase, isNull);
      expect(h.state.liveTiles, isEmpty);
      await h.expectShowsCurrent('⑨ 提交被拒绝之后（fit=$fit）');
      await h.dispose();
    }
  });

  for (final gated in [false, true]) {
    test('⑩ 蒙版提示：实时的那几张 ≡ 蒙版的冷渲染；松手后晋升出来的接着显示${gated ? '（画笔组件带颜色门）' : ''}', () async {
      final doc = docWith(gated: gated);
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.notifier.showMask(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p = h.notifier.liveStart(intent);
      final s = walk(21, zoom);
      // 蒙版提示隔帧更新（7b 第六段 b）：隔过去的那一帧画面上留着上一帧的那一张（就是上一个前缀的结果），下一帧用最新的
      // 点补上——这里每次都等到会话把欠着的补完（`liveFrame` 等到 `debugLiveSettled`），所以每一张 ≡ 这一次的前缀
      final skips0 = h.notifier.debugMaskSkips;
      for (final n in const [1, 15, 30, 44, 52, 60]) {
        final part = strokePrefix(s, n);
        h.notifier.liveUpdate(part);
        await h.liveFrame();
        await h.expectLiveShows(p.apply(doc, part), '⑩ 前 $n 个点');
        await h.expectMaskShows(p.apply(doc, part), _local, '⑩ 前 $n 个点：实时的蒙版提示');
      }
      expect(h.notifier.debugMaskSkips - skips0, greaterThan(0), reason: '⑩ 蒙版提示应当隔帧更新');
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('⑩ 提交后');
      await h.expectMaskShows(committed, _local, '⑩ 提交后（晋升出来的接着显示）');
      // 接着画第二笔：留着的那一张当底
      final p2 = h.notifier.liveStart(intent);
      final s2 = walk(22, zoom, id: 's_two');
      h.notifier.liveUpdate(strokePrefix(s2, 40));
      await h.liveFrame();
      await h.expectMaskShows(p2.apply(committed, strokePrefix(s2, 40)), _local, '⑩ 第二笔：实时的蒙版提示');
      h.notifier.liveCancel();
      await h.expectMaskShows(committed, _local, '⑩ 取消第二笔：回到第一笔之后的那几张');
      h.notifier.showMask(null);
      expect(h.state.maskLocal, isNull, reason: '蒙版提示关掉');
      await h.quiet(what: '收尾');
    });
  }

  test('⑪ 效果是中性的局部调整：效果的会话不出图，蒙版的照出', () async {
    final neutral = doc.addLocal(localOf('l_n', [const BrushComponent(id: NodeId('c_n'), strokes: [])], const {}));
    const local = NodeId('l_n'), comp = NodeId('c_n');
    final h = await harness();
    h.setDoc(neutral);
    final zoom = zoomFor(h, neutral, 0);
    h.view(zoom);
    await h.quiet(what: '打开');
    final intent = LiveBrushIntent(placeInto(local, comp), mask: const LiveMaskTarget(local));
    final p = h.notifier.liveStart(intent);
    final s = walk(23, zoom);
    for (final n in const [1, 20, 60]) {
      final part = strokePrefix(s, n);
      h.notifier.liveUpdate(part);
      await h.liveFrame();
      expect(h.state.liveTiles, isEmpty, reason: '效果是中性的：画面不动');
      await h.expectMaskShows(p.apply(neutral, part), local, '⑪ 前 $n 个点：涂抹期间临时显示的蒙版提示');
    }
    final fin = strokeCommitted(s);
    h.notifier.liveCommit(fin);
    h.setDoc(p.apply(neutral, fin));
    await h.quiet(what: '提交');
    await h.expectShowsCurrent('⑪ 提交后');
    expect(h.state.maskLocal, isNull, reason: '松手后按开关收起（临时显示的）');
    h.notifier.liveArm(null);
    expect(h.state.maskLocal, isNull);
  });

  test('⑫ 涂抹中销毁、晋升中销毁：没有泄漏的图句柄、没有没结束的渲染', () async {
    // 先跑一遍：进程里共用、不释放的东西不算泄漏
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(doc);
    warm.view(2);
    await warm.quiet(what: '预热');
    await warm.dispose();

    final live = LiveImages(traces: const bool.fromEnvironment('LEAK_TRACES'));
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns, sessions0 = DocRenderExecutor.debugLiveSessions;
    for (final ending in ['涂抹中', '晋升中', '备好了没有用', '提交之后']) {
      for (final fit in [false, true]) {
        final h = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        h.notifier.showMask(_local);
        final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        if (ending != '备好了没有用') {
          final p = h.notifier.liveStart(intent);
          final s = walk(24, fit ? 1.6 : zoom);
          await paint(h, s, const [1, 22, 50], p);
          if (ending != '涂抹中') {
            final fin = strokeCommitted(s);
            h.notifier.liveCommit(fin);
            h.setDoc(p.apply(doc, fin));
            if (ending == '提交之后') await h.quiet(what: '提交');
          }
        }
        final scheduler = h.scheduler;
        final cache = h.container.read(renderCacheProvider);
        await h.dispose();
        expect(await _until(() => DocRenderExecutor.debugLiveRuns == runs0), isTrue, reason: '$ending（fit=$fit）：还有没结束的渲染');
        // 销毁时还在进行的渲染把算完的东西照常放进缓存（缓存跟着预览区走，app 里不会中途没有）：这里再清一次
        cache.clear();
        expect(DocRenderExecutor.debugLiveSessions, sessions0, reason: '$ending（fit=$fit）：还有没结束的会话');
        expect(scheduler.debugActiveTasks, 0, reason: '$ending（fit=$fit）：调度器里还有任务');
        for (var i = 0; i < 3; i++) {
          await pumpFrame();
        }
        for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await live.settle();
        expect(live.count, 0, reason: '$ending（fit=$fit）：还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
      }
    }
  });

  test('⑬ 会话备好要等已提交的覆盖率：空闲时的备料画好才算备好；缓存里没有时落笔在笔尖周围备块，结果照样 ≡ 冷渲染', () async {
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      // 缓存里没有已提交的覆盖率（手机 N = 500 时缓存满了的情形）。目标的检查点也不在：它们由会话开出来之后的备料
      // 现算（㉚），覆盖率要等选中这个局部调整
      final cache = h.container.read(renderCacheProvider);
      cache.clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveArmed, isTrue, reason: '会话照样备好（fit=$fit）');
      expect(h.notifier.debugLiveReady, isFalse, reason: '已提交的覆盖率不在缓存里：还不算备好（fit=$fit）');
      // 选中这个局部调整：空闲时的备料把整块的覆盖率画好，会话这才算备好
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: '空闲时的备料');
      expect(h.notifier.debugLiveReady, isTrue, reason: '备料画好之后算备好（fit=$fit）');
      var p = h.notifier.liveStart(intent);
      final s1 = walk(31, fit ? 1.6 : zoom, id: 's_one');
      await paint(h, s1, const [1, 12, 30, 60], p, on: doc, where: '⑬ 备好之后（fit=$fit）');
      expect(h.notifier.debugLiveSession!.debugTipBlocks, 0, reason: '整块的在手上：不用在笔尖周围备');
      final f1 = strokeCommitted(s1);
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      h.setDoc(d1);
      await h.quiet(what: '第一笔提交');
      await h.expectShowsCurrent('⑬ 第一笔之后（fit=$fit）');

      // 不选中（没有备料）、收起画笔工具（没有备好的会话）、清掉缓存，再落笔：现开的会话在缓存里找不到已提交的
      // 覆盖率，在笔尖周围备块
      h.container.read(selectedLocalIdProvider.notifier).set(null);
      h.notifier.liveArm(null);
      final d1b = d1.copyWith(develop: d1.develop.copyWith(exposure: 0.15));
      h.setDoc(d1b);
      await h.quiet(what: '改调色');
      cache.clear();
      final blocks = h.notifier.debugTipBlocks;
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s2 = walk(32, fit ? 1.6 : zoom, id: 's_two');
      await paint(h, s2, const [1, 8, 30, 60], p, on: d1b, where: '⑬ 缓存里没有（fit=$fit）');
      final f2 = strokeCommitted(s2);
      final d2 = p.apply(d1b, f2);
      h.notifier.liveCommit(f2);
      h.setDoc(d2);
      await h.quiet(what: '第二笔提交');
      expect(h.notifier.debugTipBlocks, greaterThan(blocks), reason: '缓存里没有：应当在笔尖周围备过（fit=$fit）');
      await h.expectShowsCurrent('⑬ 第二笔之后（fit=$fit）');
      // 画笔工具再指着它、再选中：空闲时的备料（在晋升存回去的块之外）把整块画好，又算备好
      h.notifier.liveArm(intent);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: '又一次备料');
      expect(h.notifier.debugLiveReady, isTrue, reason: '备料做完又算备好（fit=$fit）');
      await h.dispose();
    }
  });

  group('⑬ 补：出过真实结果之后走出备好的那一块', () {
    // 挡着各个会话备下一块的那一道；[release] 放行一块，之后的一块照样挡着
    final gates = Map<LiveSession, Completer<void>>.identity();
    late EditDocument on;

    setUp(() {
      LiveSession.debugWaitForCoverage = false;
      LiveSession.debugTipMargin = 8;
      LiveSession.debugTipAlign = 32;
      LiveSession.debugBeforePrepareNext = (s) => gates[s]?.future ?? Future.value();
    });
    tearDown(() {
      gates.clear();
      LiveSession.debugTipMargin = null;
      LiveSession.debugTipAlign = null;
      LiveSession.debugBeforePrepareNext = null;
      LiveSession.debugBeforeStore = null;
    });

    /// 横穿画面的一笔：每一步都往前走，走几步就出备好的那一块
    Stroke across(double zoom, {bool fit = false, StrokeMode mode = StrokeMode.paint, String id = 's_far', bool pen = false}) {
      final r = around(fit ? 1.3 : zoom).deflate(fit ? 24 : 12);
      const n = 60;
      final pts = [
        for (var i = 0; i < n; i++)
          Vec2(r.left + r.width * i / (n - 1), r.center.dy + r.height * 0.3 * math.sin(i / 9)),
      ];
      return Stroke(
        id: NodeId(id),
        points: StrokePoints.fromVecs(pts, pressure01: [for (var i = 0; i < n; i++) pen ? 0.2 + 0.6 * i / n : 1.0]),
        radius: fit ? 9 : 4,
        hardness: 0.7,
        flow: 1,
        opacity: 1,
        mode: mode,
        pressure: pen ? const PressureMapping(size: true, minSize: 0.3) : PressureMapping.none,
      );
    }

    void feedTo(ViewportHarness h, Stroke s, int n) {
      final part = strokePrefix(s, n);
      final k = _display.width / _w;
      h.notifier.liveUpdate(
        part,
        display: [for (var i = 0; i < n; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
        displayWidth: 2 * part.radius * k,
      );
    }

    Future<void> pumpUntil(bool Function() ok, String what) async {
      final sw = Stopwatch()..start();
      while (!ok()) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (sw.elapsedMilliseconds > 15000) fail('等不到：$what');
      }
    }

    int effectPoints(ViewportHarness h) => h.notifier.debugLiveShownPoints;
    int maskPoints(ViewportHarness h) => h.notifier.debugLiveMaskShownPoints;

    /// 落笔，出过真实结果（前 3 个点），之后的块都挡着。[mask]：带蒙版提示的会话；[shown]：「显示蒙版」开着（关着时
    /// 提示那一张要重画一次，整块的覆盖率又进了缓存：再清一次，落笔时另开会话）
    Future<({ViewportHarness h, BrushStrokePlacement p, double zoom})> open({
      bool fit = false,
      bool mask = false,
      bool? shown,
      EditDocument? document,
    }) async {
      final h = await harness();
      on = document ?? doc;
      await h.container.read(activeFilePathProvider.notifier).set('a.jpg');
      h.setDoc(on);
      final zoom = fit ? 1.0 : zoomFor(h, on, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      if (shown ?? mask) h.notifier.showMask(_local);
      final intent = LiveBrushIntent(
        placeInto(_local, _comp),
        mask: mask ? const LiveMaskTarget(_local) : null,
      );
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      // 整块的已提交覆盖率不在手上、也不在缓存里：重开会话
      h.container.read(renderCacheProvider).clear();
      h.notifier.liveArm(null);
      h.notifier.liveArm(intent);
      await h.quiet(what: '再备');
      if (!mask || (shown ?? mask)) return (h: h, p: h.notifier.liveStart(intent), zoom: zoom);
      h.container.read(renderCacheProvider).clear();
      final p = intent.placement;
      final reopen = BrushStrokePlacement(local: p.local, apply: p.apply, labelKeys: p.labelKeys, key: 'reopen');
      return (h: h, p: h.notifier.liveStart(LiveBrushIntent(reopen, mask: intent.mask)), zoom: zoom);
    }

    Future<void> firstReal(ViewportHarness h, Stroke s, {bool neutral = false}) async {
      feedTo(h, s, 3);
      await h.liveFrame();
      // 落笔时这一块还没有备好：先是笔迹，备好之后才换成真实结果。主机上备料在一帧之内做完，真机上要隔几帧
      final mask = h.notifier.debugLiveMaskSession;
      await pumpUntil(
        () => h.notifier.debugLiveSettled && (neutral || effectPoints(h) == 3) && (mask == null || maskPoints(h) == 3),
        '第一次真实结果',
      );
      expect(h.state.liveTraces, isEmpty);
      for (final x in [h.notifier.debugLiveSession, h.notifier.debugLiveMaskSession]) {
        if (x != null) gates[x] = Completer<void>();
      }
    }

    void release(LiveSession s) {
      final g = gates[s]!;
      gates[s] = Completer<void>();
      g.complete();
    }

    void openGates() {
      final all = [...gates.values];
      gates.clear();
      for (final g in all) {
        g.complete();
      }
    }

    /// 走到第一次有会话在等为止，返回走到第几个点；每一帧都核对
    Future<int> walkOut(ViewportHarness h, Stroke s, bool Function() out, void Function(int n) each) async {
      for (var n = 4; n <= s.points.length; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        await pumpUntil(() => out() || h.notifier.debugLiveSettled, '第 $n 个点');
        each(n);
        if (out()) return n;
      }
      fail('整笔都没有走出备好的那一块');
    }

    /// 画面：认的那个会话的结果（[real] 个点）加上笔迹正好到第 [n] 个点
    void joined(ViewportHarness h, int real, int n, {required bool waits, String where = ''}) {
      if (!waits) {
        expect(h.state.liveTraces, isEmpty, reason: '$where 前 $n 个点：不在等，没有笔迹');
        return;
      }
      final t = h.state.liveTraces.single;
      expect(t.points.length, n, reason: '$where：笔迹到最后一个点');
      expect(t.from, real - 1, reason: '$where：从结果的最后一个点画起');
    }

    for (final fit in [false, true]) {
      test('笔迹接上，真实的部分 ≡ 那个前缀的冷渲染，块到了收掉（fit=$fit）', () async {
        final o = await open(fit: fit);
        final h = o.h, s = across(o.zoom, fit: fit);
        await firstReal(h, s);
        bool out() => h.notifier.debugLiveWaiting.effect;
        final at = await walkOut(h, s, out, (n) => joined(h, effectPoints(h), n, waits: out()));
        final real = effectPoints(h);
        expect(real, inExclusiveRange(0, at));
        for (final n in [at + 1, at + 3]) {
          feedTo(h, s, n);
          await pumpFrame();
          joined(h, real, n, waits: true, where: '等着');
          expect(effectPoints(h), real);
          expect(h.notifier.debugFeedbackShownPoints, n);
          await h.expectLiveShows(o.p.apply(on, strokePrefix(s, real)), '等着（fit=$fit）');
        }
        expect(h.notifier.debugLiveSettled, isFalse);
        expect(h.notifier.debugTailFrames, greaterThan(0));
        openGates();
        await h.liveFrame();
        joined(h, effectPoints(h), at + 3, waits: false);
        expect(effectPoints(h), at + 3);
        await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at + 3)), '块到了（fit=$fit）');
        await paint(h, s, const [50, 60], o.p, on: on, where: '之后（fit=$fit）', trace: true);
        h.notifier.liveCancel();
        await h.quiet(what: '放弃');
      });
    }

    test('蒙版提示开着，只有效果在等：没有笔迹，提示每帧都更新', () async {
      final o = await open(mask: true);
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final eff = h.notifier.debugLiveSession!;
      gates.remove(h.notifier.debugLiveMaskSession!)!.complete();
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
      for (final n in [at + 1, at + 2, at + 3]) {
        final skips = h.notifier.debugMaskSkips;
        feedTo(h, s, n);
        await pumpUntil(() => maskPoints(h) == n && !h.notifier.debugLiveWaiting.mask, '提示到第 $n 个点');
        expect(h.notifier.debugMaskSkips, skips, reason: '不隔过去');
        expect(h.state.liveTraces, isEmpty);
        expect(effectPoints(h), lessThan(at));
        expect(h.notifier.debugFeedbackShownPoints, n);
        await h.expectMaskShows(o.p.apply(on, strokePrefix(s, n)), _local, '提示，前 $n 个点');
      }
      release(eff);
      openGates();
      await h.liveFrame();
      await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at + 3)), '都到了');
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });

    test('只有提示在等：笔迹从提示的点数画起，效果每帧都更新', () async {
      final o = await open(mask: true);
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.remove(h.notifier.debugLiveSession!)!.complete();
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.mask, (_) {});
      final red = maskPoints(h);
      for (final n in [at + 1, at + 2]) {
        feedTo(h, s, n);
        await pumpUntil(() => effectPoints(h) == n && !h.notifier.debugLiveWaiting.effect, '效果到第 $n 个点');
        joined(h, red, n, waits: true);
        await h.expectLiveShows(o.p.apply(on, strokePrefix(s, n)), '效果，前 $n 个点');
        await h.expectMaskShows(o.p.apply(on, strokePrefix(s, red)), _local, '提示停着');
      }
      openGates();
      await h.liveFrame();
      joined(h, maskPoints(h), at + 2, waits: false);
      expect(maskPoints(h), at + 2);
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });

    for (final effectFirst in [true, false]) {
      test('两个会话都在等，${effectFirst ? '效果' : '提示'}先到：笔迹只跟着提示', () async {
        final o = await open(mask: true);
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s);
        final eff = h.notifier.debugLiveSession!, mask = h.notifier.debugLiveMaskSession!;
        ({bool effect, bool mask}) w() => h.notifier.debugLiveWaiting;
        final at = await walkOut(h, s, () => w().effect && w().mask, (_) {});
        final red = maskPoints(h);
        joined(h, red, at, waits: true);
        release(effectFirst ? eff : mask);
        if (effectFirst) {
          await pumpUntil(() => effectPoints(h) == at, '效果先到');
          joined(h, red, at, waits: true, where: '效果到了、提示没到');
        } else {
          await pumpUntil(() => maskPoints(h) == at, '提示先到');
          joined(h, at, at, waits: false, where: '提示到了、效果没到');
          expect(effectPoints(h), lessThan(at));
        }
        openGates();
        await h.liveFrame();
        expect((effectPoints(h), maskPoints(h)), (at, at));
        expect(h.state.liveTraces, isEmpty);
        h.notifier.liveCancel();
        await h.quiet(what: '放弃');
      });
    }

    test('笔比备料快：每备好一块，真实结果都往前走一次；笔停住之后自己追到最后一个点', () async {
      LiveSession.debugTipAlign = 8;
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final eff = h.notifier.debugLiveSession!;
      bool out() => h.notifier.debugLiveWaiting.effect;
      var n = await walkOut(h, s, out, (_) {});
      for (var block = 0; block < 3; block++) {
        expect(out(), isTrue, reason: '第 $block 块之前还在等');
        final real = effectPoints(h);
        n = math.min(n + 17, 60);
        feedTo(h, s, n);
        await pumpFrame();
        release(eff);
        await pumpUntil(() => effectPoints(h) > real, '第 $block 块之后真实结果往前走');
        joined(h, effectPoints(h), n, waits: out(), where: '第 $block 块');
        // 下一块从这一帧起按现在的笔尖备，之后的点又走到它外面
        await pumpFrame();
      }
      feedTo(h, s, 60);
      await pumpFrame();
      openGates();
      await pumpUntil(() => h.notifier.debugLiveSettled, '笔停着');
      expect(effectPoints(h), 60);
      expect(h.state.liveTraces, isEmpty);
      await h.expectLiveShows(o.p.apply(on, s), '追到最后一个点');
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });

    for (final fit in [false, true]) {
      test('等着时松手：照常晋升，画面上的点不变少，提交后执行的节点和没有等过的一笔一样多（fit=$fit）', () async {
        final ran = <Map<Object, int>>[];
        var at = 0;
        for (final waits in [true, false]) {
          final o = await open(fit: fit);
          final h = o.h, s = across(o.zoom, fit: fit);
          await firstReal(h, s);
          if (waits) {
            at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
          } else {
            openGates();
            feedTo(h, s, at);
            await h.liveFrame();
          }
          final real = effectPoints(h);
          final promote = Completer<void>();
          ViewportRenderNotifier.debugBeforePromote = () => promote.future;
          addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
          var before = Map.of(h.notifier.debugExecutor!.debugNodeRuns);
          final fin = strokeCommitted(strokePrefix(s, at));
          final committed = o.p.apply(on, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          for (var i = 0; i < 3; i++) {
            await pumpFrame();
            joined(h, real, at, waits: waits, where: '松手之后、换上之前');
            await h.expectLiveShows(o.p.apply(on, strokePrefix(s, real)), '结果留着');
          }
          // 剩下的那一段由会话在晋升里算：从晋升出来的换上（笔迹收掉）的那一次更新起数
          var adopted = !waits;
          final sub = h.container.listen(viewportRenderProvider, (_, st) {
            if (adopted || st.liveTraces.isNotEmpty) return;
            adopted = true;
            before = Map.of(h.notifier.debugExecutor!.debugNodeRuns);
          });
          addTearDown(sub.close);
          openGates();
          promote.complete();
          await h.quiet(what: '提交');
          expect(adopted, isTrue);
          expect(h.state.liveTraces, isEmpty);
          await h.expectShowsCurrent('提交之后（fit=$fit，waits=$waits）');
          ran.add({for (final e in h.notifier.debugExecutor!.debugNodeRuns.entries) e.key: e.value - (before[e.key] ?? 0)});
          await h.dispose();
        }
        expect(ran.first, ran.last);
        // 1:1 时基层不在缓存里（[open] 清过），两遍都把它画一次
        if (fit) expect(ran.first.values, everyElement(0));
      });
    }

    /// 换一张照片（这个夹具里源图和文档没有变：重新挂基层、调色改一点，由这里代劳）；换完画面 ≡ [now]
    Future<void> switchPhoto(ViewportHarness h, EditDocument now) async {
      await h.container.read(activeFilePathProvider.notifier).set('b.jpg');
      await pumpFrame();
      expect(h.state.liveTraces, isEmpty, reason: '换照片：上一张的笔迹马上撤掉');
      expect(h.state.liveTiles, isEmpty, reason: '换照片：上一张的结果马上撤掉');
      h.notifier
        ..detachBase()
        ..attachBase();
      h.setDoc(now.copyWith(develop: now.develop.copyWith(exposure: now.develop.exposure + 0.05)));
    }

    for (final how in ['放弃', '撤销', '换照片', '平移', '缩小']) {
      test('等着时$how：没有留下的笔迹、泄漏的图，画面 ≡ 当前文档', () async {
        final o = await open();
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
        var base = on;
        final was = h.notifier.debugLiveSession;
        switch (how) {
          case '放弃':
            h.notifier.liveCancel();
            expect(h.state.liveTraces, isEmpty);
          case '撤销':
            // 撤掉同一个组件里的上一笔
            base = on.updateLocal(
              _local,
              (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).removeStroke(c.strokes.last.id)),
            );
            h.setDoc(base);
          case '换照片':
            await switchPhoto(h, on);
          case '平移':
            h.view(o.zoom, const Offset(0.62, 0.55));
          case _:
            h.view(1);
        }
        openGates();
        if (how != '放弃' && how != '换照片') {
          await pumpUntil(
            () => !identical(h.notifier.debugLiveSession, was) && h.notifier.debugLiveSettled && h.state.liveTraces.isEmpty,
            how,
          );
          await h.expectLiveShows(o.p.apply(base, strokePrefix(s, at)), how);
          h.notifier.liveCancel();
        }
        await h.quiet(what: '收尾');
        await h.expectShowsCurrent(how);
      });
    }

    for (final shown in [false, true]) {
      test('提示后面接着笔迹时松手（效果是中性的，「显示蒙版」${shown ? '开着：笔迹留到换上' : '关着：提示和笔迹一起收'}）', () async {
        final neutral = ParamsEffect(LocalParamValues(const {}));
        final o = await open(
          mask: true,
          shown: shown,
          document: doc.updateLocal(_local, (l) => l.copyWith(effect: neutral)),
        );
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s, neutral: true);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.mask, (_) {});
        final red = maskPoints(h);
        joined(h, red, at, waits: true);
        final after = <({List<LiveTrace> traces, NodeId? mask})>[];
        final sub = h.container.listen(
          viewportRenderProvider,
          (_, st) => after.add((traces: st.liveTraces, mask: st.maskLocal)),
        );
        addTearDown(sub.close);
        final fin = strokeCommitted(strokePrefix(s, at));
        h.notifier.liveCommit(fin);
        h.setDoc(o.p.apply(on, fin));
        await pumpFrame();
        expect(after, isNotEmpty);
        if (shown) {
          joined(h, red, at, waits: true, where: '松手之后、换上之前');
        } else {
          expect([for (final a in after) (a.traces.length, a.mask)], everyElement((0, null)));
        }
        openGates();
        await h.quiet(what: '提交');
        if (!shown) expect([for (final a in after) (a.traces.length, a.mask)], everyElement((0, null)));
        expect(h.state.liveTraces, isEmpty);
        await h.expectShowsCurrent('提交之后');
      });
    }

    test('效果的更新还没回来时松手：这一帧不再更新提示的会话，两个都照常晋升', () async {
      final o = await open(mask: true);
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.remove(h.notifier.debugLiveSession!)!.complete();
      final mask = h.notifier.debugLiveMaskSession!;
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.mask, (_) {});
      final hold = Completer<void>();
      var held = 0;
      LiveSession.debugBeforeRender = () {
        held++;
        return hold.future;
      };
      addTearDown(() => LiveSession.debugBeforeRender = null);
      final n = math.min(at + 2, 60);
      feedTo(h, s, n);
      await pumpUntil(() => held == 1, '停在效果的更新里');
      release(mask);
      for (var i = 0; i < 5; i++) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final updates = h.notifier.debugLiveWork['mask']![0];
      final fin = strokeCommitted(strokePrefix(s, n));
      h.notifier.liveCommit(fin);
      final committed = o.p.apply(on, fin);
      h.setDoc(committed);
      LiveSession.debugBeforeRender = null;
      hold.complete();
      openGates();
      await h.quiet(what: '提交');
      expect(h.notifier.debugLiveWork['mask']![0], updates);
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('提交之后');
      await h.expectMaskShows(committed, _local, '提交之后的提示');
    });

    test('每一次状态更新：笔迹从结果的最后一个点画起，画到的点只增不减', () async {
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final eff = h.notifier.debugLiveSession!;
      var drawn = effectPoints(h), tails = 0, dropped = 0, had = false;
      final wrong = <String>[];
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final real = effectPoints(h), t = st.liveTraces.firstOrNull;
        if (t != null) {
          tails++;
          if (t.from != real - 1) wrong.add('从 ${t.from} 画起，结果到 $real');
        } else if (had) {
          dropped++;
        }
        had = t != null;
        final to = t?.points.length ?? real;
        if (to < drawn) wrong.add('从 $drawn 个点退回 $to');
        drawn = to;
      });
      addTearDown(sub.close);
      for (var n = 4; n <= 60; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 1));
        if (n % 7 == 0) release(eff);
      }
      openGates();
      await pumpUntil(() => h.notifier.debugLiveSettled, '画完');
      expect(wrong, isEmpty);
      expect(drawn, 60);
      expect(h.state.liveTraces, isEmpty);
      expect(tails, greaterThan(5));
      expect(dropped, greaterThan(0));
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });

    test('备下一块出一次错：由更新自己备，照常出真实结果', () async {
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.clear();
      var failures = 0;
      LiveSession.debugBeforePrepareNext = (_) async {
        if (failures++ == 0) throw StateError('测试：备下一块出错');
      };
      for (var n = 4; n <= 60; n++) {
        feedTo(h, s, n);
        await pumpFrame();
      }
      await pumpUntil(() => h.notifier.debugLiveSettled, '画完');
      expect(failures, greaterThan(1), reason: '出过错之后还照常备');
      expect((effectPoints(h), h.notifier.debugTraceFrames), (60, 1), reason: '只有落笔那一帧是整笔的笔迹');
      await h.expectLiveShows(o.p.apply(on, s), '画完');
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });

    test('备下一块一直出错：退回整笔的笔迹，松手照常提交，没有泄漏', () async {
      final warm = await open();
      warm.h.notifier.liveCancel();
      await warm.h.quiet(what: '预热');
      await warm.h.dispose();
      final live = LiveImages();
      addTearDown(live.stop);
      final sessions0 = DocRenderExecutor.debugLiveSessions;
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      gates.clear();
      LiveSession.debugBeforePrepareNext = (_) => throw StateError('测试：备下一块出错');
      LiveSession.debugWhileDrawing = (_) => throw StateError('测试：现备也出错');
      addTearDown(() => LiveSession.debugWhileDrawing = null);
      for (var n = 4; n <= 40; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      final t = h.state.liveTraces.single;
      expect((t.from, t.points.length), (0, 40));
      expect(DocRenderExecutor.debugLiveSessions, sessions0, reason: '出错的会话放掉了');
      LiveSession.debugWhileDrawing = null;
      final fin = strokeCommitted(strokePrefix(s, 40));
      h.notifier.liveCommit(fin);
      h.setDoc(o.p.apply(on, fin));
      await h.quiet(what: '提交');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('提交之后');
      final cache = h.container.read(renderCacheProvider);
      await h.dispose();
      cache.clear();
      await live.settle();
      expect(live.count, 0, reason: live.describe());
    });

    for (final how in ['松手', '放弃', '换照片']) {
      test('块到了、更新还没回来时$how：画面 ≡ 当前文档，没有还在画的块', () async {
        final o = await open();
        final h = o.h, s = across(o.zoom);
        await firstReal(h, s);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
        final hold = Completer<void>();
        var held = 0;
        LiveSession.debugBeforeRender = () {
          held++;
          return hold.future;
        };
        addTearDown(() => LiveSession.debugBeforeRender = null);
        openGates();
        await pumpUntil(() => held == 1, '停在更新里');
        switch (how) {
          case '松手':
            final fin = strokeCommitted(strokePrefix(s, at));
            h.notifier.liveCommit(fin);
            h.setDoc(o.p.apply(on, fin));
          case '放弃':
            h.notifier.liveCancel();
          case _:
            await switchPhoto(h, on);
        }
        LiveSession.debugBeforeRender = null;
        hold.complete();
        await h.quiet(what: how);
        expect(LiveSession.debugDrawingBlocks(h.notifier.debugExecutor!), 0);
        expect(h.state.liveTraces, isEmpty);
        expect(h.state.liveTiles, isEmpty);
        await h.expectShowsCurrent(how);
      });
    }

    test('整块的在手上的一笔：结果晚到几帧也不出笔迹', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: '备好');
      expect(h.notifier.debugLiveReady, isTrue);
      final p = h.notifier.liveStart(intent);
      final s = across(zoom);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 3));
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      for (var n = 1; n <= 60; n++) {
        feedTo(h, s, n);
        await pumpFrame();
        expect(h.state.liveTraces, isEmpty, reason: '第 $n 个点');
      }
      await h.liveFrame();
      expect(h.notifier.debugLiveLateFrames, greaterThan(0), reason: '有晚到的结果，这里才说明问题');
      expect((h.notifier.debugTraceFrames, h.notifier.debugTailFrames), (0, 0));
      await h.expectLiveShows(p.apply(doc, s), '画完');
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });

    test('等着时视口动了一点、会话没有换：笔迹还是只接在结果后面，不回到整笔', () async {
      final o = await open();
      final h = o.h, s = across(o.zoom);
      await firstReal(h, s);
      final session = h.notifier.debugLiveSession;
      final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
      final real = effectPoints(h);
      h.view(o.zoom * 1.0005);
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < 600) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        joined(h, real, at, waits: true, where: '视口动了一点');
      }
      expect(identical(h.notifier.debugLiveSession, session), isTrue);
      openGates();
      await h.liveFrame();
      expect(h.state.liveTraces, isEmpty);
      await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at)), '块到了');
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });

    test('擦除、压力控制大小的一笔：笔迹从对的点画起，带着擦除和逐点的宽度', () async {
      for (final erase in [true, false]) {
        final o = await open();
        final h = o.h, s = across(o.zoom, mode: erase ? StrokeMode.erase : StrokeMode.paint, pen: !erase);
        await firstReal(h, s);
        final at = await walkOut(h, s, () => h.notifier.debugLiveWaiting.effect, (_) {});
        joined(h, effectPoints(h), at, waits: true);
        final t = h.state.liveTraces.single;
        expect(t.erase, erase);
        expect(t.scale?.length, erase ? null : at);
        openGates();
        await h.liveFrame();
        await h.expectLiveShows(o.p.apply(on, strokePrefix(s, at)), '块到了（erase=$erase）');
        h.notifier.liveCancel();
        await h.quiet(what: '放弃');
        await h.dispose();
      }
    });
  });

  test('⑭ 落笔时空闲的备料不取消：停在检查点上，松手之后接着；画笔工具指着时备好的那一块留着', () async {
    addTearDown(() => DocRenderExecutor.debugStepDelay = null);
    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final cache = h.container.read(renderCacheProvider);
      cache.clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      // 把渲染拖长：落笔时备料还在做
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      final cancels = h.notifier.debugSelCancels;
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      expect(await _until(() => h.notifier.debugSelBusy > 0), isTrue);
      final p = h.notifier.liveStart(intent);
      final s1 = walk(41, fit ? 1.6 : zoom, id: 's_hold');
      await paint(h, s1, const [1, 12, 30, 60], p, on: doc, where: '⑭ 备料停着（fit=$fit）');
      expect(h.notifier.debugSelBusy, greaterThan(0), reason: '涂抹期间备料停着，没有结束（fit=$fit）');
      expect(h.notifier.debugSelCancels, cancels, reason: '落笔不取消备料（fit=$fit）');
      DocRenderExecutor.debugStepDelay = null;
      final f1 = strokeCommitted(s1);
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      h.setDoc(d1);
      await h.quiet(what: '提交');
      expect(h.notifier.debugSelCancels, cancels, reason: '提交只改了文档：备料做完、按新的文档补，不作废（fit=$fit）');
      expect(h.notifier.debugSelBusy, 0);
      expect(h.notifier.debugLiveReady, isTrue, reason: '备料做完、会话又备好了（fit=$fit）');
      expect(cache.debugHeldCoverage, isNotEmpty, reason: '画笔工具指着：备好的那一块留着（fit=$fit）');
      await h.expectShowsCurrent('⑭ 提交之后（fit=$fit）');
      // 画笔工具收起来：不再留
      h.notifier.liveArm(null);
      await h.quiet(what: '收起画笔');
      expect(cache.debugHeldCoverage, isEmpty, reason: 'fit=$fit');
      // 画笔工具指着、再取消选中（切到别的工具）：同样撤掉
      h.notifier.liveArm(intent);
      await h.quiet(what: '又指着');
      expect(cache.debugHeldCoverage, isNotEmpty, reason: 'fit=$fit');
      h.container.read(selectedLocalIdProvider.notifier).set(null);
      await h.quiet(what: '取消选中');
      expect(cache.debugHeldCoverage, isEmpty, reason: '取消选中之后不再留（fit=$fit）');
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final fit in [false, true]) {
    test('⑭ 补：没备好就松手的一笔：下一笔要的覆盖率马上备，不等画面换成提交后的（fit=$fit）', () async {
      final gate = Completer<void>();
      addTearDown(() {
        LiveSession.debugBeforePrepare = null;
        DocRenderExecutor.debugStepDelay = null;
      });
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveReady, isFalse);
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(43, fit ? 1.6 : zoom, id: 's_quick');
      await paint(h, s, const [1, 12, 30], p, trace: true);
      // 涂抹中来叫的不开始，也没有别的事会替它再叫
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      expect(h.notifier.debugSelBusy, 0);
      // 把渲染拖长：备料开始的时候画面还是落笔前的
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      final f = strokeCommitted(strokePrefix(s, 30));
      final d1 = p.apply(doc, f);
      h.notifier.liveCommit(f);
      h.setDoc(d1);
      expect(await _until(() => h.notifier.debugSelBusy > 0), isTrue);
      expect(identical(h.state.shownDoc, d1), isFalse, reason: '等到画面换成提交后的才开始备');
      gate.complete();
      DocRenderExecutor.debugStepDelay = null;
      await h.quiet(what: '提交');
      expect(h.notifier.debugLiveReady, isTrue);
      await h.expectShowsCurrent('⑭ 补：提交之后（fit=$fit）');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('⑭ 补：选中的覆盖率还在备时画笔工具指过来（只差留不留、蒙版那一层）：不作废，笔画不多画一遍；选中的项变了照旧作废', () async {
    ViewportRenderNotifier.debugRecordSelEvents = true;
    addTearDown(() {
      ViewportRenderNotifier.debugRecordSelEvents = false;
      debugPassTrace = null;
    });
    int count(List<String> events, String what) => events.where((e) => e == what).length;
    for (final fit in [false, true]) {
      // 选中，然后 [then]：[atRaster] 时等选中之后第一次笔画光栅化刚做完（结果还没有存进缓存）再调，否则紧接着调。
      // 返回从选中起每一次笔画光栅化的「笔画数 宽×高」（排过序）和备料的事件
      Future<({ViewportHarness h, List<String> rasters, List<String> events})> run(
        bool atRaster,
        void Function(ViewportHarness h) then, {
        bool maskShown = true,
      }) async {
        final h = await harness();
        h.setDoc(doc);
        h.view(fit ? 1.0 : zoomFor(h, doc, 0));
        // 适应窗口时带着蒙版提示：蒙版那一层的覆盖率也要备
        if (fit && maskShown) h.notifier.showMask(_local);
        await h.quiet(what: '打开');
        h.container.read(renderCacheProvider).clear();
        final rasters = <String>[];
        var called = false;
        debugPassTrace = (what, t0, t1, width, height) {
          if (!what.startsWith('strokes=')) return;
          rasters.add('${what.split(' ').first} $width×$height');
          if (atRaster && !called) {
            called = true;
            then(h);
          }
        };
        h.container.read(selectedLocalIdProvider.notifier).set(_local);
        if (!atRaster) then(h);
        await h.quiet(what: '备料');
        debugPassTrace = null;
        expect(called, atRaster, reason: '选中之后没有光栅化过（fit=$fit）');
        return (h: h, rasters: rasters..sort(), events: [for (final e in h.notifier.debugSelEvents) e.$1]);
      }

      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: fit ? const LiveMaskTarget(_local) : null);
      // 对照：选中之后紧接着指过来（备料还没有动手）
      final ref = await run(false, (h) => h.notifier.liveArm(intent));
      await ref.h.dispose();
      final got = await run(true, (h) => h.notifier.liveArm(intent));
      final h = got.h;
      expect(count(got.events, 'cancel'), 0, reason: '进行中的备料被作废了（fit=$fit）：${got.events}');
      expect(
        count(got.events, 'done'),
        count(got.events, 'start'),
        reason: '进行中的备料没有做完就放下了（fit=$fit）：${got.events}',
      );
      expect(got.rasters, ref.rasters, reason: '覆盖率多画了（fit=$fit）');
      expect(
        h.container.read(renderCacheProvider).debugHeldCoverage,
        isNotEmpty,
        reason: '画笔工具指着：备好的那一块留着（fit=$fit）',
      );
      expect(h.notifier.debugLiveReady, isTrue, reason: '备料做完、会话备好了（fit=$fit）');
      // 备好的内容是对的：接着画一笔
      final p = h.notifier.liveStart(intent);
      final s = walk(57, fit ? 1.6 : zoomFor(h, doc, 0), id: 's_after');
      await paint(h, s, const [1, 12, 30, 60], p, on: doc, where: '⑭ 补（fit=$fit）');
      final f = strokeCommitted(s);
      final d1 = p.apply(doc, f);
      h.notifier.liveCommit(f);
      h.setDoc(d1);
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('⑭ 补 提交之后（fit=$fit）');
      if (fit) await h.expectMaskShows(d1, _local, '⑭ 补 提交之后（fit=$fit）：蒙版提示');
      await h.dispose();

      // 蒙版提示与画笔工具同时到（整图的蒙版提示和补的那一次备料读同一块覆盖率）：不各画一遍
      if (fit) {
        final both = await run(true, maskShown: false, (h) {
          h.notifier.showMask(_local);
          h.notifier.liveArm(intent);
        });
        final drawn = [for (final r in both.rasters) if (!r.startsWith('strokes=0 ')) r];
        expect(drawn.toSet().length, drawn.length, reason: '同一块覆盖率画了两遍：${both.rasters}');
        expect(count(both.events, 'done'), count(both.events, 'start'), reason: '${both.events}');
        // 补的那一次等整图的蒙版提示画完才查蒙版那一层
        expect(
          both.events.indexOf('mb1'),
          inInclusiveRange(0, both.events.lastIndexOf('done') - 1),
          reason: '${both.events}',
        );
        expect(both.h.notifier.debugLiveReady, isTrue);
        await both.h.expectMaskShows(doc, _local, '⑭ 补 蒙版提示与画笔工具同时到');
        await both.h.dispose();
      }

      // 差在别处（取消选中）：照旧作废，什么都不留
      final gone = await run(true, (h) => h.container.read(selectedLocalIdProvider.notifier).set(null));
      expect(
        count(gone.events, 'done'),
        lessThan(count(gone.events, 'start')),
        reason: '取消选中之后那一次备料还算做完了（fit=$fit）：${gone.events}',
      );
      expect(gone.h.container.read(renderCacheProvider).debugHeldCoverage, isEmpty, reason: 'fit=$fit');
      await gone.h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('⑮ 笔迹兜底：没备好时显示笔迹、真实结果出来的那一次更新里撤掉，之后每帧 ≡ 冷渲染；松手后 ≡ 提交后的文档', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    var gate = Completer<void>();
    for (final fit in [false, true]) {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final cache = h.container.read(renderCacheProvider);
      cache.clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveReady, isFalse, reason: '已提交的覆盖率不在缓存里（fit=$fit）');
      // 把渲染拖长：备的东西在前几帧之内做不完
      gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(51, fit ? 1.6 : zoom, id: 's_trace');
      // 每一次状态更新：要么有笔迹、要么有真实结果（第一次有了反馈之后不能两样都没有）；换成真实结果之后不再回到
      // 整笔的笔迹：两样同时在时笔迹只接在结果后面，真实结果也不撤掉
      var sawTrace = false, sawReal = false, bothAfterReal = 0, traceAfterReal = 0, neither = 0;
      var stroking = true;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final real = (st.liveTiles.isNotEmpty || st.liveBase != null) && h.notifier.debugLiveShownPoints > 0;
        final trace = st.liveTraces.isNotEmpty;
        if (stroking && (sawTrace || sawReal) && !trace && !real) neither++;
        if (sawReal && trace && !real) traceAfterReal++;
        if (real && trace && st.liveTraces.single.from != h.notifier.debugLiveShownPoints - 1) bothAfterReal++;
        if (trace) sawTrace = true;
        if (real) sawReal = true;
      });
      addTearDown(sub.close);
      await paint(h, s, const [1, 4, 8], p, trace: true);
      expect(h.state.liveTraces, hasLength(1), reason: '没备好：画面上是笔迹（fit=$fit）');
      expect(h.notifier.debugLiveShownPoints, 0, reason: '还没有真实结果（fit=$fit）');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s, 8).points.length);
      gate.complete();
      await h.notifier.debugLiveSession!.debugPrepared;
      // 备好之后：到目前为止的整笔是真实结果，笔迹撤掉；之后每帧 ≡ 冷渲染
      await paint(h, s, const [12, 30, 60], p, on: doc, where: '⑮ 备好之后（fit=$fit）', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'fit=$fit');
      expect(sawTrace && sawReal, isTrue);
      expect(bothAfterReal, 0, reason: '笔迹没有接在真实结果的最后一个点上（fit=$fit）');
      expect(traceAfterReal, 0, reason: '换成真实结果之后真实结果被撤掉、只剩笔迹（fit=$fit）');
      expect(neither, 0, reason: '涂抹中有 $neither 次状态更新既没有笔迹也没有真实结果（fit=$fit）');
      stroking = false;
      final f = strokeCommitted(s);
      final d1 = p.apply(doc, f);
      h.notifier.liveCommit(f);
      h.setDoc(d1);
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('⑮ 提交之后（fit=$fit）');
      expect(h.state.liveTraces, isEmpty);
      sub.close();
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('⑯ 松手时还没有真实结果：照常提交，笔迹留到画面上的文档包含这一笔；放弃、撤销之后马上撤掉', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    var gate = Completer<void>();
    for (final fit in [false, true]) {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final cache = h.container.read(renderCacheProvider);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      Future<void> unready() async {
        cache.clear();
        h.notifier.liveArm(null);
        await h.quiet(what: '收起');
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      }

      // 松手时没备好：笔迹留着，画面上的文档有了这一笔才撤，≡ 提交后的冷渲染
      await unready();
      var p = h.notifier.liveStart(intent);
      final s1 = walk(52, fit ? 1.6 : zoom, id: 's_kept');
      await paint(h, s1, const [1, 6, 14], p, trace: true);
      expect(h.state.liveTraces, hasLength(1));
      final f1 = strokeCommitted(strokePrefix(s1, 14));
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      expect(h.state.liveTraces, hasLength(1), reason: '松手时没有真实结果：笔迹留着（fit=$fit）');
      h.setDoc(d1);
      gate.complete();
      await h.quiet(what: '提交');
      expect(h.state.liveTraces, isEmpty, reason: '画面上的文档包含了这一笔：撤掉（fit=$fit）');
      await h.expectShowsCurrent('⑯ 提交之后（fit=$fit）');

      // 放弃：马上撤掉
      await unready();
      p = h.notifier.liveStart(intent);
      await paint(h, walk(53, fit ? 1.6 : zoom, id: 's_gone'), const [1, 6], p, trace: true);
      expect(h.state.liveTraces, hasLength(1));
      h.notifier.liveCancel();
      expect(h.state.liveTraces, isEmpty, reason: '放弃：马上撤掉（fit=$fit）');
      gate.complete();
      await h.quiet(what: '放弃');

      // 松手时没备好、马上撤销：笔迹不留
      await unready();
      p = h.notifier.liveStart(intent);
      final s3 = walk(54, fit ? 1.6 : zoom, id: 's_undo');
      await paint(h, s3, const [1, 6], p, trace: true);
      final f3 = strokeCommitted(strokePrefix(s3, 6));
      h.notifier.liveCommit(f3);
      h.setDoc(p.apply(d1, f3));
      await h.liveFrame();
      h.setDoc(d1);
      gate.complete();
      await h.quiet(what: '撤销');
      expect(h.state.liveTraces, isEmpty, reason: '撤销之后没有残留（fit=$fit）');
      await h.expectShowsCurrent('⑯ 撤销之后（fit=$fit）');
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('⑯ 补：压力控制大小的一笔，笔迹带着逐点的宽度（这一笔自己的映射和点里的压力）；别的笔画处处一样宽', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    LiveSession.debugWaitForCoverage = false;
    final h = await harness();
    h.setDoc(doc);
    h.view(1.0);
    await h.quiet(what: '打开');
    final cache = h.container.read(renderCacheProvider);
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    var gate = Completer<void>();
    Future<void> unready() async {
      cache.clear();
      h.notifier.liveArm(null);
      await h.quiet(what: '收起');
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
    }

    const map = PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: 0.2, minFlow: 0.1);
    final base = walk(53, 1.6, id: 's_pen');
    final n = base.points.length;
    final pressed = base.copyWith(
      pressure: map,
      points: StrokePoints.fromVecs([...base.points.points], pressure01: [for (var i = 0; i < n; i++) i / (n - 1)]),
    );
    for (final s in [pressed, pressed.copyWith(pressure: const PressureMapping(flow: true, minFlow: 0.1)), base]) {
      await unready();
      final p = h.notifier.liveStart(intent);
      await paint(h, s, const [1, 6, 14], p, trace: true);
      final t = h.state.liveTraces.single;
      expect(t.points.length, 14);
      if (s.pressure.size) {
        expect(t.scale, isNotNull, reason: '压力控制大小');
        expect(t.scale!.length, 14);
        for (var i = 0; i < 14; i++) {
          expect(t.scale![i], map.sizeScale(s.points.pressureAt(i)), reason: '第 $i 个点的宽度倍率');
        }
        expect(t.scale!.first, 0.2);
        expect(t.scale![13], greaterThan(t.scale![1]));
      } else {
        expect(t.scale, isNull, reason: '不控制大小的笔画处处一样宽');
      }
      h.notifier.liveCancel();
      gate.complete();
      await h.quiet(what: '放弃');
      expect(h.state.liveTraces, isEmpty);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('⑰ 上一笔还在晋升时落笔（这一笔还没有会话）：每帧都有这一笔的笔迹；晋升完了换成真实结果 ≡ 冷渲染；松手时还没有会话：笔迹留到文档包含这一笔', () async {
    addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
    // 晋升拦着时 liveFrame 会一直等它：只交点、走一帧
    Future<void> traceOnly(ViewportHarness h, Stroke s, List<int> frames) async {
      final k = _display.width / _w;
      for (final n in frames) {
        final part = strokePrefix(s, n);
        h.notifier.liveUpdate(
          part,
          display: [for (var i = 0; i < part.points.length; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
          displayWidth: 2 * part.radius * k,
        );
        await pumpFrame();
      }
    }

    for (final fit in [false, true]) {
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');

      // 第一笔：真实结果（核对每一帧的老办法），晋升拦住
      var gate = Completer<void>();
      ViewportRenderNotifier.debugBeforePromote = () => gate.future;
      var p = h.notifier.liveStart(intent);
      final s1 = walk(61, fit ? 1.6 : zoom, id: 's_p1');
      await paint(h, s1, const [4, 12], p);
      final f1 = strokeCommitted(strokePrefix(s1, 12));
      final d1 = p.apply(doc, f1);
      h.notifier.liveCommit(f1);
      h.setDoc(d1);

      // 第二笔落在晋升当中：没有会话，笔迹照样每帧跟着点走
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s2 = walk(62, fit ? 1.6 : zoom, center: const Offset(0.4, 0.6), id: 's_p2');
      final t0 = h.notifier.debugTraceFrames;
      await traceOnly(h, s2, const [1, 5, 9]);
      expect(h.state.liveTraces, hasLength(1), reason: '没有会话的这一笔也有笔迹（fit=$fit）');
      expect(h.notifier.debugTraceFrames - t0, 3, reason: '每一帧都更新笔迹（fit=$fit）');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s2, 9).points.length);
      gate.complete();
      // 涂抹中静止不下来（实时那一档开着）：下面的 liveFrame 等晋升完、会话把交上去的点算完
      // 晋升完了：这一笔开出会话，到目前为止的整笔换成真实结果，笔迹撤掉
      await paint(h, s2, const [20, 40], p, on: d1, where: '⑰ 晋升之后（fit=$fit）', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'fit=$fit');
      final f2 = strokeCommitted(s2);
      final d2 = p.apply(d1, f2);
      h.notifier.liveCommit(f2);
      h.setDoc(d2);
      await h.quiet(what: '第二笔提交');
      await h.expectShowsCurrent('⑰ 第二笔提交之后（fit=$fit）');

      // 第四笔：第三笔晋升拦住，第四笔在晋升当中落下、也在晋升当中松手——没有会话：笔迹留着，文档包含它才撤
      gate = Completer<void>();
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s3 = walk(63, fit ? 1.6 : zoom, id: 's_p3');
      await paint(h, s3, const [6], p);
      final f3 = strokeCommitted(strokePrefix(s3, 6));
      final d3 = p.apply(d2, f3);
      h.notifier.liveCommit(f3);
      h.setDoc(d3);
      p = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final s4 = walk(64, fit ? 1.6 : zoom, center: const Offset(0.6, 0.4), id: 's_p4');
      await traceOnly(h, s4, const [1, 8]);
      final f4 = strokeCommitted(strokePrefix(s4, 8));
      final d4 = p.apply(d3, f4);
      h.notifier.liveCommit(f4);
      expect(h.state.liveTraces, hasLength(1), reason: '松手时没有会话：笔迹留着（fit=$fit）');
      h.setDoc(d4);
      gate.complete();
      await h.quiet(what: '第四笔提交');
      expect(h.state.liveTraces, isEmpty, reason: '画面上的文档包含了这一笔：撤掉（fit=$fit）');
      await h.expectShowsCurrent('⑰ 第四笔提交之后（fit=$fit）');
      ViewportRenderNotifier.debugBeforePromote = null;
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('⑱ 涂抹中全尺寸的像素才挂上：会话按有像素重开；之后每帧 ≡ 冷渲染，松手照常晋升', () async {
    // RAW 的样子：界面上拿着的是金字塔的第 1 层，全尺寸的像素后来才挂上去（从解码缓存取回来的图）。文档要重采样：
    // 基层读的规范层比那张图细，内容取决于有没有像素
    final px = SourcePixels.copyOf(await pixelsOf(image), _w, _h);
    final level = await pyramidLevelFromPixels(await loadShaderRegistry(), px, 1);
    SourcePixels.attach(level, null);
    final h = await ViewportHarness.create(
      image: level,
      display: _display,
      idleEdge: 260,
      draggingEdge: 70,
      fullSource: false,
    );
    addTearDown(() async {
      await h.dispose();
      SourcePixels.attach(level, null);
      level.dispose();
      px.release();
    });
    final d0 = sampleDocs(_w, _h)['crop']!.copyWith(develop: doc.develop, locals: doc.locals);
    h.setDoc(d0);
    h.view(1);
    await h.quiet(what: '打开');
    expect(h.state.tiles, isEmpty);
    final baseLod = h.notifier.baseLodFor(d0, dragging: false);
    final without = await h.coldWhole(d0, baseLod);
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: '备会话');
    final p = h.notifier.liveStart(intent);
    final s = walk(71, 1.6);
    await paint(h, s, const [3, 12, 25], p, on: d0, where: '⑱ 像素到之前');
    final first = h.notifier.debugLiveSession;
    expect(first, isNotNull);

    // 像素到了：挂在同一张图上（源图身份不变，图的句柄不变）
    SourcePixels.attach(level, px);
    h.setFullSource(true);
    expect(ViewportHarness.samePixels(without, await h.coldWhole(d0, baseLod)), isFalse, reason: '有没有像素，这份文档的基层像素不同');
    final unpromoted = LiveSession.debugUnpromoted;
    await paint(h, s, const [40, 60], p, on: d0, where: '⑱ 像素到之后');
    expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: '像素到了：原来的会话是按没有像素开的，要重开');
    final fin = strokeCommitted(s);
    final committed = p.apply(d0, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: '提交');
    expect(LiveSession.debugUnpromoted, unpromoted, reason: '重开的会话是按有像素开的：照常晋升');
    await h.expectShowsCurrent('⑱ 提交后');
  });

  for (final fit in [true, false]) {
    test('⑲ 松手到晋升换进画面之间，画面上一直是这一笔的最后一帧，蒙版提示同样（fit=$fit）', () async {
      addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.notifier.showMask(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p1 = h.notifier.liveStart(intent);
      final s1 = walk(18, fit ? 1.6 : zoom, id: 's_one');
      await paint(h, s1, const [1, 20, 60], p1);
      final f1 = strokeCommitted(s1);
      final d1 = p1.apply(doc, f1);

      Future<void> showsStroke(String where) async {
        await h.expectLiveShows(d1, '⑲ $where（fit=$fit）');
        await h.expectMaskShows(d1, _local, '⑲ $where（fit=$fit）：蒙版提示');
      }

      await showsStroke('松手之前');
      // 晋升停在开头：看松手之后、换进画面之前的这一段（真实的长短 = 晋升里真的等待，Skia 上是另存的读回）
      final gate = Completer<void>();
      ViewportRenderNotifier.debugBeforePromote = () => gate.future;
      h.notifier.liveCommit(f1);
      // 提交进文档：文档的监听跟着来
      h.setDoc(d1);
      await pumpFrame();
      await showsStroke('提交进文档之后、晋升之中');
      // 下一笔落下（还没有点）
      h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)));
      await pumpFrame();
      await showsStroke('下一笔落下之后、上一笔还在晋升');
      // 下一笔被放弃（第二根手指）
      h.notifier.liveCancel();
      await pumpFrame();
      await showsStroke('下一笔被放弃之后、上一笔还在晋升');
      gate.complete();
      ViewportRenderNotifier.debugBeforePromote = null;
      await h.quiet(what: '晋升完');
      await h.expectShowsCurrent('⑲ 晋升完（fit=$fit）');
      await showsStroke('晋升完');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  /// 像 overlay 那样交一次（带显示坐标），不走帧
  void feed(ViewportHarness h, Stroke part) {
    final k = _display.width / _w;
    h.notifier.liveUpdate(
      part,
      display: [for (var i = 0; i < part.points.length; i++) Offset(part.points[i].x * k, part.points[i].y * k)],
      displayWidth: 2 * part.radius * k,
    );
  }

  for (final fit in [false, true]) {
    test('⑳ 第一帧之前就松手、会话没有备好：留着笔迹，照常提交，不在晋升里现备（fit=$fit）', () async {
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveArmed, isTrue);
      expect(h.notifier.debugLiveReady, isFalse, reason: '检查点、已提交的覆盖率都不在缓存里：没备好');
      // 现备的那些拖长（手机 N = 500 时是几百毫秒）：走晋升的话，这期间画面上什么都没有
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 20));
      final promoted = h.notifier.debugLastPromotionMs;
      final p = h.notifier.liveStart(intent);
      final part = strokePrefix(walk(72, fit ? 1.6 : zoom, id: 's_tap'), 2);
      feed(h, part);
      // 还没有走过一帧就松手
      final fin = strokeCommitted(part);
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, hasLength(1), reason: '松手那一刻起画面上就有这一笔的笔迹');
      h.setDoc(d1);
      // 到画面上的文档包含这一笔为止，每一帧都有它的反馈
      final sw = Stopwatch()..start();
      var without = 0;
      while (!identical(h.state.shownDoc, d1) && sw.elapsedMilliseconds < 30000) {
        if (h.state.liveTraces.isEmpty && h.state.liveTiles.isEmpty && h.state.liveBase == null) without++;
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
      DocRenderExecutor.debugStepDelay = null;
      expect(without, 0, reason: '松手之后有 $without 帧画面上既没有笔迹也没有真实结果');
      await h.quiet(what: '提交');
      expect(h.notifier.debugLastPromotionMs, promoted, reason: '没备好的笔不晋升');
      expect(h.state.liveTraces, isEmpty, reason: '画面上的文档包含了这一笔：笔迹撤掉');
      await h.expectShowsCurrent('⑳ 提交后（fit=$fit）');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final traceOnly in [false, true]) {
    test('⑳″ 松手前最后交上来的点还没有走到一帧：留着的笔迹也有它们（${traceOnly ? '只出笔迹的一笔' : '会话没有备好'}）', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp), traceOnly: traceOnly);
      if (!traceOnly) h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(73, zoom, id: 's_tail');
      feed(h, strokePrefix(s, 6));
      await h.liveFrame();
      expect(h.state.liveTraces.single.points, hasLength(6));
      feed(h, strokePrefix(s, 14));
      final fin = strokeCommitted(strokePrefix(s, 14));
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces.single.points, hasLength(14));
      h.setDoc(committed);
      gate.complete();
      await h.quiet(what: '提交');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('⑳″ 提交后');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('⑳′ 第一帧之前就松手、会话备好了：照常晋升（不留笔迹），提交后一个节点都不执行', () async {
    LiveSession.debugWaitForCoverage = false;
    final h = await harness(attach: false);
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    // 选中这个局部调整：空闲时把它已提交的覆盖率备好
    h.container.read(selectedLocalIdProvider.notifier).set(_local);
    await h.quiet(what: '打开');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: '备会话');
    expect(h.notifier.debugLiveReady, isTrue);
    final p = h.notifier.liveStart(intent);
    final part = strokePrefix(walk(73, zoom, id: 's_tap2'), 2);
    feed(h, part);
    final fin = strokeCommitted(part);
    final d1 = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    expect(h.state.liveTraces, isEmpty, reason: '备好的笔不留笔迹：真实结果一两帧就到');
    final ex = h.notifier.debugExecutor!;
    h.setDoc(d1);
    await _until(() => h.notifier.debugLastPromotionMs != null);
    final runs = Map.of(ex.debugNodeRuns);
    await h.quiet(what: '提交');
    expect(h.notifier.debugLastPromotionMs, isNotNull, reason: '备好的笔照常晋升');
    expect(ex.debugNodeRuns, runs, reason: '晋升之后提交后的文档全部命中');
    await h.expectLiveShows(d1, '⑳′ 提交后');
  }, timeout: const Timeout(Duration(minutes: 3)));

  group('落笔时备好的一笔：第一次结果不等下一帧', () {
    Future<(ViewportHarness, LiveBrushIntent, Stroke)> ready(bool fit) async {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: '备好');
      expect(h.notifier.debugLiveReady, isTrue);
      return (h, intent, walk(61, fit ? 1.6 : zoom, id: 's_now'));
    }

    for (final fit in [false, true]) {
      test('不走帧就有，≡ 冷渲染；下一帧不重算同样的点（fit=$fit）', () async {
        final (h, intent, s) = await ready(fit);
        final frames0 = h.notifier.debugLiveFrames, late0 = h.notifier.debugLiveLateFrames;
        final p = h.notifier.liveStart(intent);
        final part = strokePrefix(s, 2);
        h.notifier.liveUpdate(part);
        expect(await _until(() => h.notifier.debugLiveShownPoints == 2, timeoutMs: 8000), isTrue);
        await h.expectLiveShows(p.apply(doc, part), '没有走帧（fit=$fit）');
        for (var i = 0; i < 3; i++) {
          await pumpFrame();
        }
        expect(h.notifier.debugLiveFrames - frames0, 1);
        expect(h.notifier.debugLiveLateFrames, late0);
        expect(h.notifier.debugTraceFrames, 0);
        await paint(h, s, const [9, 30], p, on: doc, where: '之后（fit=$fit）');
        h.notifier.liveCancel();
        await h.quiet(what: '放弃');
      });

      test('第一次结果还没画过就又来了点：下一帧画的是它，不整个重算；再下一帧跟上（fit=$fit）', () async {
        final (h, intent, s) = await ready(fit);
        final frames0 = h.notifier.debugLiveFrames;
        final updates = h.notifier.debugLiveWork['effect']!;
        final p = h.notifier.liveStart(intent);
        final first = strokePrefix(s, 2);
        h.notifier.liveUpdate(first);
        expect(await _until(() => h.notifier.debugLiveShownPoints == 2, timeoutMs: 8000), isTrue);
        final updates0 = updates[0];
        for (final n in const [4, 7]) {
          h.notifier.liveUpdate(strokePrefix(s, n));
        }
        await pumpFrame();
        expect(updates[0], updates0, reason: '这一帧不更新会话');
        expect(h.notifier.debugLiveFrames - frames0, 1);
        expect(h.notifier.debugLiveShownPoints, 2);
        await h.expectLiveShows(p.apply(doc, first), '第一次结果（fit=$fit）');
        expect(h.notifier.debugLiveFrames - frames0, 1);
        await pumpFrame();
        expect(await _until(() => h.notifier.debugLiveShownPoints == 7, timeoutMs: 8000), isTrue);
        await h.expectLiveShows(p.apply(doc, strokePrefix(s, 7)), '后来的点（fit=$fit）');
        expect(h.notifier.debugLiveFrames - frames0, 2);
        expect(h.notifier.debugTraceFrames, 0);
        h.notifier.liveCancel();
        await h.quiet(what: '放弃');
      });

      test('第一次结果画过一帧之后才来的点：下一帧就跟上（fit=$fit）', () async {
        final (h, intent, s) = await ready(fit);
        final frames0 = h.notifier.debugLiveFrames;
        final updates = h.notifier.debugLiveWork['effect']!;
        final p = h.notifier.liveStart(intent);
        h.notifier.liveUpdate(strokePrefix(s, 2));
        expect(await _until(() => h.notifier.debugLiveShownPoints == 2, timeoutMs: 8000), isTrue);
        await pumpFrame();
        final updates0 = updates[0];
        h.notifier.liveUpdate(strokePrefix(s, 7));
        await pumpFrame();
        expect(updates[0], updates0 + 1, reason: '不多等一帧');
        expect(await _until(() => h.notifier.debugLiveShownPoints == 7, timeoutMs: 8000), isTrue);
        await h.expectLiveShows(p.apply(doc, strokePrefix(s, 7)), '后来的点（fit=$fit）');
        expect(h.notifier.debugLiveFrames - frames0, 2);
        h.notifier.liveCancel();
        await h.quiet(what: '放弃');
      });

      test('落笔后没有走帧就放弃：画面是落笔前的，缓存里什么都不多（fit=$fit）', () async {
        final (h, intent, s) = await ready(fit);
        final cache = h.container.read(renderCacheProvider);
        final had = cache.length;
        h.notifier.liveStart(intent);
        h.notifier.liveUpdate(strokePrefix(s, 1));
        h.notifier.liveCancel();
        await h.quiet(what: '放弃');
        expect(cache.length, had);
        await h.expectShowsCurrent('放弃（fit=$fit）');
      });
    }

    test('没有备好：不走帧时什么都不出，走一帧先出笔迹', () async {
      final h = await harness();
      LiveSession.debugWaitForCoverage = false;
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.container.read(renderCacheProvider).clear();
      h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp)));
      final part = strokePrefix(walk(62, zoom), 2);
      h.notifier.liveUpdate(part, display: [for (final v in part.points.points) Offset(v.x, v.y)], displayWidth: 4);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(h.state.liveTraces, isEmpty);
      expect(h.notifier.debugLiveShownPoints, 0);
      await pumpFrame();
      expect(h.state.liveTraces, hasLength(1));
      h.notifier.liveCancel();
      await h.quiet(what: '放弃');
    });
  });

  for (final fit in [false, true]) {
    test('㉑ 一帧出错之后：这一笔余下的部分退回笔迹，松手后照常渲染（fit=$fit）', () async {
      addTearDown(() => LiveSession.debugBeforeRender = null);
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p = h.notifier.liveStart(intent);
      final s = walk(81, fit ? 1.6 : zoom, id: 's_err');
      await paint(h, s, const [2, 8], p, on: doc, where: '㉑ 出错之前（fit=$fit）', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: '备好的会话：真实结果');
      // 从这里起每一次状态更新：这一笔在画面上要么是真实结果、要么是笔迹
      var without = 0;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        if (st.liveTraces.isEmpty && st.liveTiles.isEmpty && st.liveBase == null) without++;
      });
      addTearDown(sub.close);
      // 下一帧在会话里出错
      LiveSession.debugBeforeRender = () => throw StateError('测试：这一帧出错');
      await paint(h, s, const [16], p, trace: true);
      expect(h.state.liveTraces, hasLength(1), reason: '出错之后退回笔迹（fit=$fit）');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s, 16).points.length);
      LiveSession.debugBeforeRender = null;
      // 之后的点：笔迹跟着走
      final t0 = h.notifier.debugTraceFrames;
      // 没有会话了：只交点、走一帧（`liveFrame` 等的是会话把这一帧算完）
      for (final n in const [30, 44]) {
        feed(h, strokePrefix(s, n));
        await pumpFrame();
      }
      expect(h.notifier.debugTraceFrames - t0, 2, reason: '出错之后每一帧都更新笔迹（fit=$fit）');
      expect(h.notifier.debugFeedbackShownPoints, strokePrefix(s, 44).points.length);
      final fin = strokeCommitted(strokePrefix(s, 44));
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, hasLength(1), reason: '松手时不是真实结果：笔迹留着');
      h.setDoc(d1);
      sub.close();
      await h.quiet(what: '提交');
      expect(without, 0, reason: '有 $without 次状态更新里这一笔既没有真实结果也没有笔迹（fit=$fit）');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('㉑ 提交后（fit=$fit）');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('㉒ 备料做完之后没有新的点：自己换成真实结果（fit=$fit）', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveReady, isFalse);
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final p = h.notifier.liveStart(intent);
      final s = walk(82, fit ? 1.6 : zoom, id: 's_still');
      await paint(h, s, const [1, 4, 8], p, trace: true);
      expect(h.state.liveTraces, hasLength(1), reason: '没备好：笔迹');
      // 笔按着不动：备料做完之后没有新的点
      gate.complete();
      bool real() => h.state.liveTraces.isEmpty && (h.state.liveTiles.isNotEmpty || h.state.liveBase != null);
      final sw = Stopwatch()..start();
      while (!real() && sw.elapsedMilliseconds < 10000) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(real(), isTrue, reason: '备料做完了、笔没有动：画面上还是笔迹（fit=$fit）');
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 8)), '㉒ 备好之后（fit=$fit）');
      h.notifier.liveCancel();
      await h.quiet(what: '收场');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final fit in [false, true]) {
    test('㉒′ 仿制画到带颜色门的画笔笔画上：之前每帧 ≡ 冷渲染，之后退回笔迹，松手后 ≡ 提交后的文档（fit=$fit）', () async {
      final doc = docWith(gated: true);
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom, const Offset(0.9, 0.5));
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeClone(const Vec2(0, 40)));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveArmed, isTrue);
      final p = h.notifier.liveStart(intent);
      // 从空的地方往左画进带门的笔画
      final s = strokeOf('s_live', [for (var i = 0; i < 40; i++) Vec2(466 - 4.0 * i, 150)], radius: 8);
      await paint(h, s, const [2, 4], p, on: doc, where: '碰到之前', trace: true);
      await paint(h, s, const [20], p, trace: true);
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveTraces, hasLength(1));
      // 没有会话了：只交点、走一帧
      feed(h, s);
      await pumpFrame();
      expect(h.state.liveTraces.single.points.length, 40);
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      final committed = p.apply(doc, fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('提交后');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('㉓ 画完一笔马上拖滑块（基层还没换上）：拖动途中的基层落地就放掉留着的那一张，画面跟着滑块走', () async {
    addTearDown(() {
      ViewportRenderNotifier.debugBeforePromote = null;
      DocRenderExecutor.debugStepDelay = null;
    });
    final h = await harness();
    h.setDoc(doc);
    h.view(1);
    await h.quiet(what: '打开');
    final intent = LiveBrushIntent(placeInto(_local, _comp));
    h.notifier.liveArm(intent);
    await h.quiet(what: '备会话');
    final p = h.notifier.liveStart(intent);
    final s = walk(91, 1.6, id: 's_then_drag');
    await paint(h, s, const [1, 20, 60], p);
    final fin = strokeCommitted(s);
    final d1 = p.apply(doc, fin);
    // 晋升还没完就开始拖滑块：晋升换进画面的那一刻基层要画的已经是拖动途中的文档（一次真的渲染，不是命中）
    final gate = Completer<void>();
    ViewportRenderNotifier.debugBeforePromote = () => gate.future;
    h.notifier.liveCommit(fin);
    h.setDoc(d1);
    await pumpFrame();
    h.setDragging(true);
    EditDocument dragged(int i) => d1.copyWith(develop: d1.develop.copyWith(exposure: d1.develop.exposure + 0.02 * i));
    h.setDoc(dragged(1));
    // 每一次基层的渲染都比两次滑块的变化长：它落地时文档总是已经又变了
    DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 15));
    gate.complete();
    ViewportRenderNotifier.debugBeforePromote = null;
    var landed = 0, covered = 0;
    EditDocument? lastBase;
    for (var i = 2; i < 60; i++) {
      h.setDoc(dragged(i));
      await pumpFrame();
      await Future<void>.delayed(const Duration(milliseconds: 8));
      final st = h.state;
      // 拖动途中的一帧基层落地了（它的文档里有这一笔）
      if (!identical(st.baseDoc, lastBase) && !identical(st.baseDoc, doc) && st.baseDoc != null) {
        lastBase = st.baseDoc;
        landed++;
      }
      if (landed > 0 && st.liveBase != null) covered++;
    }
    DocRenderExecutor.debugStepDelay = null;
    expect(landed, greaterThan(1), reason: '拖动途中基层应该落地过几次（否则这条用例没有测到东西）');
    expect(covered, 0, reason: '拖动途中基层落地之后，有 $covered 帧画面上仍是松手时留着的那一张（滑块没有反馈）');
    h.setDragging(false);
    await h.quiet(what: '拖动结束');
    expect(h.state.liveBase, isNull);
    await h.expectShowsCurrent('㉓ 拖动结束');
  }, timeout: const Timeout(Duration(minutes: 3)));
  for (final fit in [false, true]) {
    test('㉔ 会话在涂抹中才开出来就能出真实结果：画面上这一笔的点数不比上一帧少（fit=$fit）', () async {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      // 选中这个局部调整：空闲时的备料把已提交的覆盖率画好（检查点也都在缓存里）。**不报画笔工具**（没有备好的会话）：
      // 落笔时现开——刚选中工具、刚改过文档、上一笔刚晋升完就落笔时都是这样
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: '空闲时的备料');
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      // 每次状态更新：画面上的反馈（笔迹或者真实结果）包含这一笔的前几个点
      final seen = <String>[];
      final points = <int>[];
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final real = st.liveTiles.isNotEmpty || st.liveBase != null;
        if (!real && st.liveTraces.isEmpty) return;
        final n = h.notifier.debugFeedbackShownPoints;
        points.add(n);
        seen.add('${st.liveTraces.isNotEmpty ? '笔迹' : ''}${real ? '真实' : ''}$n');
      });
      addTearDown(sub.close);
      h.notifier.liveStart(intent);
      expect(h.notifier.debugLiveSession, isNull, reason: '落笔时会话还没有开出来');
      final s = walk(71, fit ? 1.6 : zoom, id: 's_open');
      // 每帧多几个点，一帧一帧走（不等会话把这一帧算完：真实的帧也不等）
      for (var n = 2; n <= 60; n += 2) {
        feed(h, strokePrefix(s, n));
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
      await h.liveFrame();
      expect(seen.any((e) => e.startsWith('笔迹')), isTrue, reason: '会话开出来之前应该有笔迹');
      expect(seen.last.startsWith('真实'), isTrue, reason: '最后应该是真实结果');
      var worst = 0;
      for (var i = 1; i < points.length; i++) {
        if (points[i - 1] - points[i] > worst) worst = points[i - 1] - points[i];
      }
      h.notifier.liveCancel();
      await h.quiet(what: '收场');
      expect(worst, 0, reason: '有一次状态更新让画面上这一笔少了 $worst 个点：${seen.join(' → ')}');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('㉕ 蒙版提示欠着一帧时松手：松手后留着的蒙版 ≡ 提交后的冷渲染', () async {
    final h = await harness();
    h.setDoc(doc);
    final zoom = zoomFor(h, doc, 0);
    h.view(zoom);
    await h.quiet(what: '打开');
    h.notifier.showMask(_local);
    final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
    h.notifier.liveArm(intent);
    await h.quiet(what: '备会话');
    final p = h.notifier.liveStart(intent);
    final s = walk(73, zoom, id: 's_owed');
    var owed = false;
    var n = 0;
    // 一帧一帧走，直到某一帧蒙版提示被隔过去、欠着最新的点
    for (n = 4; n <= 56 && !owed; n += 4) {
      final before = h.notifier.debugMaskSkips;
      h.notifier.liveUpdate(strokePrefix(s, n));
      await pumpFrame();
      for (var i = 0; i < 200 && h.notifier.debugBusy.contains('实时会话的一帧'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      owed = h.notifier.debugMaskSkips > before && !h.notifier.debugLiveSettled;
    }
    expect(owed, isTrue, reason: '没有走到「蒙版提示欠着一帧」的状态');
    final fin = strokeCommitted(strokePrefix(s, n - 4));
    final committed = p.apply(doc, fin);
    h.notifier.liveCommit(fin);
    h.setDoc(committed);
    await h.quiet(what: '提交');
    await h.expectShowsCurrent('㉕ 提交后');
    await h.expectMaskShows(committed, _local, '㉕ 欠着一帧时松手：松手后的蒙版提示');
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final fit in [false, true]) {
    test('㉖ 一笔按着不动超过 liveIdleYield：让出实时那一档、等着它的备料接着做完；来了新的点再登记；松手照常晋升（fit=$fit）', () async {
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      // 单调时钟 = 真的时钟 + skew：只有 skew 往前跳才算「过了那么久」，调度器的宽限期照常按真的时间过
      final clock = Stopwatch()..start();
      var skew = const Duration(hours: 1);
      debugMonotonicNow = () => clock.elapsed + skew;
      addTearDown(() => debugMonotonicNow = null);
      final t = ViewportRenderNotifier.liveIdleYield = idleYieldDefault;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.container.read(renderCacheProvider).clear();
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      // 选中的覆盖率的备料（整图预览那一档）拖长：落笔时还在做，涂抹期间停在检查点上
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 30));
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      expect(await _until(() => h.notifier.debugSelBusy > 0), isTrue);
      final p = h.notifier.liveStart(intent);
      expect(h.notifier.debugHoldsLiveLane, isTrue);
      expect(h.notifier.debugLiveIdleArmed, isTrue, reason: '占着那一档时，到点核对的定时器开着');
      // 备料从这里起等的是实时那一档，不用再拖长。到让出为止不拿冷渲染核对：两个点之间隔的真实时间要远小于
      // liveIdleYield（定时器是真的），画面在让出之后核对
      DocRenderExecutor.debugStepDelay = null;
      final s = walk(81, fit ? 1.6 : zoom, id: 's_idle');
      await paint(h, s, const [1, 12, 31], p);

      // 还没到点：核对一次，照样占着（定时器按还差的时间再等），备料照样停着
      skew += t - const Duration(seconds: 2);
      h.notifier.debugLiveIdleFire();
      expect(h.notifier.debugHoldsLiveLane, isTrue, reason: '没有新的点还不到 ${t.inSeconds} 秒：不让');
      expect(h.notifier.debugLiveIdleArmed, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(h.notifier.debugSelBusy, greaterThan(0), reason: '涂抹期间备料停着（fit=$fit）');

      // 到点了：让出。等着它的备料做完，调度器里没有任务；会话和画面上的这一笔都留着
      skew += const Duration(seconds: 3);
      h.notifier.debugLiveIdleFire();
      expect(await _until(() => h.notifier.debugSelBusy == 0, timeoutMs: 10000), isTrue, reason: '让出之后备料没有接着做完（fit=$fit）');
      expect(h.notifier.debugHoldsLiveLane, isFalse);
      expect(h.notifier.debugLiveIdleArmed, isFalse, reason: '让出之后不再定时');
      await h.quiet(what: '让出之后');
      expect(h.scheduler.debugActiveTasks, 0);
      expect(h.notifier.debugLiveSession, isNotNull, reason: '会话留着');
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 31)), '㉖ 让出之后（fit=$fit）');

      // 来了新的点：重新登记，照常出真实结果
      h.notifier.liveUpdate(strokePrefix(s, 45));
      expect(h.notifier.debugHoldsLiveLane, isTrue, reason: '新的点来了要重新登记');
      expect(h.notifier.debugLiveIdleArmed, isTrue);
      expect(h.scheduler.debugActiveTasks, 1);
      await h.liveFrame();
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 45)), '㉖ 重新登记之后（fit=$fit）');

      // 又让出去，这时松手：照常晋升（晋升期间占着那一档），画面 ≡ 提交后的文档
      skew += t + const Duration(seconds: 1);
      h.notifier.debugLiveIdleFire();
      expect(h.notifier.debugHoldsLiveLane, isFalse);
      final fin = strokeCommitted(strokePrefix(s, 45));
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      expect(h.scheduler.debugActiveTasks, greaterThan(0), reason: '晋升期间登记在调度器里');
      expect(h.notifier.debugLiveIdleArmed, isFalse);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      expect(h.notifier.debugLastPromotionMs, isNotNull, reason: '照常晋升');
      expect(h.scheduler.debugActiveTasks, 0);
      await h.expectShowsCurrent('㉖ 提交后（fit=$fit）');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final why in ['请求的属性对不上', '晋升出错']) {
    for (final fit in [true, false]) {
      test('㉗ 晋升没有交出东西（$why）：这一笔的最后一帧留在画面上，到正常的渲染把它换掉；蒙版提示同样（fit=$fit）', () async {
        addTearDown(() {
          debugDitherLastPass = false;
          LiveSession.debugBeforeRender = null;
        });
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        h.notifier.showMask(_local);
        final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        final before = Map.of(h.state.tiles);
        final beforeMask = Map.of(h.state.maskTiles);
        final beforeMaskBase = h.state.maskBase;
        final p = h.notifier.liveStart(intent);
        final s = walk(91, fit ? 1.6 : zoom, id: 's_unpromoted');
        await paint(h, s, const [1, 20, 40], p, on: doc, where: '㉗ 松手之前（$why，fit=$fit）');
        // 这一笔改到的 tile（各自最后一帧的那一张）
        final touched = h.state.liveTiles.keys.toList();
        expect(fit ? h.state.liveBase != null : touched.isNotEmpty, isTrue);
        final touchedMask = h.state.liveMaskTiles.keys.toList();
        expect(fit ? h.state.liveMask != null : touchedMask.isNotEmpty, isTrue);

        // 从松手起每一次状态更新：这一笔都在画面上（基层：实时 / 留着的那一张，或者基层的文档里已经有它；tile：它改到
        // 的每个 tile 显示的都不是落笔前的那一张）；蒙版提示同样（7d：它也由视口出）
        var without = 0, withoutMask = 0, updates = 0;
        bool has(EditDocument? d) =>
            d != null && d.locals.any((l) => l.components.any((c) => c is BrushComponent && c.strokes.any((x) => x.id == s.id)));
        final sub = h.container.listen(viewportRenderProvider, (_, st) {
          updates++;
          if (fit) {
            if (st.liveBase == null && !has(st.baseDoc)) without++;
          } else if (touched.any((id) => st.liveTiles[id] == null && (st.tiles[id] == null || identical(st.tiles[id], before[id])))) {
            without++;
          }
          if (fit
              ? st.liveMask == null && (st.maskBase == null || identical(st.maskBase, beforeMaskBase))
              : touchedMask.any(
                  (id) => st.liveMaskTiles[id] == null && (st.maskTiles[id] == null || identical(st.maskTiles[id], beforeMask[id])),
                )) {
            withoutMask++;
          }
        });
        addTearDown(sub.close);

        final unpromoted = LiveSession.debugUnpromoted;
        final fin = strokeCommitted(s);
        if (why == '晋升出错') {
          // 松手时还有没算进去的点：会话在晋升里补一帧，让它出错
          var thrown = false;
          LiveSession.debugBeforeRender = () {
            if (thrown) return Future.value();
            thrown = true;
            throw StateError('测试：晋升出错');
          };
        } else {
          // 影响像素的调试开关在涂抹中变了：会话的像素是按原来的算的，不能放到现在的键下面（真实的情形：全尺寸的
          // 像素挂上之后、会话重开之前松手）
          debugDitherLastPass = true;
        }
        final committed = p.apply(doc, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: '提交');
        LiveSession.debugBeforeRender = null;
        if (why == '请求的属性对不上') {
          expect(LiveSession.debugUnpromoted, greaterThan(unpromoted), reason: '这个用例要走到「不晋升」');
        }
        expect(updates, greaterThan(0));
        expect(without, 0, reason: '松手之后有 $without 次状态更新画面上没有这一笔（$why，fit=$fit）');
        expect(withoutMask, 0, reason: '松手之后有 $withoutMask 次状态更新没有蒙版提示（$why，fit=$fit）');
        sub.close();
        expect(h.state.liveTiles, isEmpty);
        if (fit) expect(h.state.liveBase, isNull, reason: '基层换成提交后的文档的之后，留着的那一张放掉');
        await h.expectShowsCurrent('㉗ 提交后（$why，fit=$fit）');
        // 留着的那几张没有内容键：下一笔不拿它们当底，照样每帧 ≡ 冷渲染
        final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)));
        final s2 = walk(92, fit ? 1.6 : zoom, id: 's_next');
        await paint(h, s2, const [8, 30], p2, on: committed, where: '㉗ 下一笔（$why，fit=$fit）');
        h.notifier.liveCancel();
        await h.quiet(what: '收场');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }

  for (final fit in [true, false]) {
    test('㉘ 松手时会话留下来的图栅格化失败（真的失败）：晋升不成，可能失败的那一帧不留、换成笔迹，之后画面 ≡ 冷渲染（fit=$fit）', () async {
      addTearDown(() {
        LiveSession.checkKeptOnImpeller = false;
        debugUseSyncRaster = null;
        debugFailDeferredPass = null;
      });
      // 「另存原样返回」的那条路（手机上本来就是；主机、Windows 上强制）：留下来的图就是不等的 pass 的结果。这条路上
      // 核对默认关着，这一条看的是核对查出失败之后预览区怎么办：打开
      LiveSession.checkKeptOnImpeller = true;
      debugUseSyncRaster = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.notifier.showMask(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p = h.notifier.liveStart(intent);
      final s = walk(93, fit ? 1.6 : zoom, id: 's_rasterfail');
      await paint(h, s, const [1, 20, 40], p, on: doc, where: '㉘ 松手之前（fit=$fit）', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: '松手之前画面上是真实结果');
      // 松手时还有没算进去的点：会话在晋升里补一帧。从松手到晋升收场，并出来的整张图（目标那么大的 pass）都让它
      // 真的失败（两个会话的晋升是一起做的；整层的目标松手时把整张重拼一次，留下来的是后拼的那一张）
      final sizes = {
        for (final img in [...h.state.liveTiles.values, ?h.state.liveBase]) (img.width, img.height),
      };
      expect(sizes, isNotEmpty);
      var failed = 0, armed = true;
      debugFailDeferredPass = (w, hh) {
        if (!armed || !sizes.contains((w, hh))) return false;
        failed++;
        return true;
      };
      bool has(EditDocument? d) =>
          d != null && d.locals.any((l) => l.components.any((c) => c is BrushComponent && c.strokes.any((x) => x.id == s.id)));
      // 从松手起每一次状态更新：要么还是这一笔的实时画面（失败还没有查出来），要么是它的笔迹，要么画面上的文档里已经有它
      var noFeedback = 0, traceOnly = 0, updates = 0;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        updates++;
        final live = st.liveBase != null || st.liveTiles.isNotEmpty;
        // 实时的画面撤掉了 = 晋升收场了：之后的渲染照常
        if (!live) armed = false;
        if (!live && st.liveTraces.isEmpty && !has(st.shownDoc)) noFeedback++;
        if (!live && st.liveTraces.isNotEmpty) traceOnly++;
      });
      addTearDown(sub.close);
      h.notifier.debugLastPromotionMs = null;
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      debugFailDeferredPass = null;
      sub.close();
      expect(failed, greaterThan(0), reason: '没有哪个 pass 被弄失败（按尺寸 $sizes 没认到）');
      expect(h.notifier.debugLastPromotionMs, isNull, reason: '留下来的图失败了，却照常晋升');
      expect(updates, greaterThan(0));
      expect(noFeedback, 0, reason: '松手之后有 $noFeedback 次状态更新画面上没有这一笔的任何东西（fit=$fit）');
      expect(traceOnly, greaterThan(0), reason: '晋升不成之后应当换成笔迹（fit=$fit）');
      expect(h.state.liveTraces, isEmpty, reason: '画面上的文档包含这一笔之后笔迹撤掉');
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull);
      // 失败的图没有进缓存、没有留在画面上：画面 ≡ 提交后的文档的冷渲染
      await h.expectShowsCurrent('㉘ 提交后（fit=$fit）');
      // 下一笔照常
      final p2 = h.notifier.liveStart(LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)));
      final s2 = walk(94, fit ? 1.6 : zoom, id: 's_next');
      await paint(h, s2, const [8, 30], p2, on: committed, where: '㉘ 下一笔（fit=$fit）');
      h.notifier.liveCancel();
      await h.quiet(what: '收场');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final fit in [false, true]) {
    test('㉙ 「备好」⇒ 落笔的第一帧就是真实结果：目标的检查点不在手上的会话不算备好（fit=$fit）', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final cache = h.container.read(renderCacheProvider);
      // 选中这个局部调整、画笔工具指着它：空闲时把已提交的覆盖率备好
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      h.notifier.liveArm(LiveBrushIntent(placeInto(_local, _comp)));
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveReady, isTrue, reason: '检查点、已提交的覆盖率都在：备好了（fit=$fit）');
      // 缓存挤的时候：目标的检查点（`warp` 之后的图）被淘汰了，之后会话重开（这里：画笔工具收起来再拿起来）。
      // 检查点的备料停在开头：看的是它们还不在手上的这一段里的判定
      h.notifier.liveArm(null);
      await h.quiet(what: '收起画笔');
      cache.clearKind(CacheKind.warped);
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      expect(await _until(() => h.notifier.debugLiveArmed && h.notifier.debugSelBusy == 0), isTrue);
      await pumpFrame();
      final ready = h.notifier.debugLiveReady;
      final p = h.notifier.liveStart(intent);
      final s = walk(95, fit ? 1.6 : zoom, id: 's_ck');
      await paint(h, s, const [1], p, trace: true);
      final real = h.state.liveTraces.isEmpty && h.notifier.debugLiveShownPoints > 0;
      expect(!ready || real, isTrue, reason: '「备好」成立，落笔的第一帧却不是真实结果（fit=$fit）');
      expect(ready, isFalse, reason: '目标的检查点不在手上：不算备好（fit=$fit）');
      expect(h.state.liveTraces, hasLength(1), reason: '没备好：第一帧是笔迹（fit=$fit）');
      // 备完之后照常：真实结果 ≡ 冷渲染，松手后 ≡ 提交后的文档
      gate.complete();
      LiveSession.debugBeforePrepare = null;
      await h.notifier.debugLiveSession!.debugPrepared;
      await paint(h, s, const [8, 30, 60], p, on: doc, where: '㉙ 备好之后（fit=$fit）', trace: true);
      expect(h.state.liveTraces, isEmpty, reason: 'fit=$fit');
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('㉙ 提交之后（fit=$fit）');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  for (final fit in [false, true]) {
    test('㉚ 目标的检查点被淘汰之后：空闲时重新备、在缓存里留着，又算备好；之后落笔一帧笔迹都没有（fit=$fit）', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final cache = h.container.read(renderCacheProvider);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveReady, isTrue, reason: 'fit=$fit');
      final ex = h.notifier.debugExecutor!;
      int runs() => ex.debugNodeRuns.values.fold(0, (a, b) => a + b);
      // 画笔工具指着：各个目标的检查点在缓存里留着（最后淘汰的一级）
      bool allPinned() =>
          cache.debugHeldEntries.isNotEmpty &&
          cache.debugHeldEntries.every((k) => cache.priorityOf(k.$1, k.$2) == CachePriority.pinned);
      expect(allPinned(), isTrue, reason: '画笔工具指着时检查点应当留着（fit=$fit）');
      expect(h.notifier.debugCheckpointJobs, 0, reason: '检查点都在缓存里：不用备（fit=$fit）');

      // 检查点被淘汰了（缓存挤；这里直接拿掉），之后会话重开：先是没备好，空闲时备上，又算备好。两轮
      for (final round in [1, 2]) {
        h.notifier.liveArm(null);
        await h.quiet(what: '收起画笔');
        expect(cache.debugHeldEntries, isEmpty, reason: '画笔工具收起来：不再留（fit=$fit）');
        cache.clearKind(CacheKind.warped);
        final jobs = h.notifier.debugCheckpointJobs, before = runs();
        // 备料停在开头：看它做完之前的判定
        final gate = Completer<void>();
        LiveSession.debugBeforePrepare = () => gate.future;
        h.notifier.liveArm(intent);
        expect(
          await _until(() => h.notifier.debugCheckpointJobs == jobs + 1),
          isTrue,
          reason: '第 $round 轮：空闲时应当重新备（fit=$fit）',
        );
        expect(h.notifier.debugLiveReady, isFalse, reason: '第 $round 轮：检查点不在手上，重开的会话不算备好（fit=$fit）');
        gate.complete();
        LiveSession.debugBeforePrepare = null;
        await h.quiet(what: '备检查点');
        expect(h.notifier.debugCheckpointJobs, jobs + 1, reason: '第 $round 轮：备一次就够（fit=$fit）');
        expect(runs(), greaterThan(before), reason: '第 $round 轮：检查点是现算的（fit=$fit）');
        expect(h.notifier.debugLiveSession!.debugUnpinnedTargets, 0, reason: 'fit=$fit');
        expect(h.notifier.debugLiveReady, isTrue, reason: '第 $round 轮：备完又算备好（fit=$fit）');
        expect(allPinned(), isTrue, reason: '第 $round 轮：现算的检查点同样留着（fit=$fit）');
      }

      // 备好 ⇒ 落笔的第一帧就是真实结果：这一笔一帧笔迹都没有，每帧 ≡ 冷渲染
      final traces = h.notifier.debugTraceFrames;
      final armed = h.notifier.debugLiveSession!;
      final p = h.notifier.liveStart(intent);
      final s = walk(96, fit ? 1.6 : zoom, id: 's_ahead');
      await paint(h, s, const [1, 8, 30, 60], p, on: doc, where: '㉚（fit=$fit）', trace: true);
      expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: 'fit=$fit');
      expect(h.notifier.debugTraceFrames, traces, reason: '备好了：不该出笔迹（fit=$fit）');
      expect(armed.debugPendingFrames, 0, reason: 'fit=$fit');
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      final after = runs();
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      // 基层照常渲染（fit 时它就是目标，命中晋升出来的；放大时它被 tile 盖着、空闲之后才画）：只数检查点的备料
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('㉚ 提交之后（fit=$fit）');
      // 提交之后会话按新的文档重开：检查点还在缓存里（留着的），不用再备，马上又是备好的
      expect(h.notifier.debugCheckpointJobs, 2, reason: '提交之后不该再备检查点（fit=$fit）');
      expect(h.notifier.debugLiveReady, isTrue, reason: '提交之后（fit=$fit）');
      expect(allPinned(), isTrue, reason: 'fit=$fit');
      if (fit) expect(runs(), after, reason: '提交后的基层、接着备的会话都应该命中（fit=$fit）');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('㉛ 落笔前的检查点备料还在做就落笔：先出笔迹，备料不重来、做完自己换成真实结果，≡ 冷渲染', () async {
    addTearDown(() => LiveSession.debugBeforePrepare = null);
    for (final fit in [false, true]) {
      LiveSession.debugWaitForCoverage = false;
      final h = await harness();
      h.setDoc(doc);
      final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final cache = h.container.read(renderCacheProvider);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      final intent = LiveBrushIntent(placeInto(_local, _comp));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      h.notifier.liveArm(null);
      await h.quiet(what: '收起画笔');
      cache.clearKind(CacheKind.warped);
      // 备料停在开头：落笔时它还在做
      final gate = Completer<void>();
      LiveSession.debugBeforePrepare = () => gate.future;
      h.notifier.liveArm(intent);
      expect(await _until(() => h.notifier.debugCheckpointJobs == 1), isTrue, reason: 'fit=$fit');
      final session = h.notifier.debugLiveSession!;
      expect(session.preparing, isTrue, reason: 'fit=$fit');
      final p = h.notifier.liveStart(intent);
      final s = walk(97, fit ? 1.6 : zoom, id: 's_during');
      await paint(h, s, const [1, 4, 8], p, trace: true);
      expect(identical(h.notifier.debugLiveSession, session), isTrue, reason: '落笔不重开会话（fit=$fit）');
      expect(h.state.liveTraces, hasLength(1), reason: '备料还在做：笔迹（fit=$fit）');
      expect(h.notifier.debugLiveShownPoints, 0, reason: 'fit=$fit');
      // 备料做完：没有新的点，自己换成真实结果
      gate.complete();
      LiveSession.debugBeforePrepare = null;
      bool real() => h.state.liveTraces.isEmpty && (h.state.liveTiles.isNotEmpty || h.state.liveBase != null);
      final sw = Stopwatch()..start();
      while (!real() && sw.elapsedMilliseconds < 10000) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(real(), isTrue, reason: '备料做完了、笔没有动：画面上还是笔迹（fit=$fit）');
      expect(h.notifier.debugCheckpointJobs, 1, reason: '备料只做一次（fit=$fit）');
      await h.expectLiveShows(p.apply(doc, strokePrefix(s, 8)), '㉛ 备完之后（fit=$fit）');
      await paint(h, s, const [30, 60], p, on: doc, where: '㉛（fit=$fit）', trace: true);
      final fin = strokeCommitted(s);
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('㉛ 提交之后（fit=$fit）');
      await h.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  // ── 修饰笔画（阶段 7c）：仿制、历史画笔与局部画笔走同一套（放法的 `local` 为 null）──
  group('修饰笔画', () {
    late EditDocument docR;
    setUpAll(() {
      final all = sampleDocs(_w, _h);
      // 局部调整 + 已有的修饰层（仿制、修复、污点修复、历史画笔各一笔）和快照
      docR = all['locals']!.copyWith(retouch: all['retouch']!.retouch, snapshots: all['retouch']!.snapshots);
    });

    test('R① 仿制，要 tile 时：提前备好（规范空间的检查点也在）；每帧 ≡ 冷渲染；松手后一个节点都不执行，下一笔直接备好', () async {
      final h = await harness(attach: false);
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeClone(const Vec2(40, -25)));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveArmed, isTrue);
      expect(h.notifier.debugLiveReady, isTrue, reason: '空闲时规范空间的检查点也备好了：这时落笔第一帧就是真实结果');
      final armed = h.notifier.debugLiveSession!;
      expect(armed.debugCanonPinned, isTrue);

      final p = h.notifier.liveStart(LiveBrushIntent(placeClone(const Vec2(40, -25))));
      expect(identical(p, intent.placement), isTrue, reason: '备好的会话对得上时返回备它时的放法');
      expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: '落笔时不应该重开会话');
      final s = walk(61, zoom);
      await paint(h, s, frames, p, on: docR, where: 'R①');
      expect(h.state.liveTiles, isNotEmpty);
      expect(identical(h.state.shownDoc, docR), isTrue);
      expect(armed.debugFullTargets, 0);
      expect(armed.debugPendingFrames, 0, reason: '备好的会话一帧笔迹都没有');

      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final fin = strokeCommitted(s);
      final committed = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      expect(h.state.liveTiles, isEmpty);
      expect(identical(h.state.shownDoc, committed), isTrue);
      await h.expectLiveShows(committed, 'R① 提交后');
      expect(ex.debugNodeRuns, runs, reason: '提交后的 tile、接着备的会话都应该全部命中');
      expect(h.notifier.debugLiveReady, isTrue, reason: '提交之后按新的文档又备好了（规范空间那一侧松手时存回去了）');
    });

    for (final fit in [false, true]) {
      test('R①′ 备好之后换了大小、硬度的一笔：会话不重开、照样算备好，第一帧就是真实结果（fit=$fit）', () async {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        for (final (name, place) in <(String, BrushStrokePlacement Function())>[
          ('局部画笔', () => placeInto(_local, _comp)),
          ('仿制', () => placeClone(const Vec2(40, -25))),
          ('历史记录画笔', () => placeHistory(const NodeId('h_before'))),
        ]) {
          for (final (k, scale) in [0.4, 1.0, 3.0].indexed) {
            final where = '$name，大小 ×$scale，fit=$fit';
            h.notifier.liveArm(LiveBrushIntent(place()));
            await h.quiet(what: '备会话');
            expect(h.notifier.debugLiveReady, isTrue, reason: where);
            final armed = h.notifier.debugLiveSession;
            final traces = h.notifier.debugTraceFrames;
            final p = h.notifier.liveStart(LiveBrushIntent(place()));
            final s0 = walk(200 + k, fit ? 1.6 : zoom, id: 's_size$k');
            final s = Stroke(id: s0.id, radius: s0.radius * scale, hardness: 0.3 * k, points: s0.points);
            await paint(h, s, const [1, 6], p, on: docR, where: where, trace: true);
            expect(h.notifier.debugTraceFrames, traces, reason: where);
            expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: where);
            h.notifier.liveCancel();
            await h.quiet(what: '放弃');
          }
          h.notifier.liveArm(null);
          await h.quiet(what: '收起画笔');
        }
      });
    }

    test('R② 历史画笔，只有基层时：每帧 ≡ 冷渲染；松手后一个节点都不执行（整层的修饰结果也晋升了）', () async {
      final h = await harness();
      h.setDoc(docR);
      h.view(1);
      await h.quiet(what: '打开');
      expect(h.state.tiles, isEmpty);
      final intent = LiveBrushIntent(placeHistory(const NodeId('h_before')));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveReady, isTrue);
      final p = h.notifier.liveStart(intent);
      // 画在已有的那一笔仿制上面：历史画笔把它恢复成快照里的样子
      final s = walkStroke(62, const Vec2(_w / 2 - 110, _h / 2 + 15), within: const ui.Rect.fromLTWH(60, 120, 200, 120), radius: 12, step: 5);
      await paint(h, s, frames, p, on: docR, where: 'R②');
      expect(h.state.liveBase, isNotNull);
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      final fin = strokeCommitted(s);
      final committed = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      expect(h.state.liveBase, isNull);
      await h.expectShowsCurrent('R② 提交后');
      expect(ex.debugNodeRuns, runs, reason: '提交后的基层、接着备的会话都应该全部命中');
      expect(h.notifier.debugLiveReady, isTrue);
    });

    test('R③ 没有提前备就落笔（仿制，源很远；第一次用的快照的历史画笔）：现开，每帧 ≡ 冷渲染，松手后 ≡ 提交后的文档', () async {
      final snap = HistorySnapshot(label: '早先', at: DateTime.utc(2026, 12, 1), fromRevision: 3);
      for (final placement in [placeClone(const Vec2(-170, 90)), placeHistory(const NodeId('h_new'), snapshot: snap)]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final p = h.notifier.liveStart(LiveBrushIntent(placement));
        final s = walk(63, zoom);
        await paint(h, s, frames, p, on: docR, where: 'R③');
        final fin = strokeCommitted(s);
        h.notifier.liveCommit(fin);
        h.setDoc(p.apply(docR, fin));
        await h.quiet(what: '提交');
        await h.expectShowsCurrent('R③ 提交后（${placement.key}）');
        await h.dispose();
      }
    });

    test('R④ 取消：画面回到落笔前，缓存里没有多出东西；之后还能接着画', () async {
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = LiveBrushIntent(placeClone(const Vec2(30, 40)));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        final cache = h.container.read(renderCacheProvider);
        final entries = cache.length;
        final p = h.notifier.liveStart(intent);
        final s = walk(64, fit ? 1.6 : zoom);
        await paint(h, s, const [1, 9, 30], p);
        expect(fit ? h.state.liveBase : h.state.liveTiles.isNotEmpty ? h.state.liveTiles : null, isNotNull);
        h.notifier.liveCancel();
        expect(h.state.liveTiles, isEmpty);
        expect(h.state.liveBase, isNull);
        await h.quiet(what: '取消');
        expect(cache.length, entries, reason: '取消的一笔不往缓存里放东西（fit=$fit）');
        await h.expectShowsCurrent('R④ 取消后（fit=$fit）');
        expect(h.notifier.debugLiveReady, isTrue, reason: '取消之后还是备好的');
        final p2 = h.notifier.liveStart(intent);
        await paint(h, s, const [3, 20], p2, on: docR, where: 'R④ 取消后再画');
        h.notifier.liveCancel();
        await h.quiet(what: '再取消');
        await h.dispose();
      }
    });

    test('R⑤ 提交之后撤销：画面是落笔前的文档，没有残留；再重做：≡ 提交后的文档', () async {
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = LiveBrushIntent(placeClone(const Vec2(-35, 20)));
        final p = h.notifier.liveStart(intent);
        final s = walk(65, fit ? 1.6 : zoom);
        await paint(h, s, const [1, 14, 40, 60], p);
        final fin = strokeCommitted(s);
        final committed = p.apply(docR, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.liveFrame();
        h.setDoc(docR);
        await h.quiet(what: '撤销');
        expect(h.state.liveTiles, isEmpty);
        expect(h.state.liveBase, isNull);
        expect(h.state.liveTraces, isEmpty);
        await h.expectShowsCurrent('R⑤ 撤销后（fit=$fit）');
        h.setDoc(committed);
        await h.quiet(what: '重做');
        await h.expectShowsCurrent('R⑤ 重做后（fit=$fit）');
        await h.dispose();
      }
    });

    test('R⑦ 涂抹中视口变了：平移到别处、缩小到只剩基层，停稳之后按新的目标接着出', () async {
      final h = await harness();
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final p = h.notifier.liveStart(LiveBrushIntent(placeClone(const Vec2(45, 30))));
      const wide = ui.Rect.fromLTRB(_w * 0.3, _h * 0.3, _w * 0.8, _h * 0.7);
      final s = walkStroke(67, const Vec2(_w * 0.5, _h * 0.5), within: wide, radius: 7, step: 5, points: 70);
      await paint(h, s, const [1, 12, 30], p, on: docR, where: 'R⑦ 之前');
      final first = h.notifier.debugLiveSession;
      h.view(zoom, const Offset(0.62, 0.55));
      expect(await _until(() => !identical(h.notifier.debugLiveSession, first) && h.notifier.debugLiveSession != null), isTrue);
      await h.quiet(what: '平移', stroking: true);
      await h.liveFrame();
      await h.expectLiveShows(p.apply(docR, strokePrefix(s, 30)), 'R⑦ 平移之后');
      await paint(h, s, const [41, 52], p, on: docR, where: 'R⑦ 平移之后');
      h.view(1);
      final second = h.notifier.debugLiveSession;
      expect(await _until(() => !identical(h.notifier.debugLiveSession, second) && h.notifier.debugLiveSession != null), isTrue);
      await h.liveFrame();
      expect(await _until(() => h.state.liveBase != null), isTrue);
      await paint(h, s, const [61, 70], p);
      final part = p.apply(docR, strokePrefix(s, 70));
      final baseLod = h.notifier.baseLodFor(docR, dragging: false);
      expect(
        ViewportHarness.samePixels(await pixelsOf(h.state.liveBase!), await h.coldWhole(part, baseLod)),
        isTrue,
        reason: 'R⑦ 缩小之后实时的基层与冷渲染不同',
      );
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(docR, fin));
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('R⑦ 提交后');
    });

    test('E① 碰到带边缘感知的组件的一笔不开会话：涂抹中是笔迹，松手后画面上的文档有了这一笔才收，画面 ≡ 冷渲染', () async {
      DocGraphBuilder.debugEdgeRefine = true;
      addTearDown(() => DocGraphBuilder.debugEdgeRefine = false);
      const tint = ui.Color(0x402196F3);
      // 局部调整的画笔组件带上边缘感知：画进它的一笔、文档里有它时的修饰笔画，都开不了会话
      final docE = docR.updateLocal(
        _local,
        (l) => l.updateComponent(
          _comp,
          (c) => (c as BrushComponent).withRefine(const EdgeRefine(tolerance: 0.15, edgeStrength: 0.8)),
        ),
      );
      for (final fit in [false, true]) {
        for (final retouch in [false, true]) {
          final where = 'fit=$fit，修饰=$retouch';
          final h = await harness();
          h.setDoc(docE);
          final zoom = fit ? 1.0 : zoomFor(h, docE, 0);
          h.view(zoom);
          await h.quiet(what: '打开');
          await h.expectShowsCurrent('E① 打开（$where）');
          final intent = retouch
              ? LiveBrushIntent(placeClone(const Vec2(40, -30)), traceColor: tint)
              : LiveBrushIntent(placeInto(_local, _comp));
          h.notifier.liveArm(intent);
          await h.quiet(what: '选中');
          expect(h.notifier.debugLiveSession, isNull, reason: '落笔前不备会话（$where）');
          final sessions = DocRenderExecutor.debugLiveSessions;
          final p = h.notifier.liveStart(intent);
          final s = walk(retouch ? 72 : 71, fit ? 1.6 : zoom, id: 's_edge');
          await paint(h, s, const [1, 6, 14], p, trace: true);
          expect(h.notifier.debugLiveSession, isNull, reason: '不开实时会话（$where）');
          expect(DocRenderExecutor.debugLiveSessions, sessions, reason: where);
          expect(h.state.liveTraces, hasLength(1), reason: '涂抹中画面上是这一笔的笔迹（$where）');
          final fin = strokeCommitted(strokePrefix(s, 14));
          final committed = p.apply(docE, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: '提交');
          expect(identical(h.state.shownDoc, committed), isTrue);
          expect(h.state.liveTraces, isEmpty, reason: '画面上的文档有这一笔了：笔迹收掉（$where）');
          await h.expectShowsCurrent('E① 松手之后（$where）');
          h.notifier.liveArm(null);
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// [docR] 加一个恢复历史画面的局部调整（引用快照 [snapshot]；文档里只有 `h_live`）
    EditDocument withRestore(String snapshot) => docR.copyWith(
      locals: [
        ...docR.locals,
        LocalAdjustment(
          id: const NodeId('l_live_h'),
          components: [
            BrushComponent(
              id: const NodeId('c_live_h'),
              strokes: [strokeOf('s_live_h', [const Vec2(200, 160), const Vec2(420, 300)], radius: 60)],
            ),
          ],
          effect: HistoryRestoreEffect(NodeId(snapshot)),
        ),
      ],
      snapshots: {
        ...docR.snapshots,
        const NodeId('h_live'): HistorySnapshot(
          label: 'live',
          at: DateTime.utc(2020, 1, 1),
          fromRevision: 0,
          develop: const DevelopParams(exposure: 1.2, saturation: -30),
        ),
      },
    );

    test('H① 文档里有生效的恢复历史画面：参数画笔、画进它的蒙版、蒙版提示、修饰笔画都照常开会话，落笔前备好，'
        '每帧 ≡ 冷渲染，松手后 ≡ 提交后的文档', () async {
      const tint = ui.Color(0x402196F3);
      const own = NodeId('l_live_h'), ownComp = NodeId('c_live_h');
      final docH = withRestore('h_live');
      expect(DocGraphBuilder.build(docH).nodes.whereType<HistoryApplyNode>(), hasLength(1));
      for (final (fit, kind) in [
        (false, 'brush'),
        (true, 'brush'),
        (false, 'own'),
        (true, 'own'),
        (true, 'mask'),
        (false, 'retouch'),
      ]) {
        final where = 'fit=$fit，$kind';
        final h = await harness();
        h.setDoc(docH);
        final zoom = fit ? 1.0 : zoomFor(h, docH, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        await h.expectShowsCurrent('H① 打开（$where）');
        final intent = switch (kind) {
          'retouch' => LiveBrushIntent(placeClone(const Vec2(40, -30)), traceColor: tint),
          'mask' => LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local)),
          'own' => LiveBrushIntent(placeInto(own, ownComp)),
          _ => LiveBrushIntent(placeInto(_local, _comp)),
        };
        h.notifier.liveArm(intent);
        await h.quiet(what: '选中');
        expect(h.notifier.debugLiveArmed, isTrue, reason: '落笔前照常备会话（$where）');
        // 修饰笔画的规范空间检查点、画笔的已提交覆盖率各有各的备料：这里只看它最后备好了
        expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: '没有备好（$where）');
        final p = h.notifier.liveStart(intent);
        final s = walk(kind == 'retouch' ? 76 : 75, fit ? 1.6 : zoom, id: 's_hr');
        await paint(h, s, const [1, 6, 14], p, on: docH, where: 'H①（$where）', trace: true);
        expect(h.notifier.debugLiveSession, isNotNull, reason: '开了实时会话（$where）');
        expect(h.state.liveTraces, isEmpty, reason: '涂抹中是真实结果，不是笔迹（$where）');
        expect(h.notifier.debugTraceFrames, 0, reason: '备好了的一笔一帧笔迹都不出（$where）');
        final fin = strokeCommitted(strokePrefix(s, 14));
        final committed = p.apply(docH, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: '提交');
        expect(identical(h.state.shownDoc, committed), isTrue);
        await h.expectLiveShows(committed, 'H① 松手之后（$where）');
        h.notifier.liveArm(null);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('H③ 这一笔新建恢复历史画面的局部调整、把快照一起写进文档：落笔前备好，每帧 ≡ 冷渲染，松手后 ≡ 提交后的文档；'
        '下一笔画进同一个局部调整', () async {
      const id = NodeId('l_new_h'), comp = NodeId('c_new_h'), snapId = NodeId('h_new');
      final snap = HistorySnapshot(
        label: 'new',
        at: DateTime.utc(2020, 1, 1),
        fromRevision: 0,
        develop: const DevelopParams(exposure: 1.2, saturation: -30),
      );
      final place = BrushStrokePlacement(
        local: id,
        labelKeys: const ['historyBrushTitle'],
        key: ('restore', snapId),
        apply: (d, s) {
          final next = d.snapshots.containsKey(snapId) ? d : d.withSnapshot(snapId, snap);
          if (next.localById(id) != null) {
            return next.updateLocal(
              id,
              (l) => l.updateComponent(comp, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
            );
          }
          return next.addLocal(
            LocalAdjustment(
              id: id,
              components: [BrushComponent(id: comp, strokes: [s])],
              effect: const HistoryRestoreEffect(snapId),
            ),
          );
        },
      );
      for (final fit in [false, true]) {
        final h = await harness();
        var doc = docR;
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = LiveBrushIntent(place);
        for (final (n, seed) in [(1, 78), (2, 79)]) {
          final where = 'fit=$fit，第 $n 笔';
          h.notifier.liveArm(intent);
          await h.quiet(what: '选中');
          expect(h.notifier.debugLiveArmed, isTrue, reason: '落笔前照常备会话（$where）');
          expect(await _until(() => h.notifier.debugLiveReady, timeoutMs: 8000), isTrue, reason: '没有备好（$where）');
          final traces = h.notifier.debugTraceFrames;
          final p = h.notifier.liveStart(intent);
          final s = walk(seed, fit ? 1.6 : zoom, id: 's_new$n');
          await paint(h, s, const [1, 6, 14], p, on: doc, where: 'H③（$where）', trace: true);
          expect(h.notifier.debugLiveSession, isNotNull, reason: '开了实时会话（$where）');
          expect(h.state.liveTraces, isEmpty, reason: '涂抹中是真实结果，不是笔迹（$where）');
          expect(h.notifier.debugTraceFrames, traces, reason: '备好了的一笔一帧笔迹都不出（$where）');
          final fin = strokeCommitted(strokePrefix(s, 14));
          final committed = p.apply(doc, fin);
          expect(DocGraphBuilder.build(committed).nodes.whereType<HistoryApplyNode>(), hasLength(1));
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: '提交');
          expect(identical(h.state.shownDoc, committed), isTrue);
          await h.expectLiveShows(committed, 'H③ 松手之后（$where）');
          doc = committed;
        }
        h.notifier.liveArm(null);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('H② 恢复历史画面不生效（快照不在文档里）：照常开会话，每帧 ≡ 冷渲染，松手后 ≡ 提交后的文档', () async {
      final docH = withRestore('h_missing');
      expect(DocGraphBuilder.build(docH).nodes.whereType<HistoryApplyNode>(), isEmpty);
      for (final fit in [false, true]) {
        final where = 'fit=$fit';
        final h = await harness();
        h.setDoc(docH);
        final zoom = fit ? 1.0 : zoomFor(h, docH, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = LiveBrushIntent(placeInto(_local, _comp));
        h.notifier.liveArm(intent);
        await h.quiet(what: '选中');
        expect(h.notifier.debugLiveArmed, isTrue, reason: '落笔前照常备会话（$where）');
        final p = h.notifier.liveStart(intent);
        final s = walk(77, fit ? 1.6 : zoom, id: 's_hr');
        await paint(h, s, const [1, 6, 14], p, on: docH, where: 'H②（$where）', trace: true);
        expect(h.notifier.debugLiveSession, isNotNull, reason: '开了实时会话（$where）');
        expect(h.state.liveTraces, isEmpty, reason: '涂抹中是真实结果，不是笔迹（$where）');
        final fin = strokeCommitted(strokePrefix(s, 14));
        final committed = p.apply(docH, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: '提交');
        expect(identical(h.state.shownDoc, committed), isTrue);
        await h.expectLiveShows(committed, 'H② 松手之后（$where）');
        h.notifier.liveArm(null);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('E② 边缘感知关着（产品的默认）：画进带 refine 的组件、文档里有它时的修饰笔画照常开会话，每帧 ≡ 冷渲染，松手后 ≡ 提交后的文档', () async {
      const tint = ui.Color(0x402196F3);
      final docE = docR.updateLocal(
        _local,
        (l) => l.updateComponent(
          _comp,
          (c) => (c as BrushComponent).withRefine(const EdgeRefine(tolerance: 0.15, edgeStrength: 0.8)),
        ),
      );
      for (final fit in [false, true]) {
        for (final retouch in [false, true]) {
          final where = 'fit=$fit，修饰=$retouch';
          final h = await harness();
          h.setDoc(docE);
          final zoom = fit ? 1.0 : zoomFor(h, docE, 0);
          h.view(zoom);
          await h.quiet(what: '打开');
          final intent = retouch
              ? LiveBrushIntent(placeClone(const Vec2(40, -30)), traceColor: tint)
              : LiveBrushIntent(placeInto(_local, _comp));
          h.notifier.liveArm(intent);
          await h.quiet(what: '选中');
          expect(h.notifier.debugLiveArmed, isTrue, reason: '落笔前照常备会话（$where）');
          final p = h.notifier.liveStart(intent);
          final s = walk(retouch ? 74 : 73, fit ? 1.6 : zoom, id: 's_edge');
          await paint(h, s, const [1, 6, 14], p, on: docE, where: 'E②（$where）', trace: true);
          expect(h.notifier.debugLiveSession, isNotNull, reason: '开了实时会话（$where）');
          expect(h.state.liveTraces, isEmpty, reason: '涂抹中是真实结果，不是笔迹（$where）');
          final fin = strokeCommitted(strokePrefix(s, 14));
          final committed = p.apply(docE, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: '提交');
          expect(identical(h.state.shownDoc, committed), isTrue);
          await h.expectLiveShows(committed, 'E② 松手之后（$where）');
          h.notifier.liveArm(null);
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('S① 污点修复只出笔迹：从落笔留到源点写回之后的画面上屏；搜不到（这一笔离开文档）/ 撤销 / 放弃时马上撤掉', () async {
      const tint = ui.Color(0x402196F3);
      for (final fit in [false, true]) {
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = LiveBrushIntent(placeSpot(), traceColor: tint, traceOnly: true);
        EditDocument withOffset(EditDocument d, NodeId id) => d.replaceRetouchStroke(
          id,
          RetouchStroke(
            stroke: d.retouchStrokes.firstWhere((s) => s.id == id).stroke,
            toolId: 'spotHeal',
            toolVersion: 1,
            data: const SpotHealData(offset: Vec2(46, -31)),
          ),
        );

        // 第一笔：涂抹中是笔迹，不开会话；松手、提交（没有源点的一笔）之后笔迹留着
        var p = h.notifier.liveStart(intent);
        expect(h.notifier.debugLiveSession, isNull, reason: '污点修复不开实时会话（fit=$fit）');
        final s1 = walk(61, fit ? 1.6 : zoom, id: 's_spot1');
        await paint(h, s1, const [1, 6, 14], p, trace: true);
        expect(h.state.liveTraces, hasLength(1), reason: '涂抹中画面上是这一笔的笔迹（fit=$fit）');
        expect(h.state.liveTraces.single.color, tint);
        expect(h.notifier.debugLiveSession, isNull);
        final f1 = strokeCommitted(strokePrefix(s1, 14));
        final pending = p.apply(docR, f1);
        h.notifier.liveCommit(f1);
        h.setDoc(pending);
        await h.quiet(what: '提交（没有源点）');
        // 文档里从松手起就有这一笔，画面上的文档也已经是它——但渲染里跳过了它：笔迹不能收
        expect(identical(h.state.shownDoc, pending), isTrue);
        expect(h.state.liveTraces, hasLength(1), reason: '源点还没有搜到：笔迹留着（fit=$fit）');
        await h.expectShowsCurrent('S① 没有源点的一笔等于不在（fit=$fit）');
        // 搜索期间别的编辑照常出画面，笔迹还在
        final graded = pending.copyWith(develop: pending.develop.copyWith(exposure: pending.develop.exposure + 0.3));
        h.setDoc(graded);
        await h.quiet(what: '搜索期间改曝光');
        expect(identical(h.state.shownDoc, graded), isTrue);
        expect(h.state.liveTraces, hasLength(1), reason: '改了曝光：笔迹还在（fit=$fit）');
        await h.expectShowsCurrent('S① 搜索期间改曝光（fit=$fit）');
        // 源点写回：解析之后的结果上屏的那一次状态更新里收掉
        final resolved = withOffset(graded, f1.id);
        h.setDoc(resolved);
        final sw = Stopwatch()..start();
        while (!identical(h.state.shownDoc, resolved) && sw.elapsedMilliseconds < 30000) {
          expect(h.state.liveTraces, hasLength(1), reason: '解析之后的结果还没上屏：笔迹还在（fit=$fit）');
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
        expect(h.state.liveTraces, isEmpty, reason: '解析之后的结果上屏：同一次更新里收掉（fit=$fit）');
        await h.quiet(what: '源点写回');
        await h.expectShowsCurrent('S① 源点写回之后（fit=$fit）');

        // 第二、三笔连着画：各留各的笔迹；第二笔搜不到（从文档里去掉）→ 它的马上收，第三笔的还在
        p = h.notifier.liveStart(intent);
        final s2 = walk(62, fit ? 1.6 : zoom, id: 's_spot2');
        await paint(h, s2, const [1, 5, 11], p, trace: true);
        final f2 = strokeCommitted(strokePrefix(s2, 11));
        final d2 = p.apply(resolved, f2);
        h.notifier.liveCommit(f2);
        h.setDoc(d2);
        p = h.notifier.liveStart(intent);
        final s3 = walk(63, fit ? 1.6 : zoom, center: const Offset(0.4, 0.6), id: 's_spot3');
        await paint(h, s3, const [1, 5, 11], p, trace: true);
        final f3 = strokeCommitted(strokePrefix(s3, 11));
        final d3 = p.apply(d2, f3);
        h.notifier.liveCommit(f3);
        h.setDoc(d3);
        await h.quiet(what: '两笔都提交了');
        expect(h.state.liveTraces, hasLength(2), reason: '两笔各留各的笔迹（fit=$fit）');
        final d3b = d3.removeRetouchStrokesWhere((s) => s.id == f2.id);
        h.setDoc(d3b);
        await pumpFrame();
        expect(h.state.liveTraces, hasLength(1), reason: '搜不到的那一笔离开了文档：它的笔迹马上收掉（fit=$fit）');
        // 第三笔被撤销：马上收掉
        h.setDoc(resolved);
        await pumpFrame();
        expect(h.state.liveTraces, isEmpty, reason: '撤销：马上收掉（fit=$fit）');
        await h.quiet(what: '撤销');
        await h.expectShowsCurrent('S① 撤销之后（fit=$fit）');

        // 放弃（待定的一笔、指针被取消）
        p = h.notifier.liveStart(intent);
        await paint(h, walk(64, fit ? 1.6 : zoom, id: 's_spot4'), const [1, 6], p, trace: true);
        expect(h.state.liveTraces, hasLength(1));
        h.notifier.liveCancel();
        expect(h.state.liveTraces, isEmpty, reason: '放弃：马上撤掉（fit=$fit）');
        // 搜索出错放弃的那一笔：由解析的那一侧叫着收掉
        p = h.notifier.liveStart(intent);
        final s5 = walk(65, fit ? 1.6 : zoom, id: 's_spot5');
        await paint(h, s5, const [1, 6], p, trace: true);
        final f5 = strokeCommitted(strokePrefix(s5, 6));
        h.notifier.liveCommit(f5);
        h.setDoc(p.apply(resolved, f5));
        await h.quiet(what: '提交第五笔');
        expect(h.state.liveTraces, hasLength(1));
        h.notifier.dropKeptTrace(f5.id);
        expect(h.state.liveTraces, isEmpty);
        await h.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('R⑯ 松手时还没有真实结果：照常提交，笔迹留到画面上的文档包含这一笔修饰笔画；放弃马上撤掉', () async {
      addTearDown(() => LiveSession.debugBeforePrepare = null);
      for (final fit in [false, true]) {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        // 备的那一步卡住：会话开着、规范空间的检查点不在缓存里（清过）
        var gate = Completer<void>();
        LiveSession.debugBeforePrepare = () => gate.future;
        h.container.read(renderCacheProvider).clear();
        // 修饰工具的笔迹带着自己的颜色（overlay 给的：主题色 25%）；涂抹中和松手后留着的都是它
        const tint = ui.Color(0x402196F3);
        final intent = LiveBrushIntent(placeClone(const Vec2(38, -22)), traceColor: tint);
        var p = h.notifier.liveStart(intent);
        final s1 = walk(52, fit ? 1.6 : zoom, id: 's_kept');
        await paint(h, s1, const [1, 6, 14], p, trace: true);
        expect(h.state.liveTraces, hasLength(1), reason: '没备好：画面上是这一笔的笔迹（fit=$fit）');
        expect(h.state.liveTraces.single.color, tint, reason: '笔迹的颜色是放法那一侧给的（fit=$fit）');
        final f1 = strokeCommitted(strokePrefix(s1, 14));
        final d1 = p.apply(docR, f1);
        h.notifier.liveCommit(f1);
        expect(h.state.liveTraces, hasLength(1), reason: '松手时没有真实结果：笔迹留着（fit=$fit）');
        expect(h.state.liveTraces.single.color, tint);
        h.setDoc(d1);
        gate.complete();
        // 按笔画的 id 认（修饰层里的也算）：画面上的文档还没有这一笔时笔迹一直在，包含它的那一次状态更新里撤掉
        final sw = Stopwatch()..start();
        while (!identical(h.state.shownDoc, d1) && sw.elapsedMilliseconds < 30000) {
          expect(h.state.liveTraces, hasLength(1), reason: '画面上的文档还没有这一笔：笔迹还在（fit=$fit）');
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
        expect(h.state.liveTraces, isEmpty, reason: '画面上的文档包含了这一笔：同一次更新里撤掉（fit=$fit）');
        await h.quiet(what: '提交');
        await h.expectShowsCurrent('R⑯ 提交之后（fit=$fit）');

        gate = Completer<void>();
        h.container.read(renderCacheProvider).clear();
        p = h.notifier.liveStart(intent);
        await paint(h, walk(53, fit ? 1.6 : zoom, id: 's_gone'), const [1, 6], p, trace: true);
        expect(h.state.liveTraces, hasLength(1));
        h.notifier.liveCancel();
        expect(h.state.liveTraces, isEmpty, reason: '放弃：马上撤掉（fit=$fit）');
        gate.complete();
        await h.quiet(what: '放弃');
        await h.expectShowsCurrent('R⑯ 放弃之后（fit=$fit）');
        await h.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('R⑱ 涂抹中全尺寸的像素才挂上：会话按有像素重开；之后每帧 ≡ 冷渲染，松手照常晋升', () async {
      final px = SourcePixels.copyOf(await pixelsOf(image), _w, _h);
      final level = await pyramidLevelFromPixels(await loadShaderRegistry(), px, 1);
      SourcePixels.attach(level, null);
      final h = await ViewportHarness.create(
        image: level,
        display: _display,
        idleEdge: 260,
        draggingEdge: 70,
        fullSource: false,
      );
      addTearDown(() async {
        await h.dispose();
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final d0 = sampleDocs(_w, _h)['crop']!.copyWith(develop: docR.develop, locals: docR.locals, retouch: docR.retouch, snapshots: docR.snapshots);
      h.setDoc(d0);
      h.view(1);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeClone(const Vec2(50, 35)));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p = h.notifier.liveStart(intent);
      final s = walk(71, 1.6);
      await paint(h, s, const [3, 12, 25], p, on: d0, where: 'R⑱ 像素到之前');
      final first = h.notifier.debugLiveSession;
      expect(first, isNotNull);
      SourcePixels.attach(level, px);
      h.setFullSource(true);
      final unpromoted = LiveSession.debugUnpromoted;
      await paint(h, s, const [40, 60], p, on: d0, where: 'R⑱ 像素到之后');
      expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: '像素到了：原来的会话是按没有像素开的，要重开');
      final fin = strokeCommitted(s);
      final committed = p.apply(d0, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      expect(LiveSession.debugUnpromoted, unpromoted, reason: '重开的会话是按有像素开的：照常晋升');
      await h.expectShowsCurrent('R⑱ 提交后');
    });

    test('R⑳ 第一帧之前就松手（点一下）：备好了照常晋升、一个节点都不执行；没备好留着笔迹、照常提交', () async {
      LiveSession.debugWaitForCoverage = false;
      // 备好了
      var h = await harness(attach: false);
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeClone(const Vec2(33, 27)));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      expect(h.notifier.debugLiveReady, isTrue);
      var p = h.notifier.liveStart(intent);
      var part = strokePrefix(walk(73, zoom, id: 's_tap2'), 2);
      feed(h, part);
      var fin = strokeCommitted(part);
      var d1 = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, isEmpty, reason: '备好的笔不留笔迹');
      final ex = h.notifier.debugExecutor!;
      h.setDoc(d1);
      await _until(() => h.notifier.debugLastPromotionMs != null);
      final runs = Map.of(ex.debugNodeRuns);
      await h.quiet(what: '提交');
      expect(h.notifier.debugLastPromotionMs, isNotNull, reason: '备好的笔照常晋升');
      expect(ex.debugNodeRuns, runs, reason: '晋升之后提交后的文档全部命中');
      await h.expectLiveShows(d1, 'R⑳ 备好，提交后');
      await h.dispose();

      // 没备好（规范空间的检查点不在缓存里）
      h = await harness();
      h.setDoc(docR);
      h.view(zoom);
      await h.quiet(what: '打开');
      h.container.read(renderCacheProvider).clear();
      h.notifier.liveArm(null);
      await h.quiet(what: '收起');
      final promoted = h.notifier.debugLastPromotionMs;
      p = h.notifier.liveStart(intent);
      part = strokePrefix(walk(74, zoom, id: 's_tap3'), 2);
      feed(h, part);
      fin = strokeCommitted(part);
      d1 = p.apply(docR, fin);
      h.notifier.liveCommit(fin);
      expect(h.state.liveTraces, hasLength(1), reason: '松手那一刻起画面上就有这一笔的笔迹');
      h.setDoc(d1);
      await h.quiet(what: '提交');
      expect(h.notifier.debugLastPromotionMs, promoted, reason: '没备好的笔不晋升');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('R⑳ 没备好，提交后');
    }, timeout: const Timeout(Duration(minutes: 3)));

    // ── 修复（7c 第二个会话）：结果不逐帧。落笔先出笔迹；会话把到目前为止的整笔算完一次、画面换上一次（≡ 那个前缀的
    //    冷渲染），笔迹只画那次结果之后新加的那一段；松手时会话算最后一次、晋升，这期间画面上是「上一次的结果 +
    //    末尾的笔迹」 ──
    const tint = ui.Color(0x402196F3);
    LiveBrushIntent healIntent(Vec2 offset) =>
        LiveBrushIntent(placeHeal(offset), lags: true, retouchReach: 24, traceColor: tint);

    /// 每一次更新算完补丁之后、出图之前停在这里（[LiveSession.debugBeforeRender]）：返回各次的闸
    List<Completer<void>> gateUpdates() {
      final gates = <Completer<void>>[];
      LiveSession.debugBeforeRender = () {
        final c = Completer<void>();
        gates.add(c);
        return c.future;
      };
      addTearDown(() {
        LiveSession.debugBeforeRender = null;
        for (final c in gates) {
          if (!c.isCompleted) c.complete();
        }
      });
      return gates;
    }

    Future<void> pumpUntil(bool Function() ok, String what) async {
      final sw = Stopwatch()..start();
      while (!ok()) {
        if (sw.elapsedMilliseconds > 30000) fail('30 s 内没有等到：$what');
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    }

    for (final fit in [false, true]) {
      test('H① 修复：提前备好；落笔先出笔迹，结果算完一次换一次（≡ 那个前缀的冷渲染），笔迹只剩结果之后新加的那一段；'
          '追上之后松手：一个节点都不执行，下一笔直接备好（fit=$fit）', () async {
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = healIntent(const Vec2(40, -25));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        expect(h.notifier.debugLiveReady, isTrue, reason: '空闲时规范空间的检查点（算上膜的外圈）备好了');
        final armed = h.notifier.debugLiveSession!;
        expect(armed.lags, isTrue);
        expect(armed.debugCanonPinned, isTrue);
        final p = h.notifier.liveStart(intent);
        expect(identical(h.notifier.debugLiveSession, armed), isTrue, reason: '落笔时不应该重开会话');
        final s = walk(81, fit ? 1.6 : zoom);
        bool real() => fit ? h.state.liveBase != null : h.state.liveTiles.isNotEmpty;

        final gates = gateUpdates();
        // 第一次结果出来之前：画面上是整笔的笔迹，备好的会话也一样（第一次结果要几十到上百毫秒）
        feed(h, strokePrefix(s, 3));
        await pumpUntil(() => gates.length == 1, '第一次更新开始');
        expect(h.state.liveTraces, hasLength(1));
        expect(h.state.liveTraces.single.from, 0);
        expect(h.state.liveTraces.single.color, tint);
        expect(real(), isFalse);
        // 这一次还在算的时候来了新的点：笔迹跟着变长，不等它
        feed(h, strokePrefix(s, 9));
        await pumpFrame();
        expect(h.state.liveTraces.single.points, hasLength(9));
        expect(h.state.liveTraces.single.from, 0);
        // 第一次算完：结果换上（3 个点的），同一次状态更新里笔迹只剩它之后的那一段（从结果的最后一个点画起）
        gates[0].complete();
        await pumpUntil(() => gates.length == 2, '第二次更新开始');
        expect(real(), isTrue);
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 3)), 'H① 第一次结果（fit=$fit）');
        expect(h.state.liveTraces.single.from, 2);
        expect(h.state.liveTraces.single.points, hasLength(9));
        // 第二次算的是最新的点（9 个），不是一个一个补
        feed(h, strokePrefix(s, 14));
        await pumpFrame();
        expect(h.state.liveTraces.single.from, 2);
        expect(h.state.liveTraces.single.points, hasLength(14));
        gates[1].complete();
        await pumpUntil(() => gates.length == 3, '第三次更新开始');
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 9)), 'H① 第二次结果（fit=$fit）');
        expect(h.state.liveTraces.single.from, 8);
        LiveSession.debugBeforeRender = null;
        gates[2].complete();
        await h.liveFrame();
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 14)), 'H① 第三次结果（fit=$fit）');
        expect(h.state.liveTraces, isEmpty, reason: '结果追上了最后一个点：没有笔迹');
        expect(armed.debugHealUpdates, 3, reason: '三次更新，各把整笔重算一次');

        // 之后每次更新 ≡ 那个前缀的冷渲染
        await paint(h, s, const [23, 37, 60], p, on: docR, where: 'H①（fit=$fit）', trace: true);
        expect(h.state.liveTraces, isEmpty);
        expect(armed.debugFullTargets, 0);

        final ex = h.notifier.debugExecutor!;
        final runs = Map.of(ex.debugNodeRuns);
        final patches = ex.debugPatchesComputed, membranes = ex.debugMembranesComputed, live = ex.debugLiveMembranes;
        final fin = strokeCommitted(s);
        final committed = p.apply(docR, fin);
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, isEmpty, reason: '松手时结果已经追上：画面上就是真实结果');
        h.setDoc(committed);
        await h.quiet(what: '提交');
        expect(real(), isFalse);
        fit ? await h.expectShowsCurrent('H① 提交后（fit）') : await h.expectLiveShows(committed, 'H① 提交后');
        expect(ex.debugNodeRuns, runs, reason: '提交后的画面、接着备的会话都应该全部命中（fit=$fit）');
        expect(ex.debugPatchesComputed, patches, reason: '补丁松手时按提交后的键存回去了');
        expect(ex.debugMembranesComputed, membranes, reason: '膜也是');
        expect(ex.debugLiveMembranes, live, reason: '松手时结果已经追上：不再算一次');
        expect(h.notifier.debugLiveReady, isTrue, reason: '提交之后按新的文档又备好了');
        // 之后改调色：这一笔的补丁和膜都在缓存里，不重算
        h.setDoc(committed.copyWith(develop: committed.develop.copyWith(exposure: committed.develop.exposure + 0.2)));
        await h.quiet(what: '改调色');
        expect(ex.debugPatchesComputed, patches, reason: '改调色不该重算修复的补丁（fit=$fit）');
        expect(ex.debugMembranesComputed, membranes);
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('H② 修复，结果还差一截时松手：画面上留着「上一次的结果 + 末尾的笔迹」，会话算最后一次、晋升，'
          '晋升换上的那一次状态更新里笔迹撤掉；提交进文档、下一笔落下都不撤它（fit=$fit）', () async {
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = healIntent(const Vec2(-30, 35));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        final p = h.notifier.liveStart(intent);
        final s = walk(82, fit ? 1.6 : zoom, id: 's_behind');
        await paint(h, s, const [6], p, on: docR, where: 'H②（fit=$fit）', trace: true);
        final gates = gateUpdates();
        feed(h, strokePrefix(s, 30));
        await pumpUntil(() => gates.length == 1, '第二次更新开始');
        feed(h, strokePrefix(s, 60));
        await pumpFrame();
        expect(h.state.liveTraces.single.from, 5);
        // 松手：第二次更新还在算
        final promoted = h.notifier.debugLastPromotionMs;
        final fin = strokeCommitted(s);
        final committed = p.apply(docR, fin);
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, hasLength(1), reason: '末尾的笔迹留着');
        expect(h.state.liveTraces.single.from, 5);
        expect(h.state.liveTraces.single.points, hasLength(60));
        await h.expectLiveShows(p.apply(docR, strokePrefix(s, 6)), 'H② 松手那一刻（fit=$fit）');
        h.setDoc(committed);
        await pumpFrame();
        expect(h.state.liveTraces, hasLength(1), reason: '提交进文档不撤它');
        // 下一笔这时落下（上一笔还在晋升）：上一笔的笔迹还在，另有这一笔自己的
        final p2 = h.notifier.liveStart(intent);
        final s2 = walk(83, fit ? 1.6 : zoom, id: 's_next');
        feed(h, strokePrefix(s2, 4));
        await pumpFrame();
        expect(h.state.liveTraces, hasLength(2));
        // 放行：在算的那一次、松手时补的最后一次、之后下一笔的各次
        LiveSession.debugBeforeRender = null;
        var without = 0;
        final sw = Stopwatch()..start();
        bool has(EditDocument? d) => d != null && d.retouchStrokes.any((r) => r.id == fin.id);
        while (h.notifier.debugLastPromotionMs == promoted && sw.elapsedMilliseconds < 30000) {
          for (final c in gates) {
            if (!c.isCompleted) c.complete();
          }
          // 晋升出来之前：上一笔在画面上一直有东西（结果 + 末尾的笔迹）
          if (!h.state.liveTraces.any((t) => t.points.length == 60) && !has(h.state.shownDoc)) without++;
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        expect(h.notifier.debugLastPromotionMs, isNot(promoted), reason: '结果不逐帧的笔松手时照常晋升（fit=$fit）');
        expect(without, 0, reason: '晋升出来之前上一笔的笔迹不能先没了（fit=$fit）');
        expect(h.state.liveTraces.where((t) => t.points.length == 60), isEmpty, reason: '晋升换上的同一次更新里撤掉');
        // 下一笔接着画完
        await paint(h, s2, const [20, 60], p2, on: committed, where: 'H② 下一笔（fit=$fit）', trace: true);
        final fin2 = strokeCommitted(s2);
        final d2 = p2.apply(committed, fin2);
        h.notifier.liveCommit(fin2);
        h.setDoc(d2);
        await h.quiet(what: '提交第二笔');
        expect(h.state.liveTraces, isEmpty);
        fit ? await h.expectShowsCurrent('H② 两笔之后（fit）') : await h.expectLiveShows(d2, 'H② 两笔之后');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('H③ 修复，松手那一刻的几种情形：第一帧之前就松手（会话备好：晋升，笔迹留到晋升出来）、会话还在备料时松手'
          '（留着笔迹、照常提交、不晋升）、只点一下（fit=$fit）', () async {
        LiveSession.debugWaitForCoverage = false;
        addTearDown(() => LiveSession.debugBeforePrepare = null);
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = healIntent(const Vec2(36, 22));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        expect(h.notifier.debugLiveReady, isTrue);
        // ① 第一帧之前就松手，会话备好了：走晋升；这期间整笔的笔迹在画面上
        var p = h.notifier.liveStart(intent);
        var part = strokePrefix(walk(84, fit ? 1.6 : zoom, id: 's_h_tap'), 1);
        feed(h, part);
        var fin = strokeCommitted(part);
        var d1 = p.apply(docR, fin);
        var promoted = h.notifier.debugLastPromotionMs;
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, hasLength(1), reason: '松手那一刻起画面上就有这一笔的笔迹（fit=$fit）');
        h.setDoc(d1);
        await h.quiet(what: '点一下');
        expect(h.notifier.debugLastPromotionMs, isNot(promoted), reason: '备好的会话：照常晋升（fit=$fit）');
        expect(h.state.liveTraces, isEmpty);
        fit ? await h.expectShowsCurrent('H③ 点一下（fit）') : await h.expectLiveShows(d1, 'H③ 点一下');

        // ② 会话还在备料时松手：留着笔迹，照常提交，不在晋升里现备。备好的那个会话先收掉、缓存清掉：这一笔落笔时
        //    现开，规范空间的检查点不在缓存里，备的那一步卡住
        h.notifier.liveArm(null);
        await h.quiet(what: '收起');
        var gate = Completer<void>();
        LiveSession.debugBeforePrepare = () => gate.future;
        h.container.read(renderCacheProvider).clear();
        p = h.notifier.liveStart(intent);
        final s = walk(85, fit ? 1.6 : zoom, id: 's_h_prep');
        await paint(h, s, const [1, 8, 20], p, trace: true);
        expect(h.state.liveTraces, hasLength(1), reason: '没备好：整笔的笔迹（fit=$fit）');
        expect(h.state.liveTraces.single.from, 0);
        fin = strokeCommitted(strokePrefix(s, 20));
        final d2 = p.apply(d1, fin);
        promoted = h.notifier.debugLastPromotionMs;
        h.notifier.liveCommit(fin);
        expect(h.state.liveTraces, hasLength(1));
        h.setDoc(d2);
        gate.complete();
        final sw = Stopwatch()..start();
        while (!identical(h.state.shownDoc, d2) && sw.elapsedMilliseconds < 30000) {
          expect(h.state.liveTraces, hasLength(1), reason: '画面上的文档还没有这一笔：笔迹还在（fit=$fit）');
          await pumpFrame();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
        expect(h.state.liveTraces, isEmpty);
        await h.quiet(what: '备料时松手');
        expect(h.notifier.debugLastPromotionMs, promoted, reason: '没备好的笔不晋升（fit=$fit）');
        fit ? await h.expectShowsCurrent('H③ 备料时松手（fit）') : await h.expectLiveShows(d2, 'H③ 备料时松手');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('H④ 修复，一次计算还在途中时放弃 / 指针取消：画面回到落笔前，缓存里没有多出东西；提交后立刻撤销：没有残留'
          '（fit=$fit）', () async {
        final h = await harness(attach: fit);
        h.setDoc(docR);
        final zoom = fit ? 1.0 : zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = healIntent(const Vec2(28, -40));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        final cache = h.container.read(renderCacheProvider);
        final entries = cache.length;
        final gates = gateUpdates();
        h.notifier.liveStart(intent);
        final s = walk(86, fit ? 1.6 : zoom, id: 's_h_gone');
        feed(h, strokePrefix(s, 12));
        await pumpUntil(() => gates.length == 1, '第一次更新开始');
        expect(h.state.liveTraces, hasLength(1));
        // 膜和补丁已经算完、正要出图：放弃
        h.notifier.liveCancel();
        expect(h.state.liveTraces, isEmpty, reason: '放弃：笔迹马上撤掉（fit=$fit）');
        gates[0].complete();
        LiveSession.debugBeforeRender = null;
        await h.quiet(what: '放弃');
        expect(h.state.liveTiles, isEmpty);
        expect(h.state.liveBase, isNull);
        expect(cache.length, entries, reason: '放弃的一笔什么都不进缓存（fit=$fit）');
        fit ? await h.expectShowsCurrent('H④ 放弃之后（fit）') : await h.expectLiveShows(docR, 'H④ 放弃之后');

        // 提交后立刻撤销（预览区两次文档变化都看到了）
        final p = h.notifier.liveStart(intent);
        final s2 = walk(87, fit ? 1.6 : zoom, id: 's_h_undo');
        await paint(h, s2, const [5, 30], p, on: docR, where: 'H④（fit=$fit）', trace: true);
        final fin = strokeCommitted(strokePrefix(s2, 30));
        h.notifier.liveCommit(fin);
        h.setDoc(p.apply(docR, fin));
        await pumpFrame();
        h.setDoc(docR);
        await h.quiet(what: '撤销');
        expect(h.state.liveTraces, isEmpty);
        expect(h.state.liveTiles, isEmpty);
        fit ? await h.expectShowsCurrent('H④ 撤销之后（fit）') : await h.expectLiveShows(docR, 'H④ 撤销之后');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    for (final fails in [false, true]) {
      test('H② 修复，平滑的一笔（点从采样器来）：出过一次结果之后松手，补的点和提交紧挨着，留着的笔迹到指针那里'
          '${fails ? '；晋升出错时换上的整笔的笔迹也到' : ''}', () async {
        final h = await harness();
        h.setDoc(docR);
        final zoom = zoomFor(h, docR, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = healIntent(const Vec2(-30, 35));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        final p = h.notifier.liveStart(intent);
        final path = walk(88, zoom, id: 's_h_smooth');
        final k = _w / _display.width;
        final sampler = StrokeInputSampler(
          toCanonical: (d) => Vec2(d.dx * k, d.dy * k),
          smoother: StrokeSmoother.of(0.5, zoom),
        );
        void hand() => h.notifier.liveUpdate(
          path.copyWith(points: sampler.points),
          display: sampler.displayOffsets,
          displayWidth: 2 * path.radius / k,
        );
        late Offset at;
        void move(int i) {
          at = Offset(path.points[i].x / k, path.points[i].y / k);
          final t = Duration(milliseconds: 1000 + 8 * i);
          const pen = PointerDeviceKind.stylus;
          sampler.add(
            i == 0
                ? PointerDownEvent(kind: pen, position: at, timeStamp: t, pressure: 0.5, pressureMin: 0, pressureMax: 1)
                : PointerMoveEvent(kind: pen, position: at, timeStamp: t, pressure: 0.5, pressureMin: 0, pressureMax: 1),
          );
          hand();
        }

        for (var i = 0; i < 6; i++) {
          move(i);
        }
        await h.liveFrame();
        await h.expectLiveShows(p.apply(docR, path.copyWith(points: sampler.points)), 'H② 平滑 前 6 个点');
        final gates = gateUpdates();
        for (var i = 6; i < 30; i++) {
          move(i);
        }
        await pumpUntil(() => gates.isNotEmpty, '第二次更新开始');
        expect((h.state.liveTraces.single.points.last - at).distance, greaterThan(1 / zoom), reason: '涂抹中到笔尖');

        // 抬起：补一个点、交上去、提交，中间没有一帧
        expect(sampler.finish(const Duration(milliseconds: 1500)), isTrue);
        hand();
        final fin = path.copyWith(points: sampler.toStrokePoints());
        final committed = p.apply(docR, fin);
        final promoted = h.notifier.debugLastPromotionMs;
        h.notifier.liveCommit(fin);
        final kept = h.state.liveTraces.single;
        expect(kept.from, 5);
        expect(kept.points, hasLength(31));
        expect(kept.points.last, offsetMoreOrLessEquals(at, epsilon: 1e-4));
        if (fails) {
          LiveSession.debugBeforeRender = () async => throw StateError('测试：晋升出错');
          for (final c in gates) {
            if (!c.isCompleted) c.complete();
          }
          await pumpUntil(() => h.state.liveTraces.any((t) => t.from == 0), '换成整笔的笔迹');
          expect(h.state.liveTraces.single.points, hasLength(31));
          expect(h.state.liveTraces.single.points.last, offsetMoreOrLessEquals(at, epsilon: 1e-4));
          expect(h.notifier.debugLastPromotionMs, promoted);
          LiveSession.debugBeforeRender = null;
          h.setDoc(committed);
        } else {
          h.setDoc(committed);
          LiveSession.debugBeforeRender = null;
          for (final c in gates) {
            if (!c.isCompleted) c.complete();
          }
          await pumpUntil(() => h.notifier.debugLastPromotionMs != promoted, '照常晋升');
        }
        await h.quiet(what: '提交');
        expect(h.state.liveTraces, isEmpty);
        await h.expectLiveShows(committed, 'H② 平滑 提交后');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('H⑤ 修复，涂抹中视口变了：平移到别处、缩小到只剩基层，停稳之后按新的目标接着出（先是整笔的笔迹）', () async {
      final h = await harness();
      h.setDoc(docR);
      final zoom = zoomFor(h, docR, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final p = h.notifier.liveStart(healIntent(const Vec2(45, 30)));
      const wide = ui.Rect.fromLTRB(_w * 0.3, _h * 0.3, _w * 0.8, _h * 0.7);
      final s = walkStroke(88, const Vec2(_w * 0.5, _h * 0.5), within: wide, radius: 7, step: 5, points: 70);
      await paint(h, s, const [1, 12, 30], p, on: docR, where: 'H⑤ 之前', trace: true);
      final first = h.notifier.debugLiveSession;
      h.view(zoom, const Offset(0.62, 0.55));
      expect(await _until(() => !identical(h.notifier.debugLiveSession, first) && h.notifier.debugLiveSession != null), isTrue);
      await h.quiet(what: '平移', stroking: true);
      await h.liveFrame();
      await h.expectLiveShows(p.apply(docR, strokePrefix(s, 30)), 'H⑤ 平移之后');
      expect(h.state.liveTraces, isEmpty, reason: '新的会话的结果追上了：没有笔迹');
      await paint(h, s, const [41, 52], p, on: docR, where: 'H⑤ 平移之后', trace: true);
      h.view(1);
      final second = h.notifier.debugLiveSession;
      expect(await _until(() => !identical(h.notifier.debugLiveSession, second) && h.notifier.debugLiveSession != null), isTrue);
      await h.liveFrame();
      expect(await _until(() => h.state.liveBase != null), isTrue);
      await paint(h, s, const [61, 70], p, trace: true);
      final part = p.apply(docR, strokePrefix(s, 70));
      final baseLod = h.notifier.baseLodFor(docR, dragging: false);
      expect(
        ViewportHarness.samePixels(await pixelsOf(h.state.liveBase!), await h.coldWhole(part, baseLod)),
        isTrue,
        reason: 'H⑤ 缩小之后实时的基层与冷渲染不同',
      );
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(docR, fin));
      await h.quiet(what: '提交');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('H⑤ 提交后');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('H⑥ 修复，涂抹中全尺寸的像素才挂上：会话按有像素重开；之后每次更新 ≡ 冷渲染，松手照常晋升', () async {
      final px = SourcePixels.copyOf(await pixelsOf(image), _w, _h);
      final level = await pyramidLevelFromPixels(await loadShaderRegistry(), px, 1);
      SourcePixels.attach(level, null);
      final h = await ViewportHarness.create(
        image: level,
        display: _display,
        idleEdge: 260,
        draggingEdge: 70,
        fullSource: false,
      );
      addTearDown(() async {
        await h.dispose();
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final d0 = sampleDocs(_w, _h)['crop']!.copyWith(develop: docR.develop, locals: docR.locals, retouch: docR.retouch, snapshots: docR.snapshots);
      h.setDoc(d0);
      h.view(1);
      await h.quiet(what: '打开');
      final intent = healIntent(const Vec2(50, 35));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p = h.notifier.liveStart(intent);
      final s = walk(89, 1.6);
      await paint(h, s, const [3, 12, 25], p, on: d0, where: 'H⑥ 像素到之前', trace: true);
      final first = h.notifier.debugLiveSession;
      expect(first, isNotNull);
      SourcePixels.attach(level, px);
      h.setFullSource(true);
      final unpromoted = LiveSession.debugUnpromoted;
      await paint(h, s, const [40, 60], p, on: d0, where: 'H⑥ 像素到之后', trace: true);
      expect(identical(h.notifier.debugLiveSession, first), isFalse, reason: '像素到了：原来的会话是按没有像素开的，要重开');
      final fin = strokeCommitted(s);
      final committed = p.apply(d0, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      expect(LiveSession.debugUnpromoted, unpromoted, reason: '重开的会话是按有像素开的：照常晋升');
      expect(h.state.liveTraces, isEmpty);
      await h.expectShowsCurrent('H⑥ 提交后');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('R㉑ 修饰层关着：这一笔不影响画面，不出实时的图，提交后画面不变', () async {
      final hidden = docR.copyWith(
        retouch: RetouchStack(layers: [for (final l in docR.retouch.layers) l.copyWith(enabled: false)]),
      );
      final h = await harness();
      h.setDoc(hidden);
      final zoom = zoomFor(h, hidden, 0);
      h.view(zoom);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeClone(const Vec2(40, 10)));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p = h.notifier.liveStart(intent);
      final s = walk(75, zoom);
      await paint(h, s, const [1, 20, 60], p);
      expect(h.state.liveTiles, isEmpty);
      expect(h.state.liveBase, isNull);
      final fin = strokeCommitted(s);
      h.notifier.liveCommit(fin);
      h.setDoc(p.apply(hidden, fin));
      await h.quiet(what: '提交');
      await h.expectShowsCurrent('R㉑ 提交后');
    });
  });

  test('⑫′ 涂抹中 / 晋升中换图：实时的画面撤掉、调度器里没有任务、之后还能画、没有泄漏', () async {
    addTearDown(() => ViewportRenderNotifier.debugBeforePromote = null);
    // 先跑一遍：进程里共用、不释放的东西不算泄漏
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(doc);
    warm.view(2);
    await warm.quiet(what: '预热');
    await warm.dispose();

    final live = LiveImages();
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns, sessions0 = DocRenderExecutor.debugLiveSessions;
    for (final ending in ['涂抹中', '晋升中']) {
      for (final fit in [false, true]) {
        final where = '$ending（fit=$fit）';
        final h = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
        await h.container.read(activeFilePathProvider.notifier).set('a.jpg');
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        final intent = LiveBrushIntent(placeInto(_local, _comp));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        final p = h.notifier.liveStart(intent);
        final s = walk(76, fit ? 1.6 : zoom, id: 's_switch');
        await paint(h, s, const [1, 20, 50], p);
        expect(fit ? h.state.liveBase != null : h.state.liveTiles.isNotEmpty, isTrue, reason: where);
        var now = doc;
        final gate = Completer<void>();
        if (ending == '晋升中') {
          ViewportRenderNotifier.debugBeforePromote = () => gate.future;
          final fin = strokeCommitted(strokePrefix(s, 50));
          now = p.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(now);
          await pumpFrame();
          expect(
            fit ? h.state.liveBase != null : h.state.liveTiles.isNotEmpty,
            isTrue,
            reason: '$where：晋升中这一笔还在画面上',
          );
        }
        // 换图（这个夹具里源图和文档还是原来的：只看 `_liveReset` 收不收得干净）
        await h.container.read(activeFilePathProvider.notifier).set('b.jpg');
        await pumpFrame();
        expect(h.state.liveTiles, isEmpty, reason: '$where：换图之后还留着上一张图的实时 tile');
        expect(h.state.liveBase, isNull, reason: '$where：换图之后还留着上一张图的实时基层');
        if (ending == '晋升中') {
          gate.complete();
          ViewportRenderNotifier.debugBeforePromote = null;
        }
        // app 里新的图的源图、文档到了会重画；这个夹具里它们没有变，由这里代劳（重新挂基层、文档改一点调色）
        h.notifier
          ..detachBase()
          ..attachBase();
        now = now.copyWith(develop: now.develop.copyWith(exposure: now.develop.exposure + 0.05));
        h.setDoc(now);
        await h.quiet(what: '换图之后 $where');
        expect(h.state.liveTiles, isEmpty, reason: '$where：上一张图的晋升不该换进画面');
        expect(h.state.liveBase, isNull, reason: '$where：上一张图的晋升不该换进画面');
        await h.expectShowsCurrent('⑫′ 换图之后 $where');
        // 之后照常画一笔
        h.notifier.liveArm(intent);
        await h.quiet(what: '再备会话');
        final p2 = h.notifier.liveStart(intent);
        final s2 = walk(77, fit ? 1.6 : zoom, id: 's_after');
        await paint(h, s2, const [30], p2, on: now, where: '⑫′ 换图之后再画 $where');
        h.notifier.liveCancel();
        await h.quiet(what: '收场');
        final scheduler = h.scheduler;
        final cache = h.container.read(renderCacheProvider);
        await h.dispose();
        for (var i = 0; i < 2000 && DocRenderExecutor.debugLiveRuns != runs0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(DocRenderExecutor.debugLiveRuns, runs0, reason: '$where：还有没结束的渲染');
        cache.clear();
        expect(DocRenderExecutor.debugLiveSessions, sessions0, reason: '$where：还有没结束的会话');
        expect(scheduler.debugActiveTasks, 0, reason: '$where：调度器里还有任务');
        for (var i = 0; i < 3; i++) {
          await pumpFrame();
        }
        for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await live.settle();
        expect(live.count, 0, reason: '$where：还有 ${live.count} 个图句柄没有释放 ${live.describe()}');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  // ── 蒙版提示（7d：由视口渲染；涂抹中蒙版那一侧的会话按可见的 tile 做目标，适应窗口时是整图）──
  group('蒙版提示（7d）', () {
    for (final fit in [false, true]) {
      test('M① 每帧 ≡「文档 + 前缀」的 maskView 冷渲染；松手晋升，提交后一个节点都不执行（fit=$fit）', () async {
        // 放大时不挂基层：被 tile 盖住的基层、整图的蒙版提示会在空闲之后重画（那是另一层的渲染），这里只数 tile 的
        final h = await harness(attach: fit);
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        h.notifier.showMask(_local);
        await h.quiet(what: '打开');
        await h.expectMaskShows(doc, _local, 'M① 落笔前（fit=$fit）');
        if (!fit) expect(h.state.maskTiles, isNotEmpty, reason: '放大时蒙版提示按 tile 出');
        final p = placeInto(_local, _comp);
        final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        h.notifier.liveStart(intent);
        final s = walk(41, fit ? 1.6 : zoom, id: 's_mask1');
        for (final n in frames) {
          final part = strokePrefix(s, n);
          h.notifier.liveUpdate(part);
          await h.liveFrame();
          await h.expectMaskShows(p.apply(doc, part), _local, 'M① 前 $n 个点（fit=$fit）');
        }
        final ex = h.notifier.debugExecutor!;
        final runs = Map.of(ex.debugNodeRuns);
        final fin = strokeCommitted(s);
        final committed = p.apply(doc, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: '提交');
        fit ? await h.expectShowsCurrent('M① 提交后（fit=$fit）') : await h.expectLiveShows(committed, 'M① 提交后');
        await h.expectMaskShows(committed, _local, 'M① 提交后（fit=$fit）');
        expect(h.state.liveMaskTiles, isEmpty);
        expect(h.state.liveMask, isNull);
        expect(ex.debugNodeRuns, runs, reason: '提交后的效果、蒙版提示都应该全部命中（fit=$fit）');
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('M② 点一下就松手、放弃（指针被取消也是这一条）：蒙版提示 ≡ 冷渲染（fit=$fit）', () async {
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        h.notifier.showMask(_local);
        final p = placeInto(_local, _comp);
        final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
        h.notifier.liveArm(intent);
        await h.quiet(what: '备会话');
        // 点一下：一个点
        h.notifier.liveStart(intent);
        final dot = strokePrefix(walk(42, fit ? 1.6 : zoom, id: 's_dot'), 1);
        h.notifier.liveUpdate(dot);
        await h.liveFrame();
        await h.expectMaskShows(p.apply(doc, dot), _local, 'M② 点一下（fit=$fit）');
        final fin = strokeCommitted(dot);
        final committed = p.apply(doc, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(committed);
        await h.quiet(what: '提交');
        await h.expectMaskShows(committed, _local, 'M② 点一下松手（fit=$fit）');
        // 放弃：回到落笔前的那几张
        h.notifier.liveStart(intent);
        final s = walk(43, fit ? 1.6 : zoom, id: 's_gone');
        for (final n in const [3, 20]) {
          h.notifier.liveUpdate(strokePrefix(s, n));
          await h.liveFrame();
        }
        await h.expectMaskShows(p.apply(committed, strokePrefix(s, 20)), _local, 'M② 放弃之前（fit=$fit）');
        h.notifier.liveCancel();
        await pumpFrame();
        await h.expectMaskShows(committed, _local, 'M② 放弃之后马上（fit=$fit）');
        await h.quiet(what: '放弃');
        await h.expectMaskShows(committed, _local, 'M② 放弃之后（fit=$fit）');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('M③ 涂抹中视口变了（平移、缩放）：会话按新的目标另开，之后每帧 ≡ 冷渲染，松手照常', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      final p = placeInto(_local, _comp);
      final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      h.notifier.liveStart(intent);
      final s = walk(44, zoom, id: 's_move');
      for (final n in const [5, 20]) {
        h.notifier.liveUpdate(strokePrefix(s, n));
        await h.liveFrame();
      }
      // 平移一点、再缩放到粗一层：视口停稳之后会话按新的目标重开、把到目前为止的整笔补上
      for (final (z, c) in [(zoom, const Offset(0.55, 0.52)), (zoomFor(h, doc, 1), const Offset(0.5, 0.5))]) {
        h.view(z, c);
        await h.quiet(what: '视口变了', stroking: true);
        for (final n in const [30, 45]) {
          final part = strokePrefix(s, n);
          h.notifier.liveUpdate(part);
          await h.liveFrame();
          await h.expectMaskShows(p.apply(doc, part), _local, 'M③ 视口变了之后前 $n 个点（缩放 $z）');
        }
      }
      final fin = strokeCommitted(strokePrefix(s, 45));
      final committed = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(committed);
      await h.quiet(what: '提交');
      await h.expectMaskShows(committed, _local, 'M③ 提交后');
    }, timeout: const Timeout(Duration(minutes: 3)));

    /// 相隔不远的两个中心：看得见的 tile 是同样的几块，远近的次序不同
    (Offset, Offset) nearby(ViewportHarness h, double zoom) {
      final seen = <(Offset, List<TileId>)>[];
      for (var dy = -0.06; dy <= 0.061; dy += 0.02) {
        for (var dx = -0.06; dx <= 0.061; dx += 0.02) {
          final at = Offset(0.5 + dx, 0.5 + dy);
          h.view(zoom, at);
          final tiles = h.notifier.debugVisibleTiles;
          for (final (other, before) in seen) {
            if (setEquals(tiles.toSet(), before.toSet()) && !listEquals(tiles, before)) return (other, at);
          }
          seen.add((at, tiles));
        }
      }
      fail('没有找到这样的两个中心');
    }

    for (final mask in [false, true]) {
      for (final painting in [false, true]) {
        test('M⑪ ${painting ? '画到一半' : '备好之后'}平移一点、看得见的 tile 没变：会话照旧，检查点接着留着；变了才重开'
            '（${mask ? '带' : '不带'}蒙版提示）', () async {
          final h = await harness();
          h.setDoc(doc);
          final zoom = zoomFor(h, doc, 0);
          final (from, to) = nearby(h, zoom);
          h.view(zoom, from);
          final tiles = h.notifier.debugVisibleTiles;
          if (mask) h.notifier.showMask(_local);
          h.container.read(selectedLocalIdProvider.notifier).set(_local);
          final p = placeInto(_local, _comp);
          final intent = LiveBrushIntent(p, mask: mask ? const LiveMaskTarget(_local) : null);
          await h.quiet(what: '打开');
          h.notifier.liveArm(intent);
          await h.quiet(what: '备会话');
          expect(h.notifier.debugLiveReady, isTrue);
          final session = h.notifier.debugLiveSession, maskSession = h.notifier.debugLiveMaskSession;
          expect(session, isNotNull);
          expect(maskSession != null, mask);
          final cache = h.container.read(renderCacheProvider);
          final held = cache.debugHeldEntries;
          expect(held, isNotEmpty);

          final s = walk(46, zoom, id: 's_near');
          Future<void> shows(EditDocument d, String where) async {
            await h.expectLiveShows(d, 'M⑪ $where');
            if (mask) await h.expectMaskShows(d, _local, 'M⑪ $where');
          }

          // 整笔的笔迹（从头画起的）出现过没有
          var whole = 0;
          final sub = h.container.listen(viewportRenderProvider, (_, v) {
            if (v.liveTraces.any((t) => t.from == 0)) whole++;
          });
          addTearDown(sub.close);
          if (painting) {
            h.notifier.liveStart(intent);
            await paint(h, s, const [1, 20], p, trace: true);
          }

          h.view(zoom, to);
          expect(h.notifier.debugVisibleTiles.toSet(), tiles.toSet(), reason: '看得见的还是这几块');
          expect(h.notifier.debugVisibleTiles, isNot(tiles), reason: '远近的次序变了');
          await h.quiet(what: '平移一点', stroking: painting);
          expect(identical(h.notifier.debugLiveSession, session), isTrue, reason: '会话不重开');
          expect(identical(h.notifier.debugLiveMaskSession, maskSession), isTrue, reason: '蒙版那一侧的也不重开');
          expect(cache.debugHeldEntries, held, reason: '检查点接着留着');

          if (!painting) {
            expect(h.notifier.debugLiveReady, isTrue);
            h.notifier.liveStart(intent);
            await paint(h, s, const [1], p, trace: true);
            expect(h.notifier.debugLiveShownPoints, 1, reason: '第一帧就是真实结果');
          }
          for (final n in const [30, 45]) {
            await paint(h, s, [n], p, trace: true);
            await shows(p.apply(doc, strokePrefix(s, n)), '前 $n 个点');
          }
          expect(whole, 0, reason: '没有回到整笔的笔迹');
          final fin = strokeCommitted(strokePrefix(s, 45));
          final committed = p.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: '提交');
          await shows(committed, '提交后');

          final next = h.notifier.debugLiveSession;
          h.view(zoom, const Offset(0.75, 0.5));
          expect(h.notifier.debugVisibleTiles.toSet(), isNot(tiles.toSet()));
          await h.quiet(what: '平移到别处');
          expect(h.notifier.debugLiveSession, isNotNull);
          expect(identical(h.notifier.debugLiveSession, next), isFalse, reason: '看得见的 tile 变了：重开');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    for (final fit in [false, true]) {
      for (final neutral in [false, true]) {
        test('M④ 预设画笔新建局部调整的那一笔（${neutral ? '强度 0：效果中性' : '减淡'}，fit=$fit）：涂抹中有实时的蒙版提示', () async {
          final h = await harness();
          h.setDoc(doc);
          final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
          h.view(zoom);
          await h.quiet(what: '打开');
          const created = NodeId('l_new'), comp = NodeId('c_new');
          final p = placeNew(created, comp, neutral ? const {} : const {'exposure': 0.6});
          // overlay：蒙版提示开着时这一笔带着它（没有选中项：落笔前不显示）；强度 0 时不管开关都带着（临时显示）
          final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(created));
          h.notifier.liveArm(intent);
          await h.quiet(what: '备会话');
          expect(h.state.maskLocal, isNull, reason: '落笔前这个局部调整还不存在');
          h.notifier.liveStart(intent);
          final s = walk(45, fit ? 1.6 : zoom, id: 's_first');
          for (final n in const [1, 12, 40]) {
            final part = strokePrefix(s, n);
            h.notifier.liveUpdate(part);
            await h.liveFrame();
            await h.expectMaskShows(p.apply(doc, part), created, 'M④ 前 $n 个点（中性=$neutral，fit=$fit）');
            if (!neutral) await h.expectLiveShows(p.apply(doc, part), 'M④ 前 $n 个点的效果（fit=$fit）');
          }
          final fin = strokeCommitted(strokePrefix(s, 40));
          final committed = p.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          // 开关关着（强度 0 的那一笔）：松手后 overlay 不报它，按开关收起
          expect(h.state.maskLocal, isNull, reason: '松手后按开关（overlay 还没有报要显示它）');
          await h.quiet(what: '提交');
          await h.expectShowsCurrent('M④ 提交后（中性=$neutral，fit=$fit）');
          // 开关开着：提交后选中了它，overlay 报要显示它——晋升出来的接着显示
          h.notifier.showMask(created);
          await h.quiet(what: '显示');
          await h.expectMaskShows(committed, created, 'M④ 提交后显示（中性=$neutral，fit=$fit）');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    for (final how in const ['备完了再落笔', '备到一半落笔', '备到一半改参数', '备到一半平移']) {
      test('M④″ 预设画笔新建局部调整的那一笔：底图在「备好」之后接着备（$how）；每个目标只画一次，从第一帧起 ≡ 冷渲染', () async {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(doc);
        final zoom = zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        const created = NodeId('l_new');
        final intent = LiveBrushIntent(
          placeNew(created, const NodeId('c_new'), const {'exposure': 0.6}),
          mask: const LiveMaskTarget(created),
        );
        final p = intent.placement;
        var d = doc;
        LiveSession session() => h.notifier.debugLiveSession!;
        h.notifier.liveArm(intent);
        if (how != '备完了再落笔') {
          final sw = Stopwatch()..start();
          while ((h.notifier.debugLiveSession?.debugFullTargets ?? 0) == 0 && sw.elapsed.inSeconds < 60) {
            await Future<void>.delayed(Duration.zero);
          }
          expect(session().lacksUnderlays, isTrue, reason: '还没备完');
          expect(h.notifier.debugLiveReady, isTrue, reason: '「备好」不等底图');
          final first = session();
          if (how == '备到一半改参数') h.setDoc(d = d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.1)));
          if (how == '备到一半平移') h.view(zoom, const Offset(0.75, 0.5));
          if (how != '备到一半落笔') {
            await h.quiet(what: how);
            expect(identical(session(), first), isFalse, reason: '会话重开了');
          }
        } else {
          await h.quiet(what: '备会话');
        }
        if (how != '备到一半落笔') {
          expect(session().lacksUnderlays, isFalse);
          expect(session().debugFullTargets, session().debugTargets);
        }
        expect(session().debugTargets, greaterThan(1));
        final traces = h.notifier.debugTraceFrames;
        h.notifier.liveStart(intent);
        if (how == '备到一半落笔') {
          final had = session().debugFullTargets;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(session().debugFullTargets, lessThanOrEqualTo(had + 1), reason: '落笔了就不再往下画');
          expect(session().lacksUnderlays, isTrue);
        }
        final s = walk(45, zoom, id: 's_first');
        for (final n in const [1, 12, 40]) {
          await paint(h, s, [n], p, on: d, where: how, trace: true);
          await h.expectMaskShows(p.apply(d, strokePrefix(s, n)), created, '$how 前 $n 个点');
          expect(session().debugFullTargets, session().debugTargets, reason: '$how：每个目标一次');
        }
        expect(h.notifier.debugTraceFrames, traces, reason: '第一帧就是真实结果');
        final fin = strokeCommitted(strokePrefix(s, 40));
        h.notifier.liveCommit(fin);
        h.setDoc(p.apply(d, fin));
        await h.quiet(what: '提交');
        await h.expectShowsCurrent('$how 提交后');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    for (final fit in [false, true]) {
      test('M④′ 新建局部调整的那一笔撤销之后，用同一个放法再画一笔：照样备得好，从第一帧起效果、蒙版提示 ≡ 只有第二笔的'
          '冷渲染，松手后也是（fit=$fit）', () async {
        LiveSession.debugWaitForCoverage = false;
        final h = await harness();
        h.setDoc(doc);
        final zoom = fit ? 1.0 : zoomFor(h, doc, 0);
        h.view(zoom);
        await h.quiet(what: '打开');
        const created = NodeId('l_new');
        final intent = LiveBrushIntent(
          placeNew(created, const NodeId('c_new'), const {'exposure': 0.6}),
          mask: const LiveMaskTarget(created),
        );
        final p = intent.placement;
        final z = fit ? 1.6 : zoom;
        for (final (k, s) in [walk(46, z, id: 's_first'), walk(47, z, id: 's_second')].indexed) {
          final where = '第 ${k + 1} 笔（fit=$fit）';
          h.notifier.liveArm(intent);
          await h.quiet(what: '备会话');
          expect(h.notifier.debugLiveReady, isTrue, reason: where);
          expect(h.state.maskLocal, isNull, reason: where);
          final traces = h.notifier.debugTraceFrames;
          expect(identical(h.notifier.liveStart(intent), p), isTrue, reason: where);
          for (final n in const [1, 12, 40]) {
            final part = strokePrefix(s, n);
            await paint(h, s, [n], p, on: doc, where: where, trace: true);
            await h.expectMaskShows(p.apply(doc, part), created, '$where 前 $n 个点的蒙版提示');
          }
          expect(h.notifier.debugTraceFrames, traces, reason: where);
          final fin = strokeCommitted(strokePrefix(s, 40));
          final committed = p.apply(doc, fin);
          expect(committed.locals.length, doc.locals.length + 1);
          expect(committed.localById(created)!.components.whereType<BrushComponent>().single.strokes, [fin]);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          h.notifier.showMask(created);
          await h.quiet(what: '提交');
          await h.expectShowsCurrent('$where 提交后');
          await h.expectMaskShows(committed, created, '$where 提交后的蒙版提示');
          if (k > 0) continue;
          // 撤销：回到落笔前的那一份文档，没有这一项可显示
          h.setDoc(doc);
          h.notifier.showMask(null);
          await h.quiet(what: '撤销');
          await h.expectShowsCurrent('撤销之后（fit=$fit）');
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    // 7d 第二个会话：拖动中改到了蒙版（拖渐变手柄、拖蒙版的不透明度）时蒙版提示只按整图显示（整图有自己的节奏），松手之后
    // 蒙版 tile 整批到齐再换上。手柄 / 滑块 × 拖动中 tile 粗一层（Android 默认开）开 / 关。渲染拖长（每个检查点多等 6 ms）：
    // 像手机上那样，每一批画完时文档都已经又变了
    for (final (what, coarse) in const [('手柄', true), ('滑块', false), ('手柄', false), ('滑块', true)]) {
      test('M⑥ 拖动中改到蒙版（$what，粗一层${coarse ? '开' : '关'}）：每一次状态更新蒙版提示只有整图、≡ 它那份文档的冷渲染，旧的蒙版 tile '
          '不显示；效果的 tile 照常换；松手后蒙版 tile ≡ 冷渲染，到齐之前整图一直在', () async {
        ViewportRenderNotifier.dragCoarserTiles = coarse;
        final h = await harness();
        h.setDoc(doc);
        final zoom = zoomFor(h, doc, 0);
        h.view(zoom);
        final local = what == '手柄' ? const NodeId('l_grad') : _local;
        h.notifier.showMask(local);
        await h.quiet(what: '打开');
        await h.expectMaskShows(doc, local, 'M⑥ 拖之前（$what）', via: 'tiles');
        final fine = h.state.maskTiles.keys.first.lod;
        final old = h.state.maskTiles.values.toSet();
        final g0 = doc.localById(const NodeId('l_grad'))!.componentById(const NodeId('c_lin'))! as LinearGradientComponent;
        EditDocument step(int k) => what == '手柄'
            ? doc.updateLocal(
                local,
                (l) => l.updateComponent(
                  const NodeId('c_lin'),
                  (_) => g0.copyWith(start: g0.start + Vec2(1.5 * k, 0), end: g0.end + Vec2(1.5 * k, 0)),
                ),
              )
            : doc.updateLocal(
                local,
                (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).copyWith(opacity: 0.35 + 0.06 * (k % 10))),
              );
        var dragging = true, sawWhole = false;
        var effectUpdates = 0, wholeUpdates = 0, tilesWhileWhole = 0, blank = 0, oldBack = 0;
        Map<TileId, ui.Image>? lastTiles = h.state.tiles;
        ui.Image? lastWhole;
        final wholes = <(ui.Image, EditDocument)>[];
        final sub = h.container.listen(viewportRenderProvider, (_, st) {
          if (!identical(st.tiles, lastTiles)) {
            lastTiles = st.tiles;
            if (dragging) effectUpdates++;
          }
          if (h.notifier.debugMaskWhole) sawWhole = true;
          if (!sawWhole) return;
          // 切到整图之后：拖动中只有整图（没有蒙版 tile），松手之后到齐之前整图一直在；拖动之前的旧 tile 再也不出现
          if (st.maskTiles.values.any(old.contains)) oldBack++;
          if (st.maskTiles.isEmpty && st.maskBase == null && st.liveMask == null) blank++;
          if (dragging && st.maskTiles.isNotEmpty) tilesWhileWhole++;
          final b = st.maskBase;
          if (dragging && b != null && !identical(b, lastWhole)) {
            lastWhole = b;
            wholeUpdates++;
            final d = h.notifier.debugMaskBaseDoc;
            if (d != null && wholes.length < 6) wholes.add((b.clone(), d));
          }
        });
        addTearDown(sub.close);
        addTearDown(() => DocRenderExecutor.debugStepDelay = null);
        DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 6));
        h.setDragging(true);
        var d = doc;
        final sw = Stopwatch()..start();
        // 拖到效果的 tile 至少换上两批（主机上一批要一秒上下：渲染拖长了，整图的那个任务又在同一档并行）
        for (var k = 1; sw.elapsedMilliseconds < 2500 || (effectUpdates < 2 && sw.elapsedMilliseconds < 20000); k++) {
          d = step(k);
          h.setDoc(d);
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
        dragging = false;
        DocRenderExecutor.debugStepDelay = null;
        h.setDragging(false);
        await h.quiet(what: 'M⑥ 松手（$what）');
        sub.close();
        expect(sawWhole, isTrue, reason: 'M⑥ 拖动中改到了蒙版：应当切到只按整图显示（$what）');
        expect(tilesWhileWhole, 0, reason: 'M⑥ 切到整图之后拖动中还有 $tilesWhileWhole 次状态更新有蒙版 tile（$what）');
        expect(oldBack, 0, reason: 'M⑥ 拖动之前的蒙版 tile 又出现了 $oldBack 次（$what）');
        expect(blank, 0, reason: 'M⑥ 有 $blank 次状态更新没有蒙版提示（$what）');
        expect(effectUpdates, greaterThanOrEqualTo(2), reason: 'M⑥ 拖动中效果的 tile 只换了 $effectUpdates 次（$what）');
        expect(wholeUpdates, greaterThanOrEqualTo(2), reason: 'M⑥ 拖动中整图只换了 $wholeUpdates 次（$what）');
        expect(h.notifier.debugMaskWhole, isFalse, reason: 'M⑥ 松手之后蒙版 tile 到齐，不再只按整图（$what）');
        await h.expectMaskShows(d, local, 'M⑥ 松手后（$what）', via: 'tiles');
        expect(h.state.maskTiles.keys.map((id) => id.lod).toSet(), {fine}, reason: '松手后是原来那一层');
        // 拖动中显示过的整图（头几张）：≡ 它那份文档按拖动中的请求的冷渲染
        for (final (img, dd) in wholes) {
          final cold = await h.coldMask(dd, local, ViewportRenderNotifier.maskBaseLodFor(dd), transient: true);
          final same = ViewportHarness.samePixels(await pixelsOf(img), cold);
          img.dispose();
          expect(same, isTrue, reason: 'M⑥ 拖动中的整图与它那份文档的冷渲染不同（$what）');
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('M⑦ 不改蒙版的拖动（拖这个局部调整的曝光）：蒙版 tile 一直是原来那几张、不切到整图；效果的 tile 照常换', () async {
      ViewportRenderNotifier.dragCoarserTiles = true;
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      h.notifier.showMask(_local);
      await h.quiet(what: '打开');
      await h.expectMaskShows(doc, _local, 'M⑦ 拖之前', via: 'tiles');
      final before = Map.of(h.state.maskTiles);
      var effectUpdates = 0, whole = 0, changed = 0;
      Map<TileId, ui.Image>? lastTiles = h.state.tiles;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        if (!identical(st.tiles, lastTiles)) {
          lastTiles = st.tiles;
          effectUpdates++;
        }
        if (h.notifier.debugMaskWhole) whole++;
        if (st.maskTiles.length != before.length || st.maskTiles.entries.any((e) => !identical(before[e.key], e.value))) {
          changed++;
        }
      });
      addTearDown(sub.close);
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(const Duration(milliseconds: 6));
      h.setDragging(true);
      var d = doc;
      final sw = Stopwatch()..start();
      for (var k = 1; sw.elapsedMilliseconds < 1500; k++) {
        d = doc.updateLocal(
          _local,
          (l) => l.copyWith(effect: ParamsEffect(LocalParamValues({'exposure': 0.8 + 0.05 * (k % 12), 'saturation': -20}))),
        );
        h.setDoc(d);
        await Future<void>.delayed(const Duration(milliseconds: 8));
      }
      DocRenderExecutor.debugStepDelay = null;
      h.setDragging(false);
      await h.quiet(what: 'M⑦ 松手');
      sub.close();
      expect(whole, 0, reason: 'M⑦ 蒙版没变，不该切到整图');
      expect(changed, 0, reason: 'M⑦ 蒙版 tile 换了 $changed 次（蒙版没变）');
      expect(effectUpdates, greaterThanOrEqualTo(2), reason: 'M⑦ 拖动中效果的 tile 只换了 $effectUpdates 次');
      await h.expectShowsCurrent('M⑦ 松手后');
      await h.expectMaskShows(d, _local, 'M⑦ 松手后', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    for (final (what, fit) in const [('手柄', false), ('手柄', true), ('手柄和拉直一起', true), ('曝光', true)]) {
      test('M⑦′ 拖动中整图的蒙版提示按哪份文档画（$what，fit=$fit）：改到了蒙版就用最新的，不等节流；几何也变了、'
          '蒙版没变时用节流给出的；同时只有一张在画，松手后 ≡ 冷渲染', () async {
        final h = await harness();
        h.setDoc(doc);
        h.view(fit ? 1 : zoomFor(h, doc, 0));
        const local = NodeId('l_grad'), comp = NodeId('c_lin');
        h.notifier.showMask(local);
        await h.quiet(what: '打开');
        ViewportRenderNotifier.debugRecordSelEvents = true;
        addTearDown(() => ViewportRenderNotifier.debugRecordSelEvents = false);
        h.notifier.debugSelEvents.clear();
        final emitted = Set<EditDocument?>.identity()..add(h.doc), painted = Set<EditDocument>.identity();
        final subDoc = h.container.listen(debouncedDocumentProvider, (_, d) => emitted.add(d));
        final sub = h.container.listen(viewportRenderProvider, (_, _) {
          final d = h.notifier.debugMaskBaseDoc;
          if (d != null) painted.add(d);
        });
        addTearDown(sub.close);
        addTearDown(subDoc.close);
        final g0 = doc.localById(local)!.componentById(comp)! as LinearGradientComponent;
        EditDocument step(int k) => what == '曝光'
            ? doc.updateLocal(local, (l) => l.copyWith(effect: ParamsEffect(LocalParamValues({'exposure': 0.02 * k}))))
            : doc
                  .updateLocal(
                    local,
                    (l) => l.updateComponent(comp, (_) => g0.copyWith(start: g0.start + Vec2(1.0 * k, 0))),
                  )
                  .copyWith(
                    geometry: what == '手柄' ? doc.geometry : doc.geometry.copyWith(orient: OrientGeometry(straighten: 0.02 * k)),
                  );
        h.setDragging(true);
        var d = doc;
        int ahead() => painted.where((p) => !emitted.contains(p)).length;
        // 至少拖一秒；机器忙的时候画得慢，拖到画够了几张为止
        bool enough() => painted.length > 3 && (what != '手柄' || ahead() > 3);
        final sw = Stopwatch()..start();
        for (var k = 1; sw.elapsedMilliseconds < 1000 || (!enough() && sw.elapsedMilliseconds < 20000); k++) {
          // 两步紧挨着：后一步一定还在节流里
          for (final j in [2 * k - 1, 2 * k]) {
            h.setDoc(d = step(j));
            h.container.read(renderDocumentProvider);
          }
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
        final newer = ahead();
        final events = [for (final e in h.notifier.debugSelEvents) if (e.$1.startsWith('mb')) e.$1.substring(0, 3)];
        h.setDragging(false);
        await h.quiet(what: '松手');
        expect(painted.length, greaterThan(3));
        expect(newer, what == '手柄' ? greaterThan(3) : 0, reason: '比节流给出的新的有 $newer 张，一共 ${painted.length} 张');
        for (final (i, e) in events.indexed) {
          expect(e, i.isEven ? 'mb0' : 'mb1', reason: '画完一张才起下一张：$events');
        }
        await h.expectMaskShows(d, local, '松手后');
        await h.expectShowsCurrent('松手后');
      }, timeout: const Timeout(Duration(minutes: 3)));
    }

    test('M⑧ 平常的一批：效果的 tile 先于蒙版的 tile 换上（按换上的次序）', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      h.notifier.showMask(_local);
      await h.quiet(what: '打开');
      final effectBefore = Map.of(h.state.tiles), maskBefore = Map.of(h.state.maskTiles);
      var updates = 0;
      int? effectAt, maskAt;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        updates++;
        if (effectAt == null && st.tiles.entries.any((e) => effectBefore[e.key] != null && !identical(effectBefore[e.key], e.value))) {
          effectAt = updates;
        }
        if (maskAt == null && st.maskTiles.entries.any((e) => maskBefore[e.key] != null && !identical(maskBefore[e.key], e.value))) {
          maskAt = updates;
        }
      });
      addTearDown(sub.close);
      // 改这个局部调整的蒙版（画笔组件的不透明度，不是拖动）：效果的 tile 和蒙版的 tile 都要换
      final d = doc.updateLocal(_local, (l) => l.updateComponent(_comp, (c) => (c as BrushComponent).copyWith(opacity: 0.5)));
      h.setDoc(d);
      await h.quiet(what: 'M⑧ 改了蒙版');
      sub.close();
      expect(effectAt, isNotNull, reason: 'M⑧ 效果的 tile 没有换');
      expect(maskAt, isNotNull, reason: 'M⑧ 蒙版的 tile 没有换');
      expect(effectAt! < maskAt!, isTrue, reason: 'M⑧ 效果的 tile 在第 $effectAt 次、蒙版的在第 $maskAt 次状态更新换上：应当效果在前');
      await h.expectShowsCurrent('M⑧');
      await h.expectMaskShows(d, _local, 'M⑧', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    // 7d 第二个会话：刚选中就落笔，蒙版提示的 tile 还没画出来。效果那一侧在选中之前就备好了；蒙版那一侧按整图（会话第一帧不为
    // 蒙版整块画 tile），画面上的蒙版提示这一笔期间只按整图显示；点一下就松手、放弃、涂抹中平移这几种照常。
    // 两种次序（2026-12-11 定的），都是确定的：
    // ① 选中时排上的那一次整图画完、上屏之后马上落笔：落笔时画面上有整图的提示。等的是整图上屏的那一次状态更新，落笔在紧接着
    //    的微任务里——蒙版 tile 那个任务这时还在等（整图那一档刚结束，比它低的几档在 kPresentGrace 里等着），蒙版 tile 一定还没有；
    // ② 选中和落笔之间不让出事件循环：整图那一次渲染还没开始画，落笔之后被实时那一档挡在检查点上，落笔时画面上没有提示（主机、
    //    设备上都是这样）。
    // 放弃 = 回到落笔前：落笔时有提示（①）的，放弃之后每一次状态更新都有；落笔时没有（②）的，放弃之后可以暂时没有，但不再有
    // 任何输入也要出来（选中时排上的那一次整图不能丢）：先整图、再换成 tile。不在涂抹中为放弃补画落笔前的整图：每一笔「选中后
    // 马上画」的开头要多 1–3 个 pass，好处只在这种笔恰好被放弃时才有
    for (final order in const ['①', '②']) {
      for (final how in const ['涂抹', '点一下', '放弃', '涂抹中平移']) {
        test('M⑨ 刚选中马上落笔、蒙版 tile 还不是当前的（$how，次序 $order）：效果那一侧备好了，蒙版那一侧按整图、第一帧不整块画'
            '蒙版 tile；每帧 ≡ 冷渲染；放弃 = 回到落笔前；松手晋升，之后蒙版 tile 到齐换上，中间每一次状态更新都有这一笔的提示', () async {
          final h = await harness();
          h.setDoc(doc);
          final zoom = zoomFor(h, doc, 0);
          h.view(zoom);
          // 画笔工具先指着这个局部调整（蒙版提示关着）：效果那一侧的会话备好
          final p = placeInto(_local, _comp);
          h.notifier.liveArm(LiveBrushIntent(p));
          await h.quiet(what: '备效果的会话');
          expect(h.notifier.debugLiveReady, isTrue, reason: '效果那一侧的会话应当已经备好');
          // 选中（蒙版提示开）马上落笔：蒙版 tile 还没画（它在 background 档，排在开会话后面）
          final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
          h.notifier.showMask(_local);
          h.notifier.liveArm(intent);
          if (order == '①') {
            final shown = Completer<void>();
            final sub = h.container.listen(viewportRenderProvider, (_, st) {
              if (st.maskBase != null && !shown.isCompleted) shown.complete();
            });
            await shown.future.timeout(const Duration(seconds: 60));
            sub.close();
          }
          final atDown = _maskKind(h.state);
          expect(atDown, order == '①' ? 'whole' : 'none', reason: 'M⑨ 落笔时画面上的蒙版提示（次序 $order）');
          expect(h.notifier.debugLiveSession?.readyToStart, isTrue, reason: '落笔时效果那一侧备好了（$how，次序 $order）');
          expect(h.state.maskTiles, isEmpty, reason: '落笔时蒙版 tile 还没有');
          final placed = h.notifier.liveStart(intent);
          final s = walk(46, zoom, id: 's_m9');
          final pts = how == '点一下' ? const [1] : const [1, 12, 30];
          for (final n in pts) {
            final part = strokePrefix(s, n);
            h.notifier.liveUpdate(part);
            await h.liveFrame();
            await h.expectLiveShows(placed.apply(doc, part), 'M⑨ 前 $n 个点的效果（$how，次序 $order）');
            await h.expectMaskShows(placed.apply(doc, part), _local, 'M⑨ 前 $n 个点的蒙版提示（$how，次序 $order）', via: 'whole');
            final ms = h.notifier.debugLiveMaskSession!;
            expect(ms.baseKeys.length, 1, reason: 'M⑨ 蒙版那一侧的会话按整图（一个目标）');
            expect(ms.debugFullTargets, lessThanOrEqualTo(1), reason: 'M⑨ 蒙版那一侧整块画了 ${ms.debugFullTargets} 个目标');
          }
          if (how == '涂抹中平移') {
            h.view(zoom, const Offset(0.56, 0.52));
            // 视口停稳（kViewSettle）之后会话按新的目标重开。不等「涂抹中静止」：选中时排上的蒙版 tile 那个任务在 background
            // 档，涂抹期间停在检查点上等到松手
            await Future<void>.delayed(ViewportRenderNotifier.kViewSettle * 3);
            for (final n in const [40, 52]) {
              final part = strokePrefix(s, n);
              h.notifier.liveUpdate(part);
              await h.liveFrame();
              await h.expectMaskShows(placed.apply(doc, part), _local, 'M⑨ 平移之后前 $n 个点（次序 $order）', via: 'whole');
            }
          }
          // 记下每一次状态更新里没见过的蒙版提示的图（整图：只在没有蒙版 tile 的时候记，有 tile 时它被盖住；tile：都记），
          // 静下来之后逐张与冷渲染比
          final kinds = <String>[];
          var live = 0;
          final seen = Set<ui.Image>.identity();
          final wholes = <ui.Image>[];
          final tiles = <(TileId, ui.Image)>[];
          addTearDown(() {
            for (final i in [...wholes, for (final (_, i) in tiles) i]) {
              i.dispose();
            }
          });
          void record(ViewportRenderState st) {
            final w = st.maskTiles.isEmpty ? st.liveMask ?? st.maskBase : null;
            if (w != null && seen.add(w)) wholes.add(w.clone());
            for (final e in st.maskTiles.entries) {
              if (seen.add(e.value)) tiles.add((e.key, e.value.clone()));
            }
          }

          Future<void> expectRecorded(EditDocument d, String where) async {
            final cold = await h.coldMask(d, _local, ViewportRenderNotifier.maskBaseLodFor(d));
            for (final (i, w) in wholes.indexed) {
              if (!ViewportHarness.samePixels(await pixelsOf(w), cold)) fail('$where：第 ${i + 1} 张整图的蒙版提示与冷渲染不同');
            }
            for (final (id, t) in tiles) {
              final c = await h.coldMaskTiles(d, _local, id.lod, [id]);
              if (!ViewportHarness.samePixels(await pixelsOf(t), c[id]!)) fail('$where：蒙版提示的 tile $id 与冷渲染不同');
            }
          }

          if (how == '放弃') {
            // 放弃 = 回到落笔前：之后的每一次状态更新，直到静下来，实时那一层都撤掉了；显示的蒙版提示（整图、tile）≡ 落笔前那份
            // 文档的冷渲染
            final sub = h.container.listen(viewportRenderProvider, (_, st) {
              kinds.add(_maskKind(st));
              if (st.liveMask != null || st.liveMaskTiles.isNotEmpty || st.liveTiles.isNotEmpty || st.liveBase != null) live++;
              record(st);
            });
            addTearDown(sub.close);
            h.notifier.liveCancel();
            // 之后不再有任何输入：一帧一帧地走（16 ms 一帧），记下整图、蒙版 tile 在第几帧出来
            var frame = 0;
            int? wholeFrame, tilesFrame;
            final sw = Stopwatch()..start();
            while (tilesFrame == null && sw.elapsedMilliseconds < 60000) {
              await pumpFrame();
              frame++;
              if (wholeFrame == null && h.state.maskBase != null) wholeFrame = frame;
              if (tilesFrame == null && h.state.maskTiles.isNotEmpty) tilesFrame = frame;
              await Future<void>.delayed(const Duration(milliseconds: 16));
            }
            await h.quiet(what: 'M⑨ 放弃（次序 $order）');
            sub.close();
            debugPrint('M⑨ 放弃（次序 $order）：整图第 $wholeFrame 帧、蒙版 tile 第 $tilesFrame 帧；状态更新 $kinds');
            expect(live, 0, reason: 'M⑨ 放弃之后有 $live 次状态更新还有实时的画面（次序 $order）');
            expect(kinds, isNotEmpty, reason: 'M⑨ 放弃之后没有状态更新（次序 $order）');
            if (atDown == 'none') {
              // 落笔时没有提示：放弃之后可以暂时没有，但第一次出来的是整图（选中时排上的那一次没有丢），之后才换成 tile
              expect(kinds.firstWhere((k) => k != 'none', orElse: () => 'none'), 'whole', reason: 'M⑨ 放弃之后先出整图（次序 $order）');
            } else {
              // 落笔时有提示：放弃之后第一次状态更新就有（同一种或更清晰的那一种），中间一次也不能没有
              expect(kinds.where((k) => k == 'none'), isEmpty, reason: 'M⑨ 放弃之后有状态更新没有蒙版提示：$kinds（次序 $order）');
            }
            expect(wholeFrame, isNotNull, reason: 'M⑨ 放弃之后整图没有出来（次序 $order）');
            expect(tilesFrame, isNotNull, reason: 'M⑨ 放弃之后蒙版 tile 没有出来（次序 $order）');
            // 主机上的上限（设备上只要求出来）：整图在放弃时停在检查点上，实时那一档撤掉（不留宽限）就接着画——主机上第 1 帧，
            // 上限 6 帧；蒙版 tile 在整图那一档结束、kPresentGrace（40 ms，约 3 帧）之后才画——主机上第 4 帧，上限 20 帧
            if (WidgetsBinding.instance is! LiveTestWidgetsFlutterBinding) {
              expect(wholeFrame, lessThanOrEqualTo(6), reason: 'M⑨ 放弃之后整图第 $wholeFrame 帧才出来（次序 $order）');
              expect(tilesFrame, lessThanOrEqualTo(20), reason: 'M⑨ 放弃之后蒙版 tile 第 $tilesFrame 帧才出来（次序 $order）');
            }
            await expectRecorded(doc, 'M⑨ 放弃之后（次序 $order）');
            expect(h.notifier.debugMaskWhole, isFalse, reason: 'M⑨ 放弃之后蒙版 tile 画回来、不再只按整图');
            await h.expectMaskShows(doc, _local, 'M⑨ 放弃之后（次序 $order）', via: 'tiles');
            await h.expectShowsCurrent('M⑨ 放弃之后（次序 $order）');
            return;
          }
          // 从松手起每一次状态更新：蒙版提示都在，而且是这一笔的（到蒙版 tile 整批到齐为止都是整图：涂抹中最后一帧、晋升出来的、
          // 提交后的文档的；静下来之后逐张 ≡ 提交后的文档的冷渲染——落笔前的内容一次也不能出现）
          var without = 0;
          final sub = h.container.listen(viewportRenderProvider, (_, st) {
            record(st);
            if (st.maskTiles.isEmpty && st.liveMask == null && st.maskBase == null) without++;
          });
          addTearDown(sub.close);
          final fin = strokeCommitted(strokePrefix(s, pts.last == 1 ? 1 : (how == '涂抹中平移' ? 52 : 30)));
          final committed = placed.apply(doc, fin);
          h.notifier.liveCommit(fin);
          h.setDoc(committed);
          await h.quiet(what: 'M⑨ 提交（$how，次序 $order）');
          sub.close();
          expect(without, 0, reason: 'M⑨ 松手之后有 $without 次状态更新没有蒙版提示（$how，次序 $order）');
          await expectRecorded(committed, 'M⑨ 松手之后（$how，次序 $order）');
          expect(h.notifier.debugMaskWhole, isFalse, reason: 'M⑨ 松手之后蒙版 tile 到齐，不再只按整图（$how）');
          await h.expectShowsCurrent('M⑨ 提交后（$how，次序 $order）');
          await h.expectMaskShows(committed, _local, 'M⑨ 提交后（$how，次序 $order）', via: 'tiles');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    test('M⑫ 1:1 平移：每一次状态更新都有整图垫在下面（新露出来的地方不空白）；停下之后蒙版 tile ≡ 冷渲染', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: '打开');
      await h.expectMaskShows(doc, _local, 'M⑫ 平移之前', via: 'tiles');
      var updates = 0, blank = 0;
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        updates++;
        if (st.maskBase == null) blank++;
      });
      addTearDown(sub.close);
      for (final c in const [Offset(0.56, 0.5), Offset(0.56, 0.58), Offset(0.47, 0.54)]) {
        h.view(zoom, c);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await h.quiet(what: 'M⑫ 平移之后');
      sub.close();
      expect(updates, greaterThan(0));
      expect(blank, 0, reason: 'M⑫ 平移中有 $blank 次状态更新没有整图垫着（可见区域里没有蒙版 tile 的地方是空白）');
      await h.expectMaskShows(doc, _local, 'M⑫ 平移之后', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('M⑬ 1:1 换显示的局部调整、再换回来：换了之后的每一次状态更新都不出现上一个的提示；静下来之后 ≡ 冷渲染', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      h.notifier.showMask(_local);
      await h.quiet(what: '打开');
      final other = doc.locals.firstWhere((l) => l.id != _local).id;
      for (final (from, to) in [(_local, other), (other, _local)]) {
        final seen = Set<ui.Image>.identity();
        final wholes = <ui.Image>[];
        final tiles = <(TileId, ui.Image)>[];
        addTearDown(() {
          for (final i in [...wholes, for (final (_, i) in tiles) i]) {
            i.dispose();
          }
        });
        var wrongLocal = 0;
        final sub = h.container.listen(viewportRenderProvider, (_, st) {
          if (st.maskLocal != to) wrongLocal++;
          final w = st.maskBase;
          if (w != null && seen.add(w)) wholes.add(w.clone());
          for (final e in st.maskTiles.entries) {
            if (seen.add(e.value)) tiles.add((e.key, e.value.clone()));
          }
        });
        h.notifier.showMask(to);
        await h.quiet(what: 'M⑬ $from → $to');
        sub.close();
        expect(wrongLocal, 0, reason: 'M⑬ 换到 $to 之后有 $wrongLocal 次状态更新显示的还是别的局部调整');
        final cold = await h.coldMask(doc, to, ViewportRenderNotifier.maskBaseLodFor(doc));
        for (final w in wholes) {
          expect(ViewportHarness.samePixels(await pixelsOf(w), cold), isTrue, reason: 'M⑬ 换到 $to 之后的整图不是它的');
        }
        for (final (id, t) in tiles) {
          final c = await h.coldMaskTiles(doc, to, id.lod, [id]);
          expect(ViewportHarness.samePixels(await pixelsOf(t), c[id]!), isTrue, reason: 'M⑬ 换到 $to 之后的蒙版 tile $id 不是它的');
        }
        await h.expectMaskShows(doc, to, 'M⑬ $from → $to', via: 'tiles');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('M⑭ 连着画：上一笔提交之后排上、还没轮到的蒙版 tile 那一次，不把这一笔晋升出来的换回落笔前的', () async {
      final h = await harness(attach: false);
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');

      // 第一笔照常画。提交之前占住整图预览那一档：提交之后排上的蒙版 tile 那一次（background 档）一直轮不到
      final p1 = h.notifier.liveStart(intent);
      final s1 = walk(51, zoom, id: 's_m14a');
      await paint(h, s1, const [1, 12, 30], p1);
      final hold = h.scheduler.begin(RenderLane.preview);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      final d1 = p1.apply(doc, strokeCommitted(s1));
      h.notifier.liveCommit(strokeCommitted(s1));
      h.setDoc(d1);
      expect(
        await _until(() => h.state.liveMaskTiles.isEmpty && h.state.liveTiles.isEmpty && identical(h.state.shownDoc, d1)),
        isTrue,
        reason: 'M⑭ 第一笔提交之后画面没有稳定下来（${h.notifier.debugBusy}）',
      );

      // 第二笔：蒙版那一侧按 tile（上一笔晋升出来的带着键）
      final p2 = h.notifier.liveStart(intent);
      final s2 = walk(52, zoom, id: 's_m14b');
      await paint(h, s2, const [1, 12, 30], p2);
      expect(h.notifier.debugMaskWhole, isFalse, reason: 'M⑭ 第二笔蒙版那一侧应当按 tile');
      expect(h.state.liveMaskTiles, isNotEmpty);
      final d2 = p2.apply(d1, strokeCommitted(s2));
      h.notifier.liveCommit(strokeCommitted(s2));
      h.setDoc(d2);
      expect(
        await _until(() => h.state.liveMaskTiles.isEmpty && h.state.liveTiles.isEmpty && identical(h.state.shownDoc, d2)),
        isTrue,
        reason: 'M⑭ 第二笔提交之后画面没有稳定下来（${h.notifier.debugBusy}）',
      );
      // 晋升出来的蒙版 tile 是提交后的内容（逐位与冷渲染比），带着键
      await h.expectMaskShows(d2, _local, 'M⑭ 晋升之后', via: 'tiles');
      final visible = h.visible(d2, h.displayLod(d2, zoom));
      Map<TileId, int> shownKeys() => {
        for (final v in visible)
          if (h.notifier.debugMaskKeys[v] != null) v: h.notifier.debugMaskKeys[v]!,
      };
      final want = shownKeys();
      expect(want.keys.toSet(), visible.toSet(), reason: 'M⑭ 晋升出来的蒙版 tile 都带着键');

      // 放开：之前排上的那一次（文档是第一笔之后的）轮到了。之后每一次状态更新，画面上带键的蒙版 tile 都是提交后的内容
      final seen = <Map<TileId, int>>[];
      final sub = h.container.listen(viewportRenderProvider, (_, _) => seen.add(shownKeys()));
      addTearDown(sub.close);
      hold.end();
      held = false;
      await h.quiet(what: 'M⑭ 放开之后');
      for (final (i, m) in seen.indexed) {
        for (final e in m.entries) {
          expect(e.value, want[e.key], reason: 'M⑭ 放开之后第 ${i + 1} 次状态更新：蒙版 tile ${e.key} 不是提交后的内容');
        }
      }
      await h.expectMaskShows(d2, _local, 'M⑭ 静下来之后', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('M⑤ 开关蒙版提示、换选中的局部调整：显示的跟着换，换回来时从缓存取', () async {
      final h = await harness();
      h.setDoc(doc);
      h.view(zoomFor(h, doc, 0));
      await h.quiet(what: '打开');
      expect(h.state.maskLocal, isNull);
      h.notifier.showMask(_local);
      await h.quiet(what: '开');
      await h.expectMaskShows(doc, _local, 'M⑤ 开');
      final keys = Map.of(h.notifier.debugMaskKeys);
      final other = doc.locals.firstWhere((l) => l.id != _local).id;
      h.notifier.showMask(other);
      await h.quiet(what: '换一个');
      await h.expectMaskShows(doc, other, 'M⑤ 换一个');
      h.notifier.showMask(null);
      expect(h.state.maskLocal, isNull);
      expect(h.state.maskTiles, isEmpty);
      final ex = h.notifier.debugExecutor!;
      final runs = Map.of(ex.debugNodeRuns);
      h.notifier.showMask(_local);
      await h.quiet(what: '换回来');
      await h.expectMaskShows(doc, _local, 'M⑤ 换回来');
      expect(h.notifier.debugMaskKeys, keys);
      expect(ex.debugNodeRuns, runs, reason: '换回来的蒙版提示 tile 都在缓存里');
    });

    test('M⑯ 1:1 连着两笔（按 tile）之后小幅平移、马上落笔（蒙版 tile 不全，这一笔按整图）：从落笔起每一次状态更新，'
        '蒙版提示都含前两笔', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      // 两笔之间不停：被蒙版 tile 盖住的整图推迟到空闲才画（kHiddenBaseDelay），这里占住它前面的一档，让它一直轮不到
      final hold = h.scheduler.begin(RenderLane.background);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      var now = doc;
      for (final (i, seed) in const [61, 62].indexed) {
        final p = h.notifier.liveStart(intent);
        final s = walk(seed, zoom, id: 's_m16_$i');
        await paint(h, s, const [1, 12, 30], p);
        expect(h.state.liveMaskTiles, isNotEmpty, reason: 'M⑯ 第 ${i + 1} 笔蒙版那一侧应当按 tile');
        final fin = strokeCommitted(s);
        final d = now = p.apply(now, fin);
        h.notifier.liveCommit(fin);
        h.setDoc(d);
        expect(
          await _until(
            () =>
                h.state.liveMaskTiles.isEmpty &&
                h.state.liveTiles.isEmpty &&
                identical(h.state.shownDoc, d) &&
                h.notifier.debugLiveReady,
          ),
          isTrue,
          reason: 'M⑯ 第 ${i + 1} 笔提交之后没有备好下一笔（${h.notifier.debugBusy}）',
        );
      }
      final before = now;
      await h.expectMaskShows(before, _local, 'M⑯ 两笔之后', via: 'tiles');
      expect(identical(h.notifier.debugMaskBaseDoc, before), isFalse, reason: 'M⑯ 这个用例要的是整图还停在这两笔之前');

      // 记下从落笔起每一次状态更新里显示的蒙版提示：没有蒙版 tile 时是整图那一张（涂抹中的代替它），有的时候是那些 tile
      final wholes = <(ui.Image, bool)>[];
      final tiles = <(TileId, ui.Image)>[];
      final seen = Set<ui.Image>.identity();
      addTearDown(() {
        for (final i in [for (final (i, _) in wholes) i, for (final (_, i) in tiles) i]) {
          i.dispose();
        }
      });
      final sub = h.container.listen(viewportRenderProvider, (_, st) {
        final w = st.maskTiles.isEmpty && st.liveMaskTiles.isEmpty ? st.liveMask ?? st.maskBase : null;
        if (w != null && seen.add(w)) wholes.add((w.clone(), st.liveMask != null));
        for (final e in st.maskTiles.entries) {
          if (seen.add(e.value)) tiles.add((e.key, e.value.clone()));
        }
      });
      addTearDown(sub.close);
      // 小幅平移，不等它停稳就落笔：新露出来的那一列还没有蒙版 tile
      h.view(zoom, const Offset(0.62, 0.5));
      final p = h.notifier.liveStart(intent);
      final s = walk(63, zoom, center: const Offset(0.62, 0.5), id: 's_m16_2');
      final prefixes = <EditDocument>[];
      for (final n in const [1, 12, 30]) {
        final part = strokePrefix(s, n);
        prefixes.add(p.apply(before, part));
        h.notifier.liveUpdate(part);
        await h.liveFrame();
      }
      await h.expectMaskShows(prefixes.last, _local, 'M⑯ 第三笔涂抹中', via: 'whole');
      sub.close();
      h.notifier.liveCancel();
      hold.end();
      held = false;

      // 整图：涂抹中的那几张 ≡ 那个前缀的冷渲染；不是涂抹中的（落笔到会话的第一帧之间）≡ 两笔之后的文档。tile：两笔之后的
      final lod = ViewportRenderNotifier.maskBaseLodFor(before);
      final coldBefore = await h.coldMask(before, _local, lod);
      final coldPrefixes = [for (final d in prefixes) await h.coldMask(d, _local, lod)];
      for (final (i, (w, live)) in wholes.indexed) {
        final px = await pixelsOf(w);
        final ok = live
            ? coldPrefixes.any((c) => ViewportHarness.samePixels(px, c))
            : ViewportHarness.samePixels(px, coldBefore);
        if (!ok) fail('M⑯ 落笔之后第 ${i + 1} 张整图的蒙版提示（${live ? '涂抹中的' : '落笔前的'}）不含前两笔 / 不是这一笔的前缀');
      }
      expect(wholes.where((w) => w.$2), isNotEmpty, reason: 'M⑯ 这一笔应当出过整图的蒙版提示');
      for (final (id, t) in tiles) {
        final c = await h.coldMaskTiles(before, _local, id.lod, [id]);
        if (!ViewportHarness.samePixels(await pixelsOf(t), c[id]!)) fail('M⑯ 落笔之后显示的蒙版 tile $id 不是两笔之后的内容');
      }
      await h.quiet(what: 'M⑯ 放弃之后');
      await h.expectMaskShows(before, _local, 'M⑯ 放弃之后', via: 'tiles');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('M⑰ 1:1 撤销、重做：过时的蒙版 tile 跟着效果的那一批换上，不排在整图预览那一档（会话的备料）后面', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      await h.quiet(what: '打开');
      final intent = LiveBrushIntent(placeInto(_local, _comp), mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: '备会话');
      final p = h.notifier.liveStart(intent);
      final s = walk(71, zoom, id: 's_m17');
      await paint(h, s, const [1, 12, 30], p);
      final fin = strokeCommitted(s);
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(d1);
      await h.quiet(what: 'M⑰ 提交');
      await h.expectMaskShows(d1, _local, 'M⑰ 提交后', via: 'tiles');

      // 占住整图预览那一档：撤销之后会话的重开、选中的覆盖率、基层都轮不到。蒙版 tile 不该等它们
      final hold = h.scheduler.begin(RenderLane.preview);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      for (final (what, target) in [('撤销', doc), ('重做', d1)]) {
        h.setDoc(target);
        expect(
          await _until(
            () => identical(h.state.shownDoc, target) && identical(h.notifier.debugMaskTilesDoc, target),
            timeoutMs: 5000,
          ),
          isTrue,
          reason: 'M⑰ $what 之后效果的 tile 换了（${identical(h.state.shownDoc, target)}），蒙版 tile 还是过时的',
        );
        await h.expectMaskShows(target, _local, 'M⑰ $what 之后', via: 'tiles');
      }
      hold.end();
      held = false;
      await h.quiet(what: 'M⑰ 放开之后');
      await h.expectMaskShows(d1, _local, 'M⑰ 静下来之后', via: 'tiles');
      await h.expectShowsCurrent('M⑰ 静下来之后');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('M⑱ 被蒙版 tile 盖住、推迟到点的整图蒙版提示还在排队时缩小到适应窗口、拿起画笔工具：蒙版那一层的备料不等它，'
        '两边都做完，蒙版提示 ≡ 冷渲染', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      h.container.read(selectedLocalIdProvider.notifier).set(_local);
      await h.quiet(what: '打开');
      await h.expectMaskShows(doc, _local, 'M⑱ 打开', via: 'tiles');

      // 占住直方图、缩略图那一档：推迟到点的那一次整图排在最低一档，轮不到
      final hold = h.scheduler.begin(RenderLane.background);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      // 一次修改（多了一笔）：整图被蒙版 tile 盖着，推迟；到点之后排上
      final p = placeInto(_local, _comp);
      final d1 = p.apply(doc, strokeCommitted(walk(81, zoom, id: 's_m18')));
      h.setDoc(d1);
      List<String> busy() => h.notifier.debugBusy.split('、');
      expect(
        await _until(
          () =>
              busy().contains('整图的蒙版提示') &&
              !busy().any((b) => b.contains('tile') || b.startsWith('选中的覆盖率')) &&
              DocRenderExecutor.debugLiveRuns == 0,
          timeoutMs: 10000,
        ),
        isTrue,
        reason: 'M⑱ 推迟到点的整图蒙版提示没有排上（${h.notifier.debugBusy}）',
      );
      await h.expectMaskShows(d1, _local, 'M⑱ 修改之后', via: 'tiles');

      // 缩小到适应窗口，拿起画笔工具（带着蒙版提示）：蒙版那一层的覆盖率也要备
      h.view(1.0);
      h.notifier.liveArm(LiveBrushIntent(p, mask: const LiveMaskTarget(_local)));
      // 备料走到头（或者停在等整图的那一步）
      final still = Stopwatch()..start();
      expect(
        await _until(() {
          if (DocRenderExecutor.debugLiveRuns != 0) still.reset();
          return still.elapsedMilliseconds >= 300;
        }, timeoutMs: 10000),
        isTrue,
        reason: 'M⑱ 备料一直在画（${h.notifier.debugBusy}）',
      );
      hold.end();
      held = false;
      await h.quiet(what: 'M⑱ 放开之后', timeoutMs: 15000);
      expect(h.notifier.debugSelBusy, 0);
      expect(h.notifier.debugLiveReady, isTrue, reason: 'M⑱ 备料做完、会话备好了');
      await h.expectMaskShows(d1, _local, 'M⑱ 静下来之后', via: 'whole');
      await h.expectShowsCurrent('M⑱ 静下来之后');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('M⑲ 1:1 平移到看得见的 tile 只剩一部分的位置，撤销只碰到视口外那些 tile 的一笔，蒙版 tile 还没跟上就拖不改蒙版的滑块；'
        '松手之后平移回去：视口外带着旧内容的蒙版 tile 不当成当前的', () async {
      final h = await harness();
      // 找一个缩放和位置：显示 LOD 0，平移过去之后看得见的 tile 是正中那一屏的一部分（像素比小的设备上，刚到 LOD 0 的
      // 那个缩放下一屏只有一排 tile，要再放大一些才有）
      var zoom = 0.0;
      var v0 = <TileId>{}, v1 = <TileId>{};
      Offset? away;
      search:
      for (final z in const [1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0, 12.0, 16.0]) {
        if (h.displayLod(doc, z) != 0) continue;
        final all = h.visibleAt(doc, 0, z).toSet();
        for (var dy = -14; dy <= 14; dy++) {
          for (var dx = -14; dx <= 14; dx++) {
            final c = Offset(0.5 + dx / 100, 0.5 + dy / 100);
            final v = h.visibleAt(doc, 0, z, c).toSet();
            if (v.length < all.length && all.containsAll(v)) {
              zoom = z;
              v0 = all;
              v1 = v;
              away = c;
              break search;
            }
          }
        }
      }
      expect(away, isNotNull, reason: 'M⑲ 这个像素比下找不到那样的缩放和位置');
      // 一笔只落在平移之后看不见的一个 tile 的中间
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final off = v0.difference(v1).map(layer.rectOf).firstWhere((r) => r.right - r.left >= 60 && r.bottom - r.top >= 60);
      final box = ui.Rect.fromLTRB(off.left + 22.0, off.top + 22.0, off.right - 22.0, off.bottom - 22.0);
      final s = walkStroke(91, Vec2(box.center.dx, box.center.dy), within: box, id: 's_m19', points: 20, radius: 4, step: 2);
      final d1 = placeInto(_local, _comp).apply(doc, strokeCommitted(s));
      h.view(zoom);
      h.setDoc(d1);
      h.notifier.showMask(_local);
      await h.quiet(what: 'M⑲ 打开');
      await h.expectMaskShows(d1, _local, 'M⑲ 打开', via: 'tiles');
      h.view(zoom, away!);
      await h.quiet(what: 'M⑲ 平移');
      expect(h.state.maskTiles.keys.toSet().containsAll(v0), isTrue, reason: 'M⑲ 这个用例要的是视口外的蒙版 tile 还留着');

      // 占住整图预览那一档：撤销之后蒙版 tile 的那一次轮不到，这时开始拖
      final hold = h.scheduler.begin(RenderLane.preview);
      var held = true;
      addTearDown(() {
        if (held) hold.end();
      });
      h.setDoc(doc);
      expect(
        await _until(() => identical(h.state.shownDoc, doc) && h.notifier.debugBusy.contains('蒙版提示的 tile'), timeoutMs: 5000),
        isTrue,
        reason: 'M⑲ 撤销之后蒙版 tile 的那一次没有排上（${h.notifier.debugBusy}）',
      );
      h.setDragging(true);
      var d = doc;
      for (var k = 1; k <= 3; k++) {
        d = doc.copyWith(develop: doc.develop.copyWith(exposure: doc.develop.exposure + 0.1 * k));
        h.setDoc(d);
        if (k == 1) {
          hold.end();
          held = false;
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      // 松手：文档还是最后一次预览的那一份
      h.setDragging(false);
      await h.quiet(what: 'M⑲ 松手');
      await h.expectMaskShows(d, _local, 'M⑲ 松手之后', via: 'tiles');
      h.view(zoom);
      await h.quiet(what: 'M⑲ 平移回去');
      await h.expectMaskShows(d, _local, 'M⑲ 平移回去之后', via: 'tiles');
      await h.expectShowsCurrent('M⑲ 平移回去之后');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('M⑳ 缩小到适应窗口、细的 tile 还留着时落笔：会话的整图换上的那一次更新里留着的 tile 放掉（不盖住这一笔）', () async {
      final h = await harness();
      h.setDoc(doc);
      final zoom = zoomFor(h, doc, 0);
      h.view(zoom);
      h.notifier.showMask(_local);
      final p = placeInto(_local, _comp);
      final intent = LiveBrushIntent(p, mask: const LiveMaskTarget(_local));
      h.notifier.liveArm(intent);
      await h.quiet(what: 'M⑳ 打开');
      expect(h.state.tiles, isNotEmpty);
      expect(h.state.maskTiles, isNotEmpty);

      // 缩小：细的 tile 留 2 s。这之前落笔
      final kept = Stopwatch()..start();
      h.view(1.0);
      expect(h.state.tiles, isNotEmpty, reason: 'M⑳ 这个用例要的是缩小之后 tile 还留着');
      h.notifier.liveStart(intent);
      final s = walk(92, 1.6, id: 's_m20');
      final part = strokePrefix(s, 12);
      h.notifier.liveUpdate(part);
      await h.liveFrame();
      expect(h.state.liveBase, isNotNull, reason: 'M⑳ 这一笔应当按基层出');
      expect(kept.elapsedMilliseconds, lessThan(1800), reason: 'M⑳ 第一帧来得太晚：留着的 tile 到点自己放掉了，这一次没有测到');
      expect(h.state.tiles, isEmpty, reason: 'M⑳ 留着的效果 tile 盖在实时的基层上');
      expect(h.state.maskTiles, isEmpty, reason: 'M⑳ 留着的蒙版 tile 盖在实时的整图蒙版提示上');
      await h.expectLiveShows(p.apply(doc, part), 'M⑳ 前 12 个点');
      await h.expectMaskShows(p.apply(doc, part), _local, 'M⑳ 前 12 个点', via: 'whole');
      await paint(h, s, const [30, 60], p, on: doc, where: 'M⑳');
      final fin = strokeCommitted(s);
      final d1 = p.apply(doc, fin);
      h.notifier.liveCommit(fin);
      h.setDoc(d1);
      await h.quiet(what: 'M⑳ 提交');
      await h.expectShowsCurrent('M⑳ 提交之后');
      await h.expectMaskShows(d1, _local, 'M⑳ 提交之后', via: 'whole');
    }, timeout: const Timeout(Duration(minutes: 3)));

    // 缩回适应窗口之后，不再需要的 tile 过 2 s 放掉；会话停稳时已经按整图另开过了，和它们无关
    for (final mask in [false, true]) {
      for (final again in [false, true]) {
        test('M⑳ 补 缩回适应窗口${again ? '、放大又缩回来' : ''}：tile 放掉时备好的会话留着，落笔第一帧就是真实结果'
            '（${mask ? '带' : '不带'}蒙版提示）', () async {
          ViewportRenderNotifier.debugRecordSelEvents = true;
          addTearDown(() => ViewportRenderNotifier.debugRecordSelEvents = false);
          final h = await harness();
          h.setDoc(doc);
          final zoom = zoomFor(h, doc, 0);
          h.view(zoom);
          if (mask) h.notifier.showMask(_local);
          h.container.read(selectedLocalIdProvider.notifier).set(_local);
          final p = placeInto(_local, _comp);
          final intent = LiveBrushIntent(p, mask: mask ? const LiveMaskTarget(_local) : null);
          await h.quiet(what: '打开');
          h.notifier.liveArm(intent);
          await h.quiet(what: '备会话');
          expect(h.notifier.debugLiveReady, isTrue);

          Map<TileId, ui.Image> tiles() => h.container.read(viewportRenderProvider).tiles;
          Future<void> fitAndReady() async {
            final old = h.notifier.debugLiveSession;
            h.view(1);
            expect(
              await _until(() => !identical(h.notifier.debugLiveSession, old) && h.notifier.debugLiveReady),
              isTrue,
              reason: '停稳之后按整图另开，备好',
            );
          }

          final since = Stopwatch()..start();
          await fitAndReady();
          if (again) {
            final old = h.notifier.debugLiveSession;
            h.view(zoom);
            expect(await _until(() => !identical(h.notifier.debugLiveSession, old) && h.notifier.debugLiveReady), isTrue);
            // 第二次缩回来紧挨着第一次安排的「放掉」：那一刻视口还没有停稳，备好的还是按 tile 的
            final left = 1950 - since.elapsedMilliseconds;
            if (left > 0) await Future<void>.delayed(Duration(milliseconds: left));
            h.view(1);
            expect(await _until(() => tiles().isEmpty), isTrue, reason: 'tile 放掉了');
            await h.quiet(what: '放掉之后');
          } else {
            expect(tiles(), isNotEmpty, reason: '还在宽限期里');
          }
          final session = h.notifier.debugLiveSession, maskSession = h.notifier.debugLiveMaskSession;
          expect(session, isNotNull);
          expect(maskSession != null, mask);
          final cache = h.container.read(renderCacheProvider);
          final held = cache.debugHeldEntries;
          int opens() => h.notifier.debugSelEvents.where((e) => e.$1 == 'open').length;
          final opened = opens();
          expect(opened, greaterThan(0));

          expect(await _until(() => tiles().isEmpty), isTrue, reason: 'tile 放掉了');
          await h.quiet(what: '放掉之后');
          // 过了又一个宽限期：没有来回触发
          await Future<void>.delayed(const Duration(milliseconds: 2200));
          await h.quiet(what: '又过了一会儿');
          expect(tiles(), isEmpty);
          expect(opens(), opened, reason: '没有再开会话');
          expect(identical(h.notifier.debugLiveSession, session), isTrue, reason: '会话不重开');
          expect(identical(h.notifier.debugLiveMaskSession, maskSession), isTrue, reason: '蒙版那一侧的也不重开');
          expect(held.containsAll(cache.debugHeldEntries), isTrue, reason: '留着的检查点没有多');
          expect(h.notifier.debugLiveReady, isTrue);

          final s = walk(47, 1.6, id: 's_fit');
          h.notifier.liveStart(intent);
          await paint(h, s, const [1], p, trace: true);
          expect(h.notifier.debugLiveShownPoints, 1, reason: '第一帧就是真实结果');
          expect(identical(h.notifier.debugLiveSession, session), isTrue);
          await paint(h, s, const [30], p, trace: true);
          final part = p.apply(doc, strokePrefix(s, 30));
          await h.expectLiveShows(part, 'M⑳ 补 前 30 个点');
          if (mask) await h.expectMaskShows(part, _local, 'M⑳ 补 前 30 个点');
          h.notifier.liveCancel();
          await h.quiet(what: '放弃');
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }

    test('M⑮ 平移回看过的地方、蒙版提示那一半出错（它的 shader 没有加载上）：从缓存补上的效果 tile 照常显示', () async {
      // 局部调整的效果是中性的：效果那一侧的图里没有它，用不到 mask_compose；它的蒙版显示用得到
      final all = await loadShaderRegistry();
      final h = await ViewportHarness.create(
        image: image,
        display: _display,
        idleEdge: 130,
        draggingEdge: 70,
        overrides: [shaderRegistryProvider.overrideWith((ref) async => all.without({ShaderId.maskCompose}))],
      );
      addTearDown(h.dispose);
      final d = EditDocument(
        source: doc.source,
        locals: [
          localOf(_local.value, [
            BrushComponent(
              id: _comp,
              strokes: [strokeOf('s_m15', const [Vec2(60, 50), Vec2(240, 170), Vec2(420, 260)], radius: 40)],
            ),
          ], const {}),
        ],
      );
      h.setDoc(d);
      final zoom = zoomFor(h, d, 0);
      const first = Offset(0.3, 0.3), second = Offset(0.7, 0.7);
      h.view(zoom, first);
      await h.quiet(what: 'M⑮ 第一处');
      final seen = h.visible(d, 0).toSet();
      h.view(zoom, second);
      await h.quiet(what: 'M⑮ 第二处');
      expect(seen.difference(h.visible(d, 0).toSet()), isNotEmpty, reason: '平移之后要有离开视口的 tile');
      h.notifier.showMask(_local);
      await h.quiet(what: 'M⑮ 打开蒙版提示');
      expect(h.state.maskBase, isNull, reason: '蒙版显示的 shader 缺着：这个用例靠它让蒙版那一半出错');
      h.view(zoom, first);
      await h.quiet(what: 'M⑮ 平移回去');
      await pumpFrame();
      for (final e in h.state.tiles.entries) {
        expect(e.value.debugDisposed, isFalse, reason: '画面上的 tile ${e.key} 被释放了');
      }
      await h.expectShowsCurrent('M⑮ 平移回去');
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}
