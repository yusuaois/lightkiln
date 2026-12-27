// 调度的随机测试（阶段 6 子步骤 h）：渲染缓存的随机测试（render_cache_random_test.dart）扩展到调度。
//
// 在 ProviderContainer 里驱动真的预览区调度（ViewportRenderNotifier：基层、可见的 tile、预加载、让路、取消）、
// 真的执行器和渲染缓存。对一份文档做随机的序列，每一步随机做一件事：
//   编辑（调色、降噪 / 锐化、画笔、局部调整、修饰、几何、撤销 / 重做——与缓存的随机测试同一套）；
//   缩放（换显示的层）、平移（换可见的 tile）；
//   拖滑块（拖动途中连着改几次，松手）；画笔交互（落下 … 抬起，期间预加载让路）；
//   实时的一笔（阶段 7b）：落下、随机分帧（有的帧不等它算完）、途中偶尔改视口 / 改调色，然后提交、放弃，或者
//   提交之后马上撤销。像 overlay 那样连同显示坐标交上去（会话没备好的帧画面上是笔迹，松手时还是笔迹的留到文档
//   里有这一笔），一半的笔带着蒙版提示的槽（松手后留着的那一张 ≡ 蒙版的冷渲染）。
//   第四个种子的源图像 RAW：界面上拿着金字塔的第 1 层，全尺寸的像素在某一笔的中途才挂上（之前只有基层）。
//   第五、六个种子是修饰笔画的（第四个会话上半）：三步里两步是一笔实时的修饰笔画，仿制、历史画笔、修复、污点修复
//   轮着（每个种子每种不少于 5 笔；历史画笔有时用文档里已有的快照，有时随这一笔写进一个取自更早的历史的快照；
//   污点修复的源点两步之后才「搜回来」，这期间接着画下一笔）；第六个的源图像 RAW，像素在一笔修饰的中途挂上。
//   第七、八个种子随机地开关蒙版提示、换显示哪个局部调整的（7d）；种子 16 也是，而且拖滑块那一步拖的是显示着蒙版提示的
//   那个局部调整的强度（7d 第二个会话：拖动中改到了蒙版，蒙版提示只按整图显示，松手之后蒙版 tile 整批到齐再换上）。
//   种子 20、21 的文档带恢复历史画面（21 是两层嵌套的快照）：编辑里一半是它自己的几种，快照里一笔污点修复写回。
// 每一步之后随机地：不等（上一步还没渲染完就做下一步）、等一小会儿（渲染到一半）、或者等到全部静止。
// 断言：
//   ① 静止之后的画面（基层 + 视口里的 tile）与不带缓存的冷渲染**逐位相同**——被打断、过时的结果没有上屏，
//      留在缓存里的中间结果没有被错用；
//   ② 任何时刻，画面报告「到齐了」时它显示的一定是当前的文档；
//   ③ 收场之后没有泄漏的图句柄、没有没结束的渲染、调度器里没有任务、节流器没有悬着的标记。
// 前三个种子各用一种配置（阶段 6 子步骤 h 的收尾）：拖滑块途中 tile 粗一层（Android 上默认开）开 / 关，
// 预加载「tile 太贵就不画视口外那一圈」按默认的上限 / 不设上限。
// 种子固定（失败时报种子、第几步、做了什么，能原样重放）。步数：SCHEDULE_STEPS（默认 45）× 6 个种子（恢复历史画面的两个种子各两倍）；
// 主机、Windows GPU、手机（设备套件的 sched 组）都跑。真机上按帧限量默认开着，这里也就连它一起测了。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/retouch_tools.dart';
import 'package:e4pix/core/registry/spot_heal_edits.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/random_session.dart';
import '../../helpers/viewport_harness.dart';

const int _w = 480, _h = 320;
const int _steps = int.fromEnvironment('SCHEDULE_STEPS', defaultValue: 45);

/// 显示尺寸：缩放 1 时画面占 120×80 个物理像素上下（基层 LOD 2 正好够），放大 2 倍要 LOD 1，4 倍要 LOD 0
const _display = Size(40, 80 / 3);

/// 恢复历史画面的种子：快照里那一笔还没有源点的污点修复
const _restoreSpot = NodeId('s_hr_spot');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ui.Image image;

  setUpAll(() async {
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
    // 着色器预热要靠真的帧一步一步走，测试里不走（它建的图会被数成泄漏）
    ViewportRenderNotifier.debugWarmup = false;
  });
  final coarseDefault = ViewportRenderNotifier.dragCoarserTiles;
  final maxTileMsDefault = ViewportRenderNotifier.prefetchMaxTileMs;
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    ViewportRenderNotifier.debugWarmup = true;
    ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    image.dispose();
  });

  /// 恢复历史画面的种子从这份开始：`historyRestoreDocs` 的 [name]，快照 `h_r1` 里多一笔还没有源点的污点修复
  EditDocument restoreStart(String name) {
    final d = historyRestoreDocs(_w, _h)[name]!;
    const id = NodeId('h_r1');
    final snap = d.snapshots[id]! as HistorySnapshot;
    final spot = RetouchStroke(
      stroke: strokeOf(_restoreSpot.value, [const Vec2(_w / 2 + 20, _h / 2 + 10)], radius: 9),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final retouch = EditDocument(source: d.source, retouch: snap.retouch).appendRetouchStroke(spot).retouch;
    return d.copyWith(snapshots: {...d.snapshots, id: snap.withRetouch(retouch)});
  }

  EditDocument start({String? restore}) {
    if (restore != null) return restoreStart(restore);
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

  /// [raw]：源图像 RAW——界面上拿着的是金字塔的第 1 层，全尺寸的像素到某一笔的中途才挂上（之前不能渲染全尺寸：
  /// 放大了也只有基层）
  /// [retouchSeed]：修饰笔画的种子（三步里两步是一笔实时的修饰笔画，四种工具轮着）
  /// [maskDragSeed]（7d 第二个会话）：拖滑块的那一步拖的是显示着蒙版提示的那个局部调整的强度（改到它的蒙版：蒙版提示
  /// 拖动中只按整图显示，松手之后蒙版 tile 整批到齐再换上）；没有显示蒙版提示时照旧拖曝光。不多取随机数
  Future<void> session(
    int seed, {
    bool raw = false,
    bool retouchSeed = false,
    bool maskSeed = false,
    bool maskDragSeed = false,
    bool maskPanSeed = false,
    bool gateSeed = false,
    String? restore,
    int steps = _steps,
  }) async {
    // 先跑一遍：进程里共用、不释放的东西（占位的 sampler 图……）不算泄漏
    final warm = await ViewportHarness.create(image: image, display: _display, idleEdge: 130, draggingEdge: 70);
    warm.setDoc(start(restore: restore));
    warm.view(2);
    await warm.quiet(what: '预热');
    SourcePixels? px;
    ui.Image? level;
    if (raw) {
      final own = px = await sourcePixelsOf(image);
      level = await pyramidLevelFromPixels(warm.shaders, own, 1);
      SourcePixels.attach(level, null);
      addTearDown(() {
        SourcePixels.attach(level!, null);
        level.dispose();
        px!.release();
      });
    }
    await warm.dispose();

    final live = LiveImages(traces: const bool.fromEnvironment('LEAK_TRACES'));
    addTearDown(live.stop);
    final runs0 = DocRenderExecutor.debugLiveRuns;
    final h = await ViewportHarness.create(
      image: level ?? image,
      display: _display,
      idleEdge: 130,
      draggingEdge: 70,
      fullSource: !raw,
    );
    // gateSeed：画笔组件带自动蒙版的参数（调用方打开 `DocGraphBuilder.debugAutoMask`）
    final first = start(restore: restore);
    final s = RandomEditSession(seed, gateSeed ? withAutoMask(first) : first, w: _w, h: _h);
    final rnd = math.Random(seed * 7919 + 1);
    // 实时的一笔后来加的几样（带不带显示坐标、蒙版提示的槽、松手后等不等）另用一个随机序列：原来那一串操作不变
    final rnd2 = math.Random(seed * 104729 + 7);
    // 蒙版提示的种子（7d）：随机地开关蒙版提示、换显示哪个局部调整的——再另用一个随机序列（别的种子不取它）
    final rnd3 = math.Random(seed * 15485863 + 11);
    var maskToggles = 0, maskViewsChecked = 0, maskDrags = 0;
    // 平移 → 撤销 → 拖滑块的种子：它那几步的等待另用一个随机序列
    final rnd4 = math.Random(seed * 32452843 + 13);
    var panBacks = 0;
    // 恢复历史画面的种子：静止时核对的画面里有几次带着生效的恢复历史画面
    var restoreChecks = 0;
    // 恢复历史画面的种子：带着生效的恢复历史画面开出了实时会话的笔数，其中画进它自己的蒙版的
    var restoreSessions = 0, restoreOwn = 0;
    var zoom = 1.0;
    var center = const Offset(0.5, 0.5);
    var interrupted = 0, checked = 0, maxTiles = 0, lives = 0;
    var withDisplay = 0, withMask = 0, masksChecked = 0, keptTraces = 0, retouches = 0, heals = 0;
    var clones = 0, histories = 0, spotsThenNext = 0;
    // 像素挂上了没有、是不是在一笔的中途挂上的
    var attached = !raw, attachedInStroke = false;
    final unpromoted0 = LiveSession.debugUnpromoted;
    // 最近一次「提交之后马上撤销」过了多久（见 check）
    final sinceUndone = Stopwatch();

    String where(int i) =>
        '种子 $seed，第 $i 步（${s.log.isEmpty ? '开始' : s.log.last}）\n'
        '最近的操作：${s.log.skip(math.max(0, s.log.length - 14)).join(' → ')}';

    // ② 画面报告「到齐了」时显示的一定是当前的文档
    String? violation;
    final sub = h.container.listen(viewportRenderProvider, (_, st) {
      if (st.complete && !identical(st.shownDoc, h.doc)) violation ??= '画面报告到齐，但显示的不是当前文档（${s.log.length} 个操作之后）';
    });

    h.setDoc(s.doc);
    h.view(zoom, center);

    // 污点修复（阶段 7c 第三段）：提交的是没有源点的一笔（渲染里跳过），源点过后才「搜回来」——这里在两步之后
    // （这期间照常做别的：搜索还没回来就接着做下一步），最迟在核对之前。搜回来时这一笔已经不在当前文档里
    // （撤销了）：结果丢掉。两笔里一笔搜不到（偶数的种子从第一笔起）：从每一条历史里去掉（`DocumentNotifier.rewriteHistory` 的做法）。
    // 写回与 `SpotHealResolver` 相同：同一笔到处一个结果——当前修饰层和每个历史快照（历史画笔从一条更早的历史新建快照时，
    // 那里的这一笔可能还没有源点）；只剩在快照里的一笔照样「搜回来」
    final spotsPending = <(NodeId, int)>[];
    var stepNow = 0, spots = 0, spotsGone = 0, spotsResolved = 0, spotsInSnapshots = 0;
    void resolveSpots({bool all = false}) {
      // 修饰的种子：核对之前，当前文档里（修饰层和快照）还没有源点的每一笔都搜回来——解析器看的是当前文档（撤销之后又
      // 重做回来的、随机编辑里加的、快照里的都会搜）
      if (all && retouchSeed) {
        for (final id in s.doc.pendingSpotHeals) {
          if (!spotsPending.any((e) => e.$1 == id)) spotsPending.add((id, stepNow));
        }
      }
      for (final e in [...spotsPending]) {
        if (!all && e.$2 > stepNow) continue;
        spotsPending.remove(e);
        final id = e.$1;
        if (!s.doc.hasPendingSpotHeal(id)) continue;
        // 历史里有快照带着还没有源点的这一笔（快照是在它搜回来之前拍的）：写回要连快照一起改
        if (s.history.any((d) => d.snapshots.values.any((v) => v is HistorySnapshot && v.retouch.readableStrokes.any(
            (r) => r.id == id && r.data is SpotHealData && (r.data as SpotHealData).isPending)))) {
          spotsInSnapshots++;
        }
        final gone = (seed + spotsGone + spotsResolved).isEven;
        final offset = Vec2(34.0 + 9 * (spotsResolved % 5), -28.0 + 11 * (spotsResolved % 4));
        EditDocument f(EditDocument d) => gone ? d.withoutPendingSpotHeal(id) : d.withSpotHealOffset(id, offset);

        for (var k = 0; k < s.history.length; k++) {
          s.history[k] = f(s.history[k]);
        }
        s.doc = s.history[s.at];
        gone ? spotsGone++ : spotsResolved++;
        s.log.add(gone ? '污点修复搜不到：撤掉' : '污点修复的源点写回');
        h.setDoc(s.doc);
      }
    }

    Future<void> check(int i) async {
      // 静止之后画面上不该有笔迹：还没有源点的污点修复的笔迹是留着的，先让它们的搜索回来
      resolveSpots(all: true);
      if (retouchSeed) {
        expect(s.doc.pendingSpotHeals, isEmpty, reason: '${where(i)}：还有没有源点的污点修复（修饰层或历史快照里）');
      }
      await h.quiet(what: where(i));
      expect(violation, isNull, reason: where(i));
      await h.expectShowsCurrent(where(i));
      if (s.doc.locals.any((l) => l.effect is HistoryRestoreEffect && DocGraphBuilder.localApplies(l, s.doc))) {
        restoreChecks++;
      }
      // 蒙版提示的种子：显示着的蒙版提示 ≡ 当前文档的冷渲染；那个局部调整没有可显示的蒙版（删了、组件全关）时一张都没有
      final ml = h.state.maskLocal;
      if (maskSeed && ml != null) {
        if (DocGraphBuilder.build(s.doc, maskLocal: ml).maskEnd.containsKey(ml)) {
          await h.expectMaskShows(s.doc, ml, '${where(i)}：蒙版提示');
          maskViewsChecked++;
        } else {
          expect(h.state.maskTiles.isEmpty && h.state.maskBase == null, isTrue, reason: '${where(i)}：没有可显示的蒙版，却有图');
        }
      }
      // 提交之后马上撤销的一笔：两次改动落在同一轮里，预览区没有见过带着这一笔的文档，松手时留着的笔迹由它自己
      // 松手后 1 秒的那一次核对撤掉（这期间文档又变了的话当场撤）。静止只等 200 ms，核对可能还没有到：等过它再看。
      // 松手时会话没备好才有这样的笔迹（平板上撞到过：种子 2 第 9 步）
      while (h.state.liveTraces.isNotEmpty && sinceUndone.isRunning && sinceUndone.elapsedMilliseconds < 1500) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      sinceUndone.stop();
      // 笔迹兜底（7b 第四段）：安静下来之后画面上没有笔迹
      expect(h.state.liveTraces, isEmpty, reason: '${where(i)}：还有笔迹（${h.notifier.debugBusy}）');
      maxTiles = math.max(maxTiles, h.state.tiles.length);
      checked++;
    }

    /// 历史画笔的放法：有时用文档里已有的快照，有时新建一个取自更早一条历史的快照、随这一笔写进文档（overlay
    /// 第一次用一个历史源时也是这样）
    BrushStrokePlacement historyPlacement() {
      final snaps = [for (final e in s.doc.snapshots.entries) if (e.value is HistorySnapshot) e.key];
      if (snaps.isNotEmpty && rnd2.nextBool()) return placeHistory(snaps[rnd2.nextInt(snaps.length)]);
      // 修饰的种子里有污点修复还没搜回来时：从当前这一条新建（快照里那一笔还没有源点，写回时要连快照一起改）
      final from = retouchSeed && spotsPending.isNotEmpty ? s.history[s.at] : s.history[rnd2.nextInt(s.at + 1)];
      return placeHistory(
        NodeId('h_live_$histories'),
        snapshot: HistorySnapshot(
          label: 'live',
          at: DateTime.utc(2026, 12, 1).add(Duration(minutes: histories)),
          fromRevision: from.revision,
          develop: from.develop,
          retouch: from.retouch,
        ),
      );
    }

    /// 实时的一笔：返回 false = 这份文档没有画笔组件，没有做。[attachNow]：这一笔的中途把全尺寸的像素挂上
    Future<bool> liveStroke({bool attachNow = false}) async {
      final at = retouchSeed ? null : s.brushTarget();
      if (!retouchSeed && at == null) return false;
      // 三笔里一笔是修饰笔画（仿制，阶段 7c）：同一套接口，放法不同（落在修饰层里），没有蒙版提示。修饰的种子里每一笔都是
      final retouch = retouchSeed || rnd2.nextInt(3) == 0;
      if (retouch) retouches++;
      // 一半的笔带着蒙版提示的槽（overlay 开着蒙版提示：报给预览区，蒙版提示由视口出，7d）。别的笔落笔前蒙版提示关着
      final masked = !retouch && rnd2.nextBool();
      if (masked) withMask++;
      h.notifier.showMask(masked ? at!.local : null);
      // 修饰笔画里每两笔有一笔是修复（7c 第二个会话；不另取随机数：别的步骤的序列不变）：结果不逐帧，先出笔迹，
      // 结果算完一次换一次；落笔前估的外圈有时是 0（走到「现扩」）
      // 修饰笔画里每三笔有一笔是污点修复（7c 第三个会话；同样不另取随机数）：不开会话，只出笔迹，提交的是没有
      // 源点的一笔
      // 修饰的种子：仿制、历史画笔、修复、污点修复轮着
      final kind = !retouch
          ? null
          : retouchSeed
          ? const ['clone', 'history', 'heal', 'spot'][(retouches - 1) % 4]
          : retouches % 3 == 0
          ? 'spot'
          : retouches.isEven
          ? 'heal'
          : 'clone';
      final spot = kind == 'spot';
      if (spot) spots++;
      final heal = kind == 'heal';
      if (heal) heals++;
      final history = kind == 'history';
      if (history) histories++;
      if (kind == 'clone') clones++;
      final offset = retouch ? Vec2(20.0 + rnd2.nextInt(60), -40.0 + rnd2.nextInt(80)) : Vec2.zero;
      final intent = spot
          ? LiveBrushIntent(placeSpot(), traceOnly: true)
          : heal
          ? LiveBrushIntent(placeHeal(offset), lags: true, retouchReach: heals.isEven ? 0 : 24)
          : history
          ? LiveBrushIntent(historyPlacement())
          : retouch
          ? LiveBrushIntent(placeClone(offset))
          : LiveBrushIntent(placeInto(at!.local, at.comp), mask: masked ? LiveMaskTarget(at.local) : null);
      // 像 overlay 那样连同显示坐标交上去（偶尔不带：别的调用方）。这里不看笔迹画在哪里，坐标按没有几何的文档换算
      final display = rnd2.nextInt(6) != 0;
      if (display) withDisplay++;
      final unpromoted = LiveSession.debugUnpromoted;
      // 碰到了带颜色门的画笔笔画（`LiveGateTouched`）：这一笔没有会话了，不等它
      final gateTouches = LiveSession.debugGateTouches;
      // 有时提前备（选中了画笔、过了一会儿才落笔），有时落笔时现开
      if (rnd.nextBool()) {
        h.notifier.liveArm(intent);
        await Future<void>.delayed(Duration(milliseconds: rnd.nextInt(120)));
      }
      h.scheduler.interactionBegan();
      final p = h.notifier.liveStart(intent);
      final points = 3 + rnd.nextInt(44);
      final stroke = s.liveStroke(points);
      for (var k = 0; k < points;) {
        k = math.min(points, k + 1 + rnd.nextInt(12));
        final part = strokePrefix(stroke, k);
        if (display) {
          const c2d = 40 / _w;
          h.notifier.liveUpdate(
            part,
            display: [for (var j = 0; j < part.points.length; j++) Offset(part.points[j].x * c2d, part.points[j].y * c2d)],
            displayWidth: 2 * part.radius * c2d,
          );
        } else {
          h.notifier.liveUpdate(part);
        }
        if (attachNow && !attached) {
          // 后台解码完成：像素挂在同一张图上（句柄、源图身份不变），这张图从此可以渲染全尺寸
          attached = attachedInStroke = true;
          s.log.add('涂抹中全尺寸的像素挂上');
          SourcePixels.attach(level!, px);
          h.setFullSource(true);
        }
        // 一帧；有时等它算完，有时下一个点接着就来
        if (rnd.nextInt(3) == 0 && LiveSession.debugGateTouches == gateTouches) {
          await h.liveFrame();
        } else {
          await pumpFrame();
          await Future<void>.delayed(Duration(milliseconds: rnd.nextInt(25)));
        }
        final e = rnd.nextInt(30);
        if (e == 0) {
          // 途中视口变了
          zoom = const [1.0, 2.0, 4.0][rnd.nextInt(3)];
          center = Offset(0.2 + 0.6 * rnd.nextDouble(), 0.2 + 0.6 * rnd.nextDouble());
          s.log.add('涂抹中缩放 ×$zoom');
          h.view(zoom, center);
        } else if (e == 1) {
          // 途中文档变了（别处改了调色）
          s.commit('涂抹中改调色', s.doc.copyWith(develop: s.doc.develop.copyWith(exposure: s.doc.develop.exposure + 0.07)));
          h.setDoc(s.doc);
        }
      }
      if (restore != null &&
          (h.notifier.debugLiveSession?.affects ?? false) &&
          s.doc.locals.any((l) => l.effect is HistoryRestoreEffect && DocGraphBuilder.localApplies(l, s.doc))) {
        restoreSessions++;
        if (!retouch && s.doc.localById(at!.local)?.effect is HistoryRestoreEffect) restoreOwn++;
      }
      final end = rnd.nextInt(10);
      if (end < 2) {
        h.notifier.liveCancel();
        s.log.add('实时的一笔：放弃');
      } else {
        final fin = strokeCommitted(stroke);
        h.notifier.liveCommit(fin);
        s.commit('实时的一笔（$points 点）', p.apply(s.doc, fin));
        h.setDoc(s.doc);
        lives++;
        // 修饰的种子：五步之后才搜回来，这期间的历史画笔从一条带着它的历史新建快照（快照里的这一笔还没有源点）
        if (spot) spotsPending.add((fin.id, stepNow + (retouchSeed ? 5 : 2)));
        if (end == 2) {
          // 提交之后马上撤销
          s.at -= 1;
          s.doc = s.history[s.at];
          s.log.add('马上撤销');
          h.setDoc(s.doc);
          sinceUndone
            ..reset()
            ..start();
        }
      }
      h.scheduler.interactionEnded();
      if (h.state.liveTraces.isNotEmpty) keptTraces++;
      if (masked && end > 2 && rnd2.nextBool()) {
        // 蒙版提示：松手后显示的（晋升出来的连同键换进视口的那几张，7d）≡ 提交后的文档的蒙版的冷渲染。没有晋升的笔
        // （松手时还是笔迹、请求的属性对不上）留着的是最后一帧、到正常的渲染换掉为止，不比
        await h.quiet(what: '${where(s.log.length)}：实时的一笔之后');
        if (h.state.maskLocal == at!.local && LiveSession.debugUnpromoted == unpromoted) {
          await h.expectMaskShows(s.doc, at.local, '${where(s.log.length)}：松手后的蒙版提示');
          masksChecked++;
        }
      }
      if (rnd.nextInt(4) == 0) h.notifier.liveArm(null);
      return true;
    }

    /// 放大着、蒙版提示按 tile 显示：平移到看得见的 tile 只剩一部分的位置 → 撤销只碰到视口外那些 tile 的一笔 → 拖曝光，
    /// 都不等；松手（文档还是最后一次预览的那一份）之后平移回去，核对。这一步做不了（没有带画笔组件的局部调整……）时为 false
    Future<bool> panUndoDrag(int i) async {
      final l = s.editableLocals.where((l) => l.components.any((c) => c is BrushComponent)).firstOrNull;
      if (l == null) return false;
      const z = 4.0, c0 = Offset(0.5, 0.5);
      final lod = h.displayLod(s.doc, z);
      if (lod >= h.notifier.baseLodFor(s.doc, dragging: false)) return false;
      final v0 = h.visibleAt(s.doc, lod, z).toSet();
      Offset? away;
      var v1 = <TileId>{};
      search:
      for (var dy = -14; dy <= 14; dy++) {
        for (var dx = -14; dx <= 14; dx++) {
          final c = Offset(0.5 + dx / 100, 0.5 + dy / 100);
          final v = h.visibleAt(s.doc, lod, z, c).toSet();
          if (v.length < v0.length && v0.containsAll(v)) {
            away = c;
            v1 = v;
            break search;
          }
        }
      }
      if (away == null) return false;
      // 样例文档没有几何：输出层的像素 × 2^lod 就是 C
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, lod);
      final k = (1 << lod).toDouble();
      final off = v0.difference(v1).map(layer.rectOf).where((r) => r.right - r.left >= 60 && r.bottom - r.top >= 60).firstOrNull;
      if (off == null) return false;
      final box = ui.Rect.fromLTRB((off.left + 22) * k, (off.top + 22) * k, (off.right - 22) * k, (off.bottom - 22) * k);
      final before = s.doc;
      final st = walkStroke(
        rnd4.nextInt(1 << 30),
        Vec2(box.center.dx, box.center.dy),
        within: box,
        id: s.id('s'),
        points: 16,
        radius: 4 * k,
        step: 2 * k,
      );
      final comp = l.components.whereType<BrushComponent>().first.id;
      s.commit('视口外的一笔', placeInto(l.id, comp).apply(before, strokeCommitted(st)));
      h.setDoc(s.doc);
      h.notifier.showMask(l.id);
      zoom = z;
      center = c0;
      h.view(z, c0);
      await h.quiet(what: '${where(i)}：正中的一屏');
      center = away;
      h.view(z, away);
      s.commit('平移、撤销视口外的那一笔', before);
      h.setDoc(s.doc);
      h.setDragging(true);
      var d = before;
      for (var n = 1; n <= 3; n++) {
        d = before.copyWith(develop: before.develop.copyWith(exposure: before.develop.exposure + 0.1 * n));
        h.setDoc(d);
        await Future<void>.delayed(Duration(milliseconds: rnd4.nextInt(40)));
      }
      s.commit('拖滑块松手', d);
      h.setDoc(s.doc);
      h.setDragging(false);
      if (rnd4.nextBool()) await Future<void>.delayed(Duration(milliseconds: rnd4.nextInt(300)));
      center = c0;
      s.log.add('平移回去');
      h.view(z, c0);
      await check(i);
      panBacks++;
      return true;
    }

    // 恢复历史画面的种子：一半的编辑换成它自己的几种（与渲染缓存的随机测试「恢复历史画面」一组相同），另用一个随机序列
    final rnd5 = math.Random(seed * 49979687 + 17);
    final removedRestores = <LocalAdjustment>[];
    var restoreEdits = 0, restoreStrokes = 0;
    var spotWritten = false;
    void writeSnapshotSpot() {
      spotWritten = true;
      s.commit('快照里的污点修复写回', s.doc.withSpotHealOffset(_restoreSpot, const Vec2(60, -30)));
    }

    void restoreEdit() {
      restoreEdits++;
      final d = s.doc;
      final mine = [for (final l in d.locals) if (l.effect is HistoryRestoreEffect) l.id];
      final target = mine.isEmpty ? null : mine[rnd5.nextInt(mine.length)];
      EditDocument mapTarget(LocalAdjustment Function(LocalAdjustment l) f) =>
          d.copyWith(locals: [for (final l in d.locals) l.id == target ? f(l) : l]);
      switch (rnd5.nextInt(7)) {
        case 0: // 删掉 / 放回（排在中间）
          if (target != null && rnd5.nextBool()) {
            removedRestores.add(d.localById(target)!);
            s.commit('删掉恢复历史画面 ${target.value}', d.removeLocal(target));
          } else if (removedRestores.isNotEmpty) {
            final l = removedRestores.removeLast();
            s.commit('放回恢复历史画面 ${l.id.value}', d.copyWith(locals: [...d.locals]..insert(math.min(1, d.locals.length), l)));
          }
        case 1: // 换快照
          if (target != null) {
            final snaps = [for (final e in d.snapshots.entries) if (e.value is HistorySnapshot) e.key];
            final next = snaps[rnd5.nextInt(snaps.length)];
            s.commit('换快照 ${target.value} → ${next.value}', mapTarget((l) => l.copyWith(effect: HistoryRestoreEffect(next))));
          }
        case 2: // 改当前的调色
          s.commit('改当前的曝光', d.copyWith(develop: d.develop.copyWith(exposure: rnd5.nextDouble() * 2 - 1)));
        case 3: // 往它的画笔里加一笔
          if (target != null) {
            final p = Vec2(rnd5.nextDouble() * _w, rnd5.nextDouble() * _h);
            final stroke = strokeOf('s_hr_x${restoreStrokes++}', [p, p + const Vec2(40, 25)], radius: 20 + rnd5.nextDouble() * 30);
            s.commit(
              '往 ${target.value} 的画笔里加一笔',
              mapTarget((l) {
                final i = l.components.indexWhere((c) => c is BrushComponent);
                if (i < 0) return l.addComponent(BrushComponent(id: NodeId('c_hr_x$restoreStrokes'), strokes: [stroke]));
                final b = l.components[i] as BrushComponent;
                return l.updateComponent(b.id, (_) => b.copyWith(strokes: [...b.strokes, stroke]));
              }),
            );
          }
        case 4: // 快照里那一笔污点修复写回（只有第一次有东西可写）
          writeSnapshotSpot();
        case 5 || 6: // 撤销 / 重做
          s.undoRedo();
      }
    }

    for (var i = 1; i <= steps; i++) {
      stepNow = i;
      resolveSpots();
      // 恢复历史画面的种子：走到一半时快照里那一笔还没写回过就写回
      if (restore != null && !spotWritten && i == steps ~/ 2) {
        writeSnapshotSpot();
        h.setDoc(s.doc);
      }
      if (maskPanSeed && i % 5 == 3 && await panUndoDrag(i)) continue;
      final n = rnd.nextInt(100);
      // 像素还没有挂上：走过三分之一之后的第一笔，在它的中途挂上（这份文档没有画笔组件时等下一步）
      final attachNow = !attached && i > steps ~/ 3;
      // 修饰的种子：三步里两步是一笔（其余的步照原来的比例）
      final liveNow = retouchSeed ? n % 3 != 0 : n < 12;
      // 上一步是污点修复、源点还没有搜回来：这一步照常做（搜索还没回来就接着做下一步）
      if (spotsPending.isNotEmpty) spotsThenNext++;
      // 蒙版提示的种子：四步里约一步开关一次蒙版提示、换显示哪个局部调整的（overlay 在选中项、开关变了时就是这样报的）
      if (maskSeed && rnd3.nextInt(4) == 0) {
        final ids = [for (final l in s.doc.locals) if (!l.isPlaceholder) l.id];
        final pick = ids.isEmpty || rnd3.nextInt(3) == 0 ? null : ids[rnd3.nextInt(ids.length)];
        h.notifier.showMask(pick);
        s.log.add('蒙版提示 → ${pick?.value}');
        maskToggles++;
      }
      if ((liveNow || attachNow) && await liveStroke(attachNow: attachNow)) {
        // 实时的一笔
      } else if (n < 52) {
        final before = s.doc;
        if (restore != null && rnd5.nextBool()) {
          restoreEdit();
        } else {
          s.step();
        }
        if (!identical(s.doc, before)) h.setDoc(s.doc);
      } else if (n < 67) {
        zoom = const [1.0, 1.4, 2.0, 2.6, 4.0, 5.0][rnd.nextInt(6)];
        center = Offset(0.2 + 0.6 * rnd.nextDouble(), 0.2 + 0.6 * rnd.nextDouble());
        s.log.add('缩放 ×$zoom');
        h.view(zoom, center);
      } else if (n < 82) {
        center = Offset(0.15 + 0.7 * rnd.nextDouble(), 0.15 + 0.7 * rnd.nextDouble());
        s.log.add('平移');
        h.view(zoom, center);
      } else if (n < 92) {
        // 拖滑块：拖动途中连着改几次（预览 / tile 跟着画），松手时是最后的值
        s.log.add('拖滑块');
        h.setDragging(true);
        final base = s.doc;
        var d = base;
        // 拖动中改蒙版的种子：拖显示着蒙版提示的那个局部调整的强度
        final ml = maskDragSeed ? h.state.maskLocal : null;
        final mLocal = ml == null ? null : base.localById(ml);
        final dragMask = mLocal != null && !mLocal.isPlaceholder;
        if (dragMask) {
          s.log.add('拖的是 ${ml!.value} 的强度');
          maskDrags++;
        }
        for (var k = 0, m = 3 + rnd.nextInt(4); k < m; k++) {
          d = dragMask
              ? base.updateLocal(ml!, (l) => l.copyWith(amount: (l.amount - 0.12 * (k + 1)).clamp(0.05, 1.0)))
              : base.copyWith(develop: base.develop.copyWith(exposure: base.develop.exposure + 0.1 * (k + 1)));
          h.setDoc(d);
          await Future<void>.delayed(Duration(milliseconds: rnd.nextInt(45)));
        }
        s.commit('拖滑块松手', d);
        h.setDoc(s.doc);
        h.setDragging(false);
      } else {
        // 画笔交互：落下 … 抬起时提交一笔
        s.log.add('画笔交互');
        h.scheduler.interactionBegan();
        await Future<void>.delayed(Duration(milliseconds: 10 + rnd.nextInt(90)));
        final before = s.doc;
        s.brush();
        if (!identical(s.doc, before)) h.setDoc(s.doc);
        h.scheduler.interactionEnded();
      }
      // 之后：不等 / 等一小会儿（渲染到一半）/ 等到静止再核对
      final w = rnd.nextInt(100);
      if (w < 42) {
        interrupted++;
      } else if (w < 86) {
        interrupted++;
        await Future<void>.delayed(Duration(milliseconds: 1 + rnd.nextInt(80)));
      } else {
        await check(i);
      }
    }
    await check(steps);
    if (raw) expect(attachedInStroke, isTrue, reason: '种子 $seed：全尺寸的像素没有在一笔的中途挂上（这份文档一直没有画笔组件？）');
    if (maskSeed) {
      expect(maskToggles, greaterThanOrEqualTo(8), reason: '种子 $seed：只开关了 $maskToggles 次蒙版提示');
      expect(maskViewsChecked, greaterThanOrEqualTo(3), reason: '种子 $seed：静止时只核对了 $maskViewsChecked 次蒙版提示');
    }
    if (maskDragSeed) expect(maskDrags, greaterThanOrEqualTo(2), reason: '种子 $seed：只拖了 $maskDrags 次蒙版');
    if (restore != null) {
      expect(restoreEdits, greaterThanOrEqualTo(5), reason: '种子 $seed：恢复历史画面的编辑只做了 $restoreEdits 次');
      expect(restoreChecks, greaterThanOrEqualTo(3), reason: '种子 $seed：带生效的恢复历史画面只核对了 $restoreChecks 次');
      expect(restoreSessions, greaterThanOrEqualTo(3), reason: '种子 $seed：带生效的恢复历史画面只开出了 $restoreSessions 次实时会话');
      expect(restoreOwn, greaterThanOrEqualTo(1), reason: '种子 $seed：没有一笔实时画进恢复历史画面自己的蒙版');
      // ignore: avoid_print
      print('种子 $seed：带生效的恢复历史画面开出实时会话 $restoreSessions 笔，其中画进它的蒙版 $restoreOwn 笔');
      expect(spotWritten, isTrue);
    }
    if (maskPanSeed) expect(panBacks, greaterThanOrEqualTo(3), reason: '种子 $seed：「平移、撤销、拖滑块、平移回去」只做了 $panBacks 次');
    if (retouchSeed) {
      for (final (name, n) in [('仿制', clones), ('历史画笔', histories), ('修复', heals), ('污点修复', spots)]) {
        expect(n, greaterThanOrEqualTo(5), reason: '种子 $seed：$name只画了 $n 笔');
      }
      expect(spotsThenNext, greaterThan(0), reason: '种子 $seed：没有在污点修复的源点搜回来之前接着做下一步');
      expect(spotsInSnapshots, greaterThan(0), reason: '种子 $seed：没有一笔污点修复在写回时历史快照里也有（快照里的 pending 笔没有测到）');
      expect(s.doc.pendingSpotHeals, isEmpty, reason: '种子 $seed：结束时还有没有源点的污点修复（修饰层或历史快照里）');
    }
    final traceFrames = h.notifier.debugTraceFrames;

    // ③ 收场：没有泄漏
    sub.close();
    final scheduler = h.scheduler;
    await h.dispose();
    expect(scheduler.debugActiveTasks, 0, reason: '调度器里还有任务');
    expect(scheduler.debugWaiting, 0, reason: '还有等在检查点上的任务');
    expect(DocRenderExecutor.debugLiveRuns, runs0, reason: '还有没结束的渲染');
    expect(GpuPacer.debugOutstanding, 0, reason: '节流器还有悬着的标记');
    await live.settle();
    expect(live.created, greaterThan(100));
    expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放（一共建过 ${live.created} 个）\n${live.describe()}');
    // ignore: avoid_print
    print('种子 $seed：$steps 步（实时的一笔提交了 $lives 次：其中修饰笔画开了 $retouches 笔（仿制 $clones 笔，历史画笔 $histories 笔，修复 $heals 笔，污点修复 $spots 笔：源点写回 $spotsResolved、搜不到 $spotsGone，'
        '源点搜回来之前接着做了 $spotsThenNext 步，写回时历史快照里也有它 $spotsInSnapshots 笔）；带显示坐标 $withDisplay 笔、出了 $traceFrames 帧笔迹、松手时留着笔迹 '
        '$keptTraces 次；带蒙版提示 $withMask 笔、比了 $masksChecked 张；开关蒙版提示 $maskToggles 次、静止时核对蒙版提示 $maskViewsChecked 次'
        '${maskDragSeed ? '、拖动中改蒙版 $maskDrags 次' : ''}；'
        '没有晋升 ${LiveSession.debugUnpromoted - unpromoted0} 次'
        '${raw ? '；像素在一笔的中途挂上' : ''}），其中 $interrupted 步没等渲染完就接着做；核对了 $checked 次，'
        '画面上最多 $maxTiles 个 tile；'
        '建过 ${live.created} 个图句柄');
  }

  for (final (seed, coarse, ringLimit) in [(1, true, false), (2, false, true), (3, true, true)]) {
    test('随机的编辑 / 缩放 / 平移，中途打断（种子 $seed，拖动降层 ${coarse ? '开' : '关'}，'
        '预加载的上限 ${ringLimit ? '默认' : '不设'}）：静止后的画面 ≡ 冷渲染，没有泄漏', () async {
      ViewportRenderNotifier.dragCoarserTiles = coarse;
      ViewportRenderNotifier.prefetchMaxTileMs = ringLimit ? maxTileMsDefault : double.infinity;
      await session(seed);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('随机的编辑 / 缩放 / 平移，中途打断（种子 4，源图像 RAW：全尺寸的像素在一笔的中途才挂上）：'
      '静止后的画面 ≡ 冷渲染，没有泄漏', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(4, raw: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('随机的编辑 / 缩放 / 平移，中途打断（种子 5，修饰笔画：仿制、历史画笔、修复、污点修复轮着）：'
      '静止后的画面 ≡ 冷渲染，没有泄漏', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(5, retouchSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  for (final (seed, coarse) in [(7, true), (8, false)]) {
    test('随机的编辑 / 缩放 / 平移，中途打断（种子 $seed，蒙版提示：随机地开关、换显示哪个局部调整的，拖动降层 ${coarse ? '开' : '关'}）：'
        '静止后的画面和蒙版提示 ≡ 冷渲染，没有泄漏', () async {
      ViewportRenderNotifier.dragCoarserTiles = coarse;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
      await session(seed, maskSeed: true);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('随机的编辑 / 缩放 / 平移，中途打断（种子 16，蒙版提示：随机地开关、换显示哪个局部调整的，拖滑块拖的是显示着的那个局部调整的强度、'
      '拖动降层开）：静止后的画面和蒙版提示 ≡ 冷渲染，没有泄漏', () async {
    ViewportRenderNotifier.dragCoarserTiles = true;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(16, maskSeed: true, maskDragSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('随机的编辑 / 缩放 / 平移，中途打断（种子 17，蒙版提示：每几步来一次「平移到看得见的 tile 只剩一部分的位置、撤销视口外的一笔、'
      '拖曝光，都不等；松手之后平移回去」）：静止后的画面和蒙版提示 ≡ 冷渲染，没有泄漏', () async {
    ViewportRenderNotifier.dragCoarserTiles = false;
    ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
    await session(17, maskSeed: true, maskPanSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  for (final (seed, masks) in [(9, false), (13, true)]) {
    test('随机的编辑 / 缩放 / 平移，中途打断（种子 $seed，画笔组件带颜色门${masks ? '，蒙版提示随机地开关' : '，修饰笔画'}）：'
        '静止后的画面 ≡ 冷渲染，没有泄漏', () async {
      ViewportRenderNotifier.dragCoarserTiles = true;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
      DocGraphBuilder.debugAutoMask = true;
      addTearDown(() => DocGraphBuilder.debugAutoMask = false);
      await session(seed, maskSeed: masks, retouchSeed: !masks, gateSeed: true);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('随机的编辑 / 缩放 / 平移，中途打断（种子 6，修饰笔画，源图像 RAW：全尺寸的像素在一笔修饰的中途才挂上）：'
      '静止后的画面 ≡ 冷渲染，没有泄漏', () async {
    ViewportRenderNotifier.dragCoarserTiles = false;
    ViewportRenderNotifier.prefetchMaxTileMs = double.infinity;
    await session(6, raw: true, retouchSeed: true);
  }, timeout: const Timeout(Duration(minutes: 30)));

  // 恢复历史画面：一半的编辑是它自己的几种（新建 / 删、换快照、改当前的调色、往它的画笔里加一笔、快照里一笔污点修复
  // 写回、撤销重做），其余照旧（缩放、平移、拖滑块、预加载、实时的一笔——参数画笔、画进恢复历史画面的蒙版、修饰
  // 笔画都照常开会话）。种子 21 用两层嵌套的快照
  for (final (seed, doc, coarse) in [(20, 'restore', true), (21, 'nested', false)]) {
    test('随机的编辑 / 缩放 / 平移，中途打断（种子 $seed，恢复历史画面「$doc」，拖动降层 ${coarse ? '开' : '关'}）：'
        '静止后的画面 ≡ 冷渲染，没有泄漏', () async {
      ViewportRenderNotifier.dragCoarserTiles = coarse;
      ViewportRenderNotifier.prefetchMaxTileMs = maxTileMsDefault;
      await session(seed, restore: doc, steps: 2 * _steps);
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
