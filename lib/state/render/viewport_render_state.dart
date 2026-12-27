import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/geometry/raster_frame.dart' show pixelCenter;
import '../../core/geometry/view_transform.dart';
import '../../core/registry/retouch_tools.dart';
import '../../render/gpu_warmup.dart';
import '../../render/graph/intermediate_format.dart' show isRasterizationFailure;
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_graph.dart';
import '../../render/graph/v2/doc_lod.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../render/graph/v2/patch_average.dart';
import '../../render/hi_res/hi_res_tiles.dart';
import '../../render/tiles/tile_cache.dart';
import '../../render/tiles/tile_id.dart';
import '../../utils/debouncer.dart';
import '../../utils/monotonic.dart';
import '../../utils/shader_pass_util.dart';
import '../providers.dart';

/// 画笔工具现在指着哪里（局部调整的 overlay 报给 [ViewportRenderNotifier.liveArm] / `liveStart`，阶段 7b）
@immutable
class LiveBrushIntent {
  /// 现在画一笔会落在哪里
  final BrushStrokePlacement placement;

  /// 涂抹中要逐帧更新的蒙版提示；不显示蒙版提示时为 null
  final LiveMaskTarget? mask;

  /// 这一笔的笔迹（[LiveTrace]）用的颜色；null 时是蒙版提示的颜色（局部画笔）。修饰工具给的是它原来范围示意的
  /// 颜色：红色在这个应用里的意思是蒙版
  final ui.Color? traceColor;

  /// 这一笔的结果不逐帧（修复：结果依赖整笔的边界，会话每次把到目前为止的整笔重算一遍，一次几十到上百毫秒）。
  /// 这样的一笔落下就先出笔迹；结果算完一次换上一次，笔迹只画那次结果之后新加的那一段；松手时会话算最后一次、
  /// 晋升，这期间画面上留着「上一次的结果 + 末尾的笔迹」
  final bool lags;

  /// 这一笔的覆盖率矩形可以伸到它的点外面多远（C 像素，落笔前估的；`DocRenderExecutor.beginLive` 的
  /// `retouchReach`）：修复的膜要读笔画外面一圈，检查点备在外扩这么多的范围上。别的工具是 0
  final double retouchReach;

  /// 这一笔涂抹中没有真实结果可出（污点修复：源点松手之后才搜）：不开实时会话，从落笔到松手画面上是它的笔迹；
  /// 松手之后笔迹留着，到画面上的文档**画出**这一笔（源点搜到、写回之后的那一次渲染上屏），或者这一笔离开文档
  /// （搜不到源点被撤掉、撤销）
  final bool traceOnly;

  const LiveBrushIntent(
    this.placement, {
    this.mask,
    this.traceColor,
    this.lags = false,
    this.retouchReach = 0,
    this.traceOnly = false,
  });

  /// 同一个放法，蒙版提示的目标换成 [mask]（只换蒙版那一侧的会话时：放法要留着开会话时的那一个，它新建的东西的 id 与
  /// 涂抹中的画面一致）
  LiveBrushIntent withMask(LiveMaskTarget? mask) => LiveBrushIntent(
    placement,
    mask: mask,
    traceColor: traceColor,
    lags: lags,
    retouchReach: retouchReach,
    traceOnly: traceOnly,
  );

  /// 同一个放法，改成只出笔迹
  LiveBrushIntent asTraceOnly() => LiveBrushIntent(
    placement,
    mask: mask,
    traceColor: traceColor,
    lags: lags,
    retouchReach: retouchReach,
    traceOnly: true,
  );
}

/// 涂抹中要逐帧更新哪个局部调整的蒙版提示（7d：蒙版提示的图由视口出，目标与视口显示的蒙版提示相同——有 tile 时是
/// 可见的 tile，否则是整图，[ViewportRenderNotifier.maskBaseLodFor]）。[local] 可以是这一笔才新建的局部调整（预设
/// 画笔的第一笔）：会话按放进这一笔之后的文档定截断点
@immutable
class LiveMaskTarget {
  final NodeId local;

  const LiveMaskTarget(this.local);
}

class _LiveTargetSpec {
  final TileRect rect;

  /// tile 目标是哪个 tile；整层的目标为 null
  final TileId? id;
  final ui.Image? image;
  final int? key;
  const _LiveTargetSpec(this.rect, this.id, this.image, this.key);
}

class _LiveSlotSpec {
  final ui.Image src;
  final int lod;

  /// 目标是整层的一张（基层、蒙版提示），不是 tile
  final bool whole;
  final List<_LiveTargetSpec> targets;
  final NodeId? maskLocal;

  /// 蒙版提示的 tile 目标的备选（7d 第二个会话）：开会话时核对这些 tile 的键是不是这份文档的（[ViewportRenderNotifier.
  /// _beginLiveSlot]），有一个不是就改按这一张整图开——会话不为蒙版整块画没有底图的 tile
  final _LiveSlotSpec? wholeAlt;
  _LiveSlotSpec(this.src, this.lod, this.whole, this.targets, {this.maskLocal, this.wholeAlt});

  bool _disposed = false;

  /// 目标图的 clone 用完了
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final t in targets) {
      t.image?.dispose();
    }
    wholeAlt?.dispose();
  }
}

class _LiveSpec {
  final EditDocument doc;

  /// 效果那一侧（连同文档、放法）的键；蒙版提示那一侧的另记（[maskKey]）：只有它变了的时候只重开蒙版的会话
  final List<Object?> key;
  final List<Object?> maskKey;
  final ShaderRegistry shaders;
  final _LiveSlotSpec effect;
  final _LiveSlotSpec? mask;
  const _LiveSpec(this.doc, this.key, this.maskKey, this.shaders, this.effect, this.mask);

  void dispose() {
    effect.dispose();
    mask?.dispose();
  }
}

/// 一个截断点的会话（效果，或者蒙版提示）
class _LiveSlot {
  /// 目标是整层的一张。蒙版提示的会话开出来之前可以变（按 tile 的键对不上这份文档时改按整图，[_LiveSlotSpec.wholeAlt]）
  bool onBase;
  final NodeId? maskLocal;

  /// tile 目标：矩形 → tile
  Map<TileRect, TileId> ids;
  _LiveSlot(this.onBase, this.maskLocal, this.ids);

  factory _LiveSlot.of(_LiveSlotSpec s) => _LiveSlot(s.whole, s.maskLocal, _idsOf(s));

  static Map<TileRect, TileId> _idsOf(_LiveSlotSpec s) => {
    for (final t in s.targets)
      if (t.id != null) t.rect: t.id!,
  };

  bool get isMask => maskLocal != null;

  /// 开会话（开不了时结果是 null）；开好了的那一个
  late Future<LiveSession?> session;
  LiveSession? ready;

  /// 这一侧换掉了（只换蒙版提示那一侧的会话时，[ViewportRenderNotifier._replaceMaskSlot]）：还在开的开完就关
  bool dropped = false;

  /// 会话在检查点上给谁让路（它的请求的 `pause` 问的就是这个）：开会话、落笔前备检查点时是那一次在调度器里的登记，
  /// 别的时候为 null（落笔之后会话在最上面一档，不让）
  Future<void>? Function()? pause;

  /// 画面上这个会话的结果里，涂抹中的这一笔有几个点（0 = 还没有结果）
  int shownPoints = 0;

  /// 这个会话在等：笔走出了手头备好的那一块，结果先停在 [shownPoints]，下一块在后台备（`LiveSession.prepareNext`）。
  /// 值是备它时的那一笔，备好之后至少能更新到这一笔；null = 不在等
  Stroke? waiting;

  /// [waiting] 要的那一块备好了，结果还没有换上
  bool blockReady = false;
}

/// 一笔的会话们：同一个放法、同一份文档
class _LiveGroup {
  /// 开会话时的放法；蒙版提示的目标跟着最近一次报的（只换蒙版那一侧的会话时换，[ViewportRenderNotifier._keepOrReplaceMask]）
  LiveBrushIntent intent;
  final List<Object?> key;
  final EditDocument doc;
  _LiveGroup(this.intent, this.key, this.maskKey, this.doc);

  late _LiveSlot effect;
  _LiveSlot? mask;

  /// 蒙版提示那一侧现在的会话是按什么开的（[_LiveSpec.maskKey]）：变了只换蒙版的会话（[ViewportRenderNotifier._replaceMaskSlot]）
  List<Object?> maskKey;

  /// 已经落笔了：备会话不再给别的渲染让路
  bool urgent = false;
  final _hurry = Completer<void>();
  Future<void> get hurried => _hurry.future;

  void hurry() {
    if (urgent) return;
    urgent = true;
    _hurry.complete();
  }

  bool cancelled = false;

  /// 落笔前的检查点备料正在做（`ViewportRenderNotifier._armCheckpoints`）
  bool preparing = false;

  /// 检查点上让路的那个 future，落笔了（[hurry]）就不再等：停在那里的备料是这一笔马上要用的
  Future<void>? pauseOn(RenderTicket ticket) {
    if (urgent) return null;
    final wait = ticket.pause();
    return wait == null ? null : Future.any([wait, hurried]);
  }

  /// 放弃 / 用完：还在开的开完就关
  void close() {
    if (cancelled) return;
    cancelled = true;
    if (!_hurry.isCompleted) _hurry.complete();
    for (final slot in [effect, ?mask]) {
      slot.ready?.cancel();
      slot.session.then((s) => s?.cancel(), onError: (Object _) {});
    }
  }
}

@immutable
class ViewportRenderState {
  /// 基层：整图预览（输出空间，[ViewportRenderNotifier] 的基层 LOD）。还没有画出第一帧时为 null
  final ui.Image? base;

  /// [base] 是按哪份文档渲染的
  final EditDocument? baseDoc;

  /// 盖在基层上面的 tile（输出空间；`TileId.lod` = 输出 LOD，比基层细）。可以有还没换成当前文档内容的
  /// （旧的留到新的就绪再换）
  final Map<TileId, ui.Image> tiles;

  /// 当前缩放要用比基层细的层，而且视口里可见的 tile 都已经是当前文档、当前源图的内容
  /// （性能脚本的「可见区域已经清晰」）。基层够用时（适应窗口）为 false
  final bool complete;

  /// 画面上完整显示着的那份文档：视口被 tile 盖住时是 tile 到齐时的那一份，否则是基层的那一份（两者都看得见时
  /// 取旧的）。修饰工具的示意、性能脚本用它判断「包含这次提交的画面出来了没有」
  final EditDocument? shownDoc;

  /// 涂抹中的实时画面（阶段 7b）：这一笔改到的 tile 现在的整张图，画在 [tiles] 里同一个 tile 的上面；只有基层时
  /// 是 [liveBase]（代替 [base] 显示）。它们不是文档的内容（[shownDoc] 不算它们）；没有在画时是空的 / null
  final Map<TileId, ui.Image> liveTiles;
  final ui.Image? liveBase;

  /// 蒙版提示（7d：由这里渲染，原来是局部调整的 overlay 自己画的）：显示哪个局部调整的；不显示时为 null。
  /// 下面几张图都是它的
  final NodeId? maskLocal;

  /// 蒙版提示的整图（输出 LOD 见 [ViewportRenderNotifier.maskBaseLodFor]）：适应窗口时只有它；放大时垫在
  /// [maskTiles] 下面（新露出来的地方还没有 tile 时不出现空白）
  final ui.Image? maskBase;

  /// 蒙版提示的 tile（与 [tiles] 同一层、同样的 id；可以有内容还不是当前文档的，旧的留到新的一批到齐再换）
  final Map<TileId, ui.Image> maskTiles;

  /// 涂抹中的蒙版提示：有 tile 时是这一笔改到的 tile 现在的整张图（盖在 [maskTiles] 同一个 tile 上），只有整图时是
  /// [liveMask]（代替 [maskBase]）
  final Map<TileId, ui.Image> liveMaskTiles;
  final ui.Image? liveMask;

  /// 涂抹中真实结果出不来时这一笔的笔迹（阶段 7b 第四段，[LiveTrace]：显示坐标的折线，图层直接画），和松手时还没有
  /// 真实结果、画面上的文档还没有包含它的那几笔的笔迹：按蒙版提示的颜色画在基层、tile 之上
  final List<LiveTrace> liveTraces;

  const ViewportRenderState({
    this.base,
    this.baseDoc,
    this.tiles = const {},
    this.complete = false,
    this.shownDoc,
    this.liveTiles = const {},
    this.liveBase,
    this.maskLocal,
    this.maskBase,
    this.maskTiles = const {},
    this.liveMaskTiles = const {},
    this.liveMask,
    this.liveTraces = const [],
  });

  /// 有 tile 的层级
  Set<int> get levels => {for (final t in tiles.keys) t.lod};
}

/// 这一刻视口要显示什么
typedef _Target = ({
  EditDocument doc,
  ui.Image src,
  int lod,
  TileLayer layer,
  List<TileId> visible,
  ui.Rect? focus,
});

/// 预览区的渲染调度（阶段 6 子步骤 h「统一视口」）：一个地方决定预览区里画什么、先画什么。
///
/// **两层**。基层是整图（[ViewportRenderState.base]），LOD 取「预览质量的设置」和「画面在屏幕上占的物理像素」里
/// 更细的那一个（[baseLodFor]），一直垫在下面；当前缩放需要更细的层时（[ViewTransform.displayLod] 比基层细），
/// 上面盖这一层里**视口看得见的 tile**（[ViewportRenderState.tiles]）。没有固定的「超清阈值」：需要的像素比基层多
/// 就是需要 tile，Android 和别的平台一样可以到 L0（原来 Android 最细只到 L1 的临时措施已经删掉）。
///
/// **tile 的身份是内容键**（`TileKeyer`：键相同 ⇒ 像素相同），渲染结果在这张图的渲染缓存里
/// （[renderCacheProvider]）。所以：
/// - 文档变了不逐出：只重画键变了的 tile（画一笔只有它碰到的），旧的留在画面上，新的一批全部就绪后一起换；
///   拖滑块途中也跟着画（一批画完再取最新的文档）；
/// - 平移回看过的地方、撤销 / 重做、改了又改回来：直接从缓存取；平移时先补缓存里有的，停下 [kViewSettle] 后画没有的；
/// - 这里只留正在显示的 tile，别的都在缓存里。
/// 输出的几何变了、换了一张图、按住 / 松开对比原图时全部逐出；画面上有内容过时的 tile 又没有人会来替换时也马上逐出。
///
/// **拖滑块途中 tile 粗一层**（[dragCoarserTiles]，Android）：拖动中第一次改了参数起，tile 改画粗一层的那一层
/// （像素是四分之一，一屏 9 个 tile 变 4 个），整批到齐再把原来那一层换下去；松手后按原来的层重画、整批到齐再换回来。
/// 中间没有层可降（粗一层就是基层）时不降。粗一层里不随调色变的中间结果（`warp` 的结果、蒙版）平时没有人算过，
/// 空闲时随预加载备好（`DocRenderExecutor.prewarmIntermediates`）：不备的话第一步拖动要全部现算。
///
/// **先后**（[RenderScheduler]）：可见的 tile > 基层 > 预加载。
/// - 基层在检查点让 tile 先画；视口被 tile 完全盖住时基层看不见，推迟到 [kHiddenBaseDelay] 里没有新的修改再画
///   （放大之后每画一笔都把看不见的整图重画一遍，是白占 GPU；缩小回去之前它已经趁空闲画好了）；
/// - **预加载**（[_prefetch]）：可见的都清晰、空闲了 `RenderScheduler.kIdleBeforePrefetch` 之后，按最低的优先级把
///   视口周围的源图区域上传好、把视口外一圈 tile（平移的前进方向多一排）画进缓存（`CachePriority.prefetch`：没显示过
///   的先于看过的淘汰；只留最终的 tile）。画笔、拖滑块期间不做、正在做的取消；视口、文档一变就作废重来。
///   **那一圈 tile 按实测的耗时自动关**（[prefetchTileMs]、[prefetchMaxTileMs]）：预加载每画完一侧量一次平均
///   每个 tile 用了多久；超过上限就停，之后只上传源图区域、备粗一层，不画那一圈——画它的时间里来的操作要等它
///   让开，而它只在用户正好往那边平移时才有用。隔 [ringProbeInterval] 再画一侧重新量（文档、缩放变了以后
///   可能又便宜了）。
/// - **选中的局部调整的画笔覆盖率**（[_armSelectedCoverage]）：一选中就在可见区域上备好，不等空闲、也不因为开始画
///   而取消——马上要画的那一笔提交时就要在它上面接着画（缓存紧的时候不在画的组件的覆盖率最先淘汰，不备的话
///   第一笔要把这个组件已有的笔画全部重画一遍）。
///
/// **取消**：过时的一批（视口移走了、文档又变了）在检查点结束，手里的中间结果都释放；它已经算完的东西按内容键留在
/// 缓存里（键对就是对的），没算完的不会进缓存；过时的 tile 不会换到画面上。连续的修改不会让画面一直换不上去：
/// 被文档变化打断过一批之后，下一批一定画完（[_protectNext]）——快速连画几笔时，笔画按画的顺序一批一批出现。
///
/// 基层同时供 overlay 用：`developOutputProvider`、`lastRenderedDocumentProvider`、
/// `renderedPreviewGenerationProvider` 照旧在每次基层出来时更新
class ViewportRenderNotifier extends Notifier<ViewportRenderState> {
  /// 视口变了之后隔多久开始画新露出来的 tile（期间只补缓存里有的）：平移 / 缩放的手势还在动的时候不画
  static const Duration kViewSettle = Duration(milliseconds: 100);

  /// 基层被 tile 完全盖住时，隔多久没有新的修改才画它
  static const Duration kHiddenBaseDelay = Duration(milliseconds: 500);

  /// 拖滑块途中 tile 临时用粗一层、松手补齐（见类的说明）。只在 Android 上开：手机 1:1 一屏是 9 个全尺寸的 tile，
  /// 拖曝光时每秒只换得上 4–5 次；桌面上同样的场景每秒 15–50 次，不需要。测试、性能对照可以改
  static bool dragCoarserTiles = Platform.isAndroid;

  /// 预加载视口外那一圈时平均每个 tile 超过这么久（毫秒，[prefetchTileMs]）就不画那一圈。
  /// 120 ms：一圈是 20–25 个 tile，超过它一圈就要 3 s 上下——多半画不完就被下一个操作打断，白占 GPU。
  /// 2304FPN6DC 上量的每个 tile 的耗时：没有笔画的图 10–13 ms，100 笔仿制 15–42 ms，再加 100 笔画笔 24–53 ms，
  /// 500 笔 28–95 ms，1000 笔 125 ms。头一侧总是最贵的（它要用的源图、覆盖率是冷的）。
  /// 试过 40 ms（一圈 1 s）：100 笔仿制的图头一侧量到 41 ms 就关了，平移到旁边 54 → 270–560 ms；而 500 笔时
  /// 开着这一圈，正在画它的时候改一次曝光只慢 0–50 ms，停一会儿再平移却是 55 ms 对 350 ms
  static double prefetchMaxTileMs = 120;

  /// 那一圈关着的时候，隔多久再画一侧重新量一次（测试可以改）
  static Duration ringProbeInterval = const Duration(seconds: 20);

  /// 性能脚本用来关掉「基层让 tile 先画 / 被盖住时推迟」作对照
  @visibleForTesting
  static bool debugPreviewYields = true;

  /// 测试用：关掉预加载（只看可见的 tile 的行为）
  @visibleForTesting
  static bool debugPrefetch = true;

  /// 性能对照用：tile 最细只到这一层（null = 不限）。阶段 6 子步骤 h 之前 Android 最细只到 L1（S8 B6 的临时措施）：
  /// 与那时的数字比的时候，把这里设成 1 才是同样多的像素
  @visibleForTesting
  static int? debugFinestLod;

  /// 测试用：第一帧之后不做着色器预热（它在后台等空闲，测试结束时可能还没做完）
  @visibleForTesting
  static bool debugWarmup = true;

  /// 视口或源图变了就加一：进行中的一批在交出一个 tile 之后让位
  int _viewGen = 0;

  /// 文档变了就加一
  int _docGen = 0;
  bool _disposed = false;
  final _settle = Debouncer();

  DocRenderExecutor? _executor;
  ShaderRegistry? _executorShaders;

  RenderScheduler get _scheduler => ref.read(renderSchedulerProvider);

  // ── tile ──

  bool _rendering = false;
  bool _pending = false;
  bool _filling = false;
  bool _fillAgain = false;

  /// [state] 里每个 tile 的内容键
  final _keys = <TileId, int>{};

  /// [state] 里的 tile 是按这份文档的输出几何摆的
  EditDocument? _placedDoc;

  /// 画面上的 tile 完整反映的那份文档（上一次可见的都到齐时的）
  EditDocument? _tilesDoc;

  /// [state] 里可能有内容不是当前文档 / 源图的 tile（等着被替换）
  bool _contentStale = false;

  /// 正在画的一批：结束时完成
  Completer<void>? _batch;

  /// 上一批是被文档的变化打断的：这一批不再让位给文档的变化（否则连续的修改让画面一直换不上去）
  bool _protectNext = false;

  /// 上一次是不是需要 tile（当前缩放比基层细）
  bool _wasFine = false;

  /// 拖滑块途中、已经改过参数：tile 画粗一层的那一层（[dragCoarserTiles]）。松手、逐出时清掉
  bool _coarse = false;

  /// 画面上有拖滑块时粗一层画的 tile：它们在哪一层（没有时为 null）。松手后的那一批看到它就整批到齐再换
  int? _coarseLod;

  /// 换到粗一层之前画面上那一层的 tile 的内容键：拖动途中每一批都把它们（连同来源：`warp` 的结果、蒙版）记成
  /// 刚用过。松手之后那一层要靠这些中间结果马上画回来，而拖动的每一步都往缓存里放东西，它们不被取用就会慢慢
  /// 排到最久没用的一头
  List<int> _fineKeys = const [];

  /// 反过来：空闲时为粗一层备好的中间结果（`prewarmIntermediates`）在缓存里的键。平时的每一批（画一笔、撤销、
  /// 改一次参数……）都把它们记成刚用过，不然到真的拖滑块时它们多半已经被这些修改放进去的东西挤掉了
  /// （手机 N = 500：十来次修改之后拖动的第一步又要现算一半，0.55–0.63 s）
  List<(CacheKind, int)> _coarseWarm = const [];

  /// 上一次文档变化时是不是在看原图（按住对比）
  bool _wasComparing = false;

  // ── 基层 ──

  /// 有几个显示基层的 widget 挂着（主预览在画面上）：没有时不画基层
  int _baseUsers = 0;
  bool _baseRendering = false;
  bool _basePending = false;

  /// 源图换了就加一：之前开始的基层渲染的结果丢掉
  int _baseGen = 0;
  bool _warmedUp = false;

  /// 已经为哪张源图预热过细一层的层级（只在它带着全尺寸的像素、真的去预热了的时候才记）
  ui.Image? _levelWarmedFor;

  /// 基层被盖住、等空闲的时候：有新情况（文档变了、不再被盖住）时叫醒它
  Completer<void>? _baseWake;

  // ── 预加载 ──

  int _prefetchGen = 0;

  /// 视口中心（输出 L0 像素）和最近一次平移的方向
  ui.Offset? _lastCenter;
  ui.Offset _panDir = ui.Offset.zero;

  /// 测试：上一次预加载画了几个 tile
  @visibleForTesting
  int debugPrefetched = 0;

  /// 这张图预加载视口外那一圈时，最近平均每个 tile 用了多久（毫秒）；还没有量到时为 null。预加载每画完一侧
  /// 量一次，新的测量与旧的各占一半。
  ///
  /// 不拿「平移之后补画新露出来的 tile」的那一批来估：那一批要把新区域的源图、覆盖率、蒙版都现算出来并存好，
  /// 每个 tile 是预加载的两倍上下（手机上 500 笔：补画 70–120 ms，预加载 30–70 ms）。它们只记进
  /// [debugTileCosts] 备查
  double? prefetchTileMs;

  /// 上一次量 [prefetchTileMs] 的时刻（单调时钟，[monotonicNow]：系统时间往回调之后按墙上时钟算的「隔了多久」
  /// 会是负的，那一圈就一直不重新量）；还没有量过时为 null
  Duration? _ringMeasuredAt;

  /// 测试 / 性能脚本：上一次预加载因为 tile 太贵没有画视口外那一圈
  @visibleForTesting
  bool debugRingSkipped = false;

  /// 测试 / 性能脚本：上一次预加载为拖滑块时粗一层的 tile 备了几个的中间结果（已经备好的不算）、用了多久
  @visibleForTesting
  ({int tiles, int ms}) debugCoarsePrewarm = (tiles: 0, ms: 0);

  /// 性能脚本：每次量到的「新画一个 tile 的耗时」（来源、tile 数、每个的毫秒数），最多留 64 条
  @visibleForTesting
  final debugTileCosts = <({String from, int tiles, double ms})>[];

  /// 补画新露出来的 tile 的一批：只记下来备查（不进 [prefetchTileMs]）
  void _noteFillCost(TileBatchStats stats) {
    final ms = stats.msPerTile;
    if (ms == null) return;
    _logTileCost('fill', stats.rendered, ms);
  }

  void _logTileCost(String from, int tiles, double ms) {
    if (debugTileCosts.length >= 64) debugTileCosts.removeAt(0);
    debugTileCosts.add((from: from, tiles: tiles, ms: ms));
  }

  /// 预加载画了一侧（[total] 个 tile；[interrupted]：中途被打断）之后，[old] 这个估计变成多少、这一侧算不算
  /// 量到了东西。[limit] = [prefetchMaxTileMs]。
  ///
  /// 量的是「这一侧全部要画的话平均每个 tile 多久」（`TileBatchStats.estimatedMsPerTile`：准备摊到整侧上）：
  /// - **量得准的**（没有被打断，而且整侧都画了、或者画完两个以上——分得出准备和单个 tile）：与旧的各占一半；
  /// - **只有下界或者推算**（被打断的；只画了一个、其余的在缓存里或者缓存不收了；还在准备就被打断的）：超过
  ///   上限才算数——它说明确实贵（很贵的文档里每一侧都画不完就被下一个操作打断，不记的话永远量不到、每次空闲
  ///   都白画一段）；不超过的不动估计（下界偏小，拿它去平均会把本来该关着的那一圈重新打开）；
  /// - 一个都没有画（全在缓存里）：什么都没量到。
  /// 原来画完的一侧一律按「用掉的时间 ÷ 画出来的个数」记：只剩一两个没缓存的 tile 的一侧，整批的准备全压在
  /// 这一两个上，量出来是实际的好几倍，那一圈被误关 20 s（阶段 6 审查的收尾，第 9 项）
  @visibleForTesting
  static ({double? value, bool counted}) ringEstimateAfter(
    double? old,
    TileBatchStats stats,
    int total, {
    required bool interrupted,
    required double limit,
  }) {
    if (stats.rendered == 0 && stats.renderTime == Duration.zero) return (value: old, counted: false);
    final ms = stats.estimatedMsPerTile(total, interrupted: interrupted);
    final exact = !interrupted && (stats.rendered >= total || stats.rendered >= 2);
    if (exact) return (value: old == null ? ms : (old + ms) / 2, counted: true);
    if (ms > limit) return (value: math.max(old ?? 0, ms), counted: true);
    return (value: old, counted: false);
  }

  /// 预加载的一侧结束了：并进 [prefetchTileMs]。返回这一侧算不算量到了东西
  bool _noteRingCost(TileBatchStats stats, int total, {required bool interrupted}) {
    final r = ringEstimateAfter(prefetchTileMs, stats, total, interrupted: interrupted, limit: prefetchMaxTileMs);
    // 备查的记录：画了东西的一侧都记（进不进估计是另一回事）
    if (stats.rendered > 0) {
      _logTileCost('ring', stats.rendered, stats.estimatedMsPerTile(total, interrupted: interrupted));
    }
    if (!r.counted) return false;
    prefetchTileMs = r.value;
    _ringMeasuredAt = monotonicNow();
    return true;
  }

  /// 测试：没有在画、没有在等的工作（全部静止；安排了还没做完的预加载也算工作）
  @visibleForTesting
  bool get debugIdle =>
      !_rendering &&
      !_pending &&
      !_settlePending &&
      !_filling &&
      !_baseRendering &&
      !_basePending &&
      _prefetchBusy == 0 &&
      _selBusy == 0 &&
      !_liveBusy &&
      _liveWork == 0 &&
      !_maskBaseRendering &&
      !_maskBasePending &&
      !_maskBaseScheduled &&
      !_maskTilesRendering &&
      !_maskTilesPending;

  /// 测试：[debugIdle] 为假时是哪几样还没完（静止不下来时打出来看）
  @visibleForTesting
  String get debugBusy => [
    if (_rendering) 'tile 批',
    if (_pending) 'tile 批待排',
    if (_settlePending) '等视口停稳',
    if (_filling) '从缓存补',
    if (_baseRendering) '基层',
    if (_basePending) '基层待排',
    if (_prefetchBusy != 0) '预加载 ×$_prefetchBusy',
    if (_selBusy != 0) '选中的覆盖率 ×$_selBusy',
    if (_liveBusy) '实时会话的一帧',
    if (_liveWork != 0) '实时会话的准备 / 晋升 ×$_liveWork',
    if (_maskBaseRendering || _maskBasePending) '整图的蒙版提示',
    if (_maskBaseScheduled) '整图的蒙版提示（被盖住，推迟）',
    if (_maskTilesRendering || _maskTilesPending) '蒙版提示的 tile',
    if (_keptTraces.isNotEmpty) '松手时留着的笔迹 ×${_keptTraces.length}',
  ].join(', ');

  /// 安排了、还没有结束的预加载
  int _prefetchBusy = 0;

  /// 最近安排的那一次预加载（[_prefetchGen] 那时的值），它还在等或者在做；没有时为 null
  int? _prefetchArmed;

  /// 测试：安排过几次预加载
  @visibleForTesting
  int debugPrefetchArms = 0;

  /// 选中的局部调整的覆盖率：视口、文档、选中的项变了就加一（进行中的作废）；还没有结束的个数
  int _selGen = 0;
  int _selBusy = 0;

  /// 进行中的那一次是给什么备的（文档、局部调整、层、tile）和它的代数：同样的请求不重来
  ({EditDocument doc, NodeId local, int lod, List<TileId> tiles, int? maskLod, bool hold, int gen})? _selJob;

  /// 进行中的那一次与现在要的只差文档、留不留、蒙版那一层（它画的仍是现在要的那一块，作废的话已经画了的几十笔
  /// 白画）：做完之后按现在的再来一次（覆盖率多半命中，只补画新的那一笔、补上留着的那一块和蒙版那一层）
  bool _selRerun = false;

  bool _comparing() =>
      ref.read(compareBypassProvider) || ref.read(compareViewModeProvider) == CompareViewMode.hold;

  @override
  ViewportRenderState build() {
    // 换了一张图：画面上的东西是上一张图的，不能留
    ref.listen(activeFilePathProvider, (prev, next) {
      if (prev == next) return;
      // 涂抹中的画面、松手之后留着的都是上一张图的
      _liveReset();
      _evictNow();
      _clearBase();
      _clearMaskBase();
      // 另一张图、另一份文档：量到的 tile 耗时不作数了
      prefetchTileMs = null;
      _coarseWarm = const [];
    });
    ref.listen(previewSourceProvider, (prev, next) {
      if (identical(prev, next)) return;
      _baseGen++;
      _prefetchGen++;
      _warmedUp = false;
      ref.read(developOutputProvider.notifier).update(null);
      if (next == null) {
        _clearBase();
        return;
      }
      // 同一张图换了源图（PPG → AHD）：旧的基层留到新的画出来（不闪一下）
      _runBase();
      // 整图的蒙版提示同样（在画的那一张是旧源图的，不要了）
      _maskGen++;
      _runMaskBase();
      _restartLive();
    });
    ref.listen(hiResSourceProvider, (prev, next) {
      if (identical(prev, next)) return;
      _viewGen++;
      _prefetchGen++;
      if (next == null) {
        _evictNow();
        return;
      }
      // 同一张图换了源图：源图身份在键里，旧的 tile 的键都对不上了，照「文档变了」处理（留着，新的就绪再换）
      if (_fineNow()) {
        _markContentStale();
        _triggerRender();
      } else {
        _evictNow();
      }
      // 全尺寸的像素到了：基层按有像素的做法再核对一遍（键没变的直接命中）
      _runBase();
      _restartLive();
    });
    ref.listen(zoomScaleProvider, (prev, next) {
      if (prev != next) _onViewChanged();
    });
    // 平移：补渲染新露出来的 tile
    ref.listen(viewportTransformProvider, (_, _) => _onViewChanged());
    ref.listen(hiResViewportSizeProvider, (prev, next) {
      if (prev != next) _onViewChanged();
    });
    ref.listen(hiResDisplaySizeProvider, (prev, next) {
      if (prev == next) return;
      _onViewChanged();
      // 画面在屏幕上占的像素变了：基层的 LOD 可能要变
      _runBase();
    });
    ref.listen(previewEdgesProvider, (prev, next) {
      if (prev != next) _runBase();
    });
    ref.listen(debouncedDocumentProvider, (prev, next) {
      if (identical(next, prev)) return;
      _docGen++;
      _prefetchGen++;
      // 选中的局部调整的覆盖率备料：只有几何变了才作废（别的修改之后它画的仍是对的内容，做完按新的文档补，
      // [_armSelectedCoverage]）
      if (next == null || prev == null || next.chain != prev.chain) _selGen++;
      // 输出的几何变了：tile 的位置对不上新的画面，不能留着。按住对比原图 / 松开：要马上看到另一份
      // 文档，不能让这一份的 tile 盖在上面等新的画出来
      final placed = _placedDoc;
      final comparing = _comparing();
      // 拖滑块途中改了参数：从这一批起 tile 画粗一层（松手时改回来）
      if (dragCoarserTiles && ref.read(isUserDraggingSliderProvider)) _coarse = true;
      final fine = _fineNow();
      // 不需要 tile 了（缩回去之后的宽限期里）：没有人会来替换这些 tile
      if (next == null || (placed != null && next.chain != placed.chain) || comparing != _wasComparing || !fine) {
        _evictNow();
        // 输出的几何变了：为粗一层备的中间结果一个都对不上了，不再替它们保鲜。别的修改不清——调色不改它们的键，
        // 画一笔只改碰到的那几个 tile 的，其余的仍然要留到拖滑块的时候（6h 收尾第 3 条）；变了的那几个在下一次
        // 空闲的备料里换掉
        if (next == null || (placed != null && next.chain != placed.chain)) _coarseWarm = const [];
      } else {
        _markContentStale();
      }
      _wasComparing = comparing;
      // 不等去抖：旧的 tile 还在画面上，尽快换成新的（拖滑块途中也画）
      if (fine) _schedule();
      _wasFine = fine;
      _dropBaseIfMisplaced(next);
      _wantFullSource();
      _runBase();
      _runMaskBase();
      // 备好的会话是上一份文档的；涂抹中文档变了（撤销、别处写回）：按新的文档另开
      _restartLive();
      if (_keptTraces.isNotEmpty) {
        var dropped = false;
        for (final k in [..._keptTraces]) {
          final has = next != null && _docHasStroke(next, k.stroke);
          if (has) {
            k.seen = true;
          } else if (k.seen || next == null || !identical(next, k.before)) {
            _keptTraces.remove(k);
            dropped = true;
          }
        }
        if (dropped) _set();
        // 没备好就松手的一笔：下一笔要的覆盖率现在就备，不等基层画完再叫（[_runBase]）。一笔接一笔画得快时基层每次
        // 都来不及画完，那样后面的每一笔都备不好、都只有笔迹
        if (_keptTraces.isNotEmpty) _armSelectedCoverage();
      }
    });
    // 拖动中改到了蒙版：整图的蒙版提示不等节流
    ref.listen(renderDocumentProvider, (_, _) {
      if (!identical(_maskBaseWants, ref.read(debouncedDocumentProvider))) _runMaskBase();
    });
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      // 拖动结束：基层按静止时的 LOD 重算；tile 按正式的请求核对一遍（带降噪时拖动途中的像素不同），拖动途中
      // 画的是粗一层时回到原来的层
      if (prev == true && next == false) {
        _coarse = false;
        _fineKeys = const [];
        // 画面上是粗一层的 tile：还不算清晰，等原来那一层整批到齐
        if (_coarseLod != null) _markStale();
        _runBase();
        // 整图的蒙版提示按正式的请求再画一次（拖动中画的是 transient）；只按整图显示的时候，蒙版的 tile 跟在这一批
        // 效果的 tile 后面画，整批到齐再换上
        _runMaskBase();
        if (_fineNow()) _schedule();
      }
    });
    ref.listen(shaderRegistryProvider, (_, next) {
      if (next.value == null) return;
      _runBase();
      _runMaskBase();
      if (_fineNow()) _triggerRender();
    });
    // 选中了另一个局部调整：它的画笔覆盖率现在就备好
    ref.listen(selectedLocalIdProvider, (prev, next) {
      if (prev != next) _armSelectedCoverage();
    });
    ref.onDispose(() {
      _disposed = true;
      _settle.dispose();
      final wake = _baseWake;
      if (wake != null && !wake.isCompleted) wake.complete();
      // 这里不能读 state（Riverpod 不让在 onDispose 里用 ref）：用自己记的那一份
      _disposeTiles(_current.tiles.values);
      final base = _current.base;
      if (base != null) _disposeLater(base);
      _liveRetarget.dispose();
      _liveGroup?.close();
      _liveGroup = null;
      _promotingGroup?.close();
      for (final sg in [..._storingGroups]) {
        sg.close();
      }
      _liveIdleTimer?.cancel();
      _liveTicket?.end();
      _liveTicket = null;
      _maskBaseLater.dispose();
      _disposeTiles(_liveTiles.values);
      _disposeTiles(_liveMaskTiles.values);
      _disposeTiles(_maskTiles.values);
      for (final img in [
        _liveBaseImg,
        _liveMaskImg,
        _keptBase?.image,
        _maskBase?.image,
      ]) {
        if (img != null) _disposeLater(img);
      }
    });
    return _current = const ViewportRenderState();
  }

  // ── LOD ──

  double get _dpr => ui.PlatformDispatcher.instance.views.first.devicePixelRatio;

  /// 基层的输出 LOD：预览质量的边长（[previewEdgesProvider]）定的那一层，和「不低于画面在屏幕上占的物理像素」的
  /// 最粗一层里**更细**的那个。[dragging]：拖滑块途中按设置里拖动的边长（可以临时粗几层，松手补齐）。
  /// 预览质量设成「低」是用户明确要的省电档，不按屏幕补
  @visibleForTesting
  int baseLodFor(EditDocument doc, {required bool dragging}) {
    final edges = ref.read(previewEdgesProvider);
    final quality = wholeImageLod(doc, DocPurpose.viewport, dragging ? edges.dragging : edges.idle);
    final display = ref.read(hiResDisplaySizeProvider);
    if (dragging || display == null || !edges.matchScreen) return quality;
    final out = doc.chain.outputSize;
    final screen = ViewTransform(
      outputSize: ui.Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: display,
    ).displayLod(zoom: 1, dpr: _dpr);
    return math.max(finestWholeLod(doc), math.min(quality, screen));
  }

  /// 当前缩放要用的输出 LOD（不比基层粗）和基层的 LOD。[coarse]：拖滑块途中粗一层的那一层（默认按现在的状态
  /// [_coarse]）——只在它和基层之间还隔着一层时才降，粗一层就是基层的话 tile 没有意义
  ({int lod, int base})? _lods(EditDocument doc, {bool? coarse}) {
    final display = ref.read(hiResDisplaySizeProvider);
    if (display == null) return null;
    final out = doc.chain.outputSize;
    final base = baseLodFor(doc, dragging: false);
    var lod = ViewTransform(
      outputSize: ui.Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: display,
    ).displayLod(zoom: ref.read(zoomScaleProvider), dpr: _dpr, maxLod: base);
    final finest = debugFinestLod;
    if (finest != null) lod = math.min(base, math.max(lod, finest));
    if ((coarse ?? _coarse) && lod + 1 < base) lod++;
    return (lod: lod, base: base);
  }

  /// 当前缩放需要比基层细的层，而且源图能渲染全尺寸
  bool _fineNow() {
    final doc = ref.read(debouncedDocumentProvider);
    if (doc == null || ref.read(hiResSourceProvider) == null) return false;
    final l = _lods(doc);
    return l != null && l.lod < l.base;
  }

  /// 这一刻要显示哪些 tile：文档、源图、层、可见的 tile。不需要 tile 时为 null。[coarse] 见 [_lods]
  _Target? _target({bool? coarse}) {
    final src = ref.read(hiResSourceProvider);
    final displaySize = ref.read(hiResDisplaySizeProvider);
    final doc = ref.read(debouncedDocumentProvider);
    if (src == null || displaySize == null || doc == null) return null;
    final l = _lods(doc, coarse: coarse);
    if (l == null || l.lod >= l.base) return null;
    final out = doc.chain.outputSize;
    final fullOutSize = ui.Size(out.width.toDouble(), out.height.toDouble());
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, l.lod);
    final viewportSize = ref.read(hiResViewportSizeProvider);
    final viewerMatrix = ref.read(viewportTransformProvider);
    final visible = visibleTiles(
      layer: layer,
      fullOutSize: fullOutSize,
      displaySize: displaySize,
      viewportSize: viewportSize,
      viewerMatrix: viewerMatrix,
    );
    final focus = ViewTransform(
      outputSize: fullOutSize,
      displaySize: displaySize,
      viewerMatrix: viewerMatrix,
      viewportSize: viewportSize,
    ).visibleOutputRect();
    return (doc: doc, src: src, lod: l.lod, layer: layer, visible: visible, focus: focus);
  }

  DocRenderExecutor _executorFor(ShaderRegistry shaders) {
    if (!identical(shaders, _executorShaders)) {
      _executor = DocRenderExecutor(shaders, cache: ref.read(renderCacheProvider));
      _executorShaders = shaders;
    }
    return _executor!;
  }

  // ── 取样 ──

  /// 取样的那一小块在屏幕上的边长（逻辑像素）
  static const double sampleLogicalPixels = 3;

  /// 取样的那一小块：以 L0 输出空间的点 [at] 为中心、边长 [l0Side]（L0 像素）的正方形里，输出 LOD [lod] 那一层上
  /// 中心落在里面的像素；一个都没有时是这一点所在的那个像素。截在 [bounds] 里（点在外面时取最近的那个像素）
  @visibleForTesting
  static TileRect samplePatch(ui.Offset at, double l0Side, int lod, TileRect bounds) {
    assert(!bounds.isEmpty);
    final s = (1 << lod).toDouble();
    (int, int) span(double c, int lo, int hi) {
      // 像素 i 的中心在 pixelCenter(i)·s
      final half = pixelCenter(0);
      var a = ((c - l0Side / 2) / s - half).ceil(), b = ((c + l0Side / 2) / s - half).ceil();
      if (b <= a) {
        a = (c / s).floor();
        b = a + 1;
      }
      a = a.clamp(lo, hi - 1);
      return (a, b.clamp(a + 1, hi));
    }

    final (x0, x1) = span(at.dx, bounds.left, bounds.right);
    final (y0, y1) = span(at.dy, bounds.top, bounds.bottom);
    return TileRect(x0, y0, x1, y1);
  }

  /// 局部调整之前的画面（调色之后）上，L0 输出空间的点 [at] 周围一小块（[samplePatch]）的平均色，编码值 0–1。
  ///
  /// 和画面上看的是同一份：文档是 [debouncedDocumentProvider]；有 tile 时取看得见的那一层（拖滑块途中也取细的
  /// 那一层），否则取基层。只画碰到的 tile；不带 `transient`：像素和画面上的一样，缓存里的用得上。
  /// 没有源图、着色器、文档，或者渲染不成时回 null
  Future<({double r, double g, double b})?> sampleDeveloped(ui.Offset at) async {
    if (_disposed) return null;
    final shaders = ref.read(shaderRegistryProvider).value;
    final t = _target(coarse: false);
    final doc = t?.doc ?? ref.read(debouncedDocumentProvider);
    final src = t?.src ?? ref.read(previewSourceProvider);
    if (shaders == null || doc == null || src == null) return null;
    final lod = t?.lod ?? baseLodFor(doc, dragging: false);
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.developedSample, lod);
    if (layer.bounds.isEmpty) return null;
    final display = ref.read(hiResDisplaySizeProvider);
    final zoom = ref.read(zoomScaleProvider);
    final side = display == null || display.width <= 0 || zoom <= 0
        ? 0.0
        : sampleLogicalPixels * doc.chain.outputSize.width / (display.width * zoom);
    final patch = samplePatch(at, side, lod, layer.bounds);
    final ticket = _scheduler.begin(RenderLane.visible);
    try {
      await ticket.turn();
      if (_disposed) return null;
      return await averageOverTiles(
        _executorFor(shaders),
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.developedSample,
          source: CanonicalSource(src, doc.source),
          outputLod: lod,
          pause: ticket.pause,
        ),
        layer,
        patch,
      );
    } on DocRenderCancelled {
      return null;
    } on DisposedImageException {
      return null;
    } catch (e) {
      debugPrint('[ViewportRender] sample failed: $e');
      return null;
    } finally {
      ticket.end(presents: false);
    }
  }

  // ── 状态 ──

  void _set({ui.Image? base, EditDocument? baseDoc, Map<TileId, ui.Image>? tiles, bool? complete, bool dropBase = false}) {
    final b = dropBase ? null : (base ?? state.base);
    final bd = dropBase ? null : (baseDoc ?? state.baseDoc);
    final t = tiles ?? state.tiles;
    final c = complete ?? state.complete;
    final shown = _shown(bd, t);
    // 松手时留着的笔迹：画面上的文档画出了那一笔就撤掉（同一次状态更新里）。还没有源点的污点修复在文档里、
    // 但不在画面里（渲染跳过它）：它的笔迹留到源点写回之后的那一次渲染上屏
    if (_keptTraces.isNotEmpty && shown != null) {
      for (final k in [..._keptTraces]) {
        if (_docRendersStroke(shown, k.stroke)) {
          _keptTraces.remove(k);
        }
      }
    }
    final maskLocal = _maskShown;
    final liveMask = maskLocal != null && _liveMaskLocal == maskLocal;
    state = _current = ViewportRenderState(
      base: b,
      baseDoc: bd,
      tiles: t,
      complete: c,
      shownDoc: shown,
      liveTiles: _liveTiles,
      liveBase: _liveBaseImg ?? _keptBase?.image,
      maskLocal: maskLocal,
      maskBase: maskLocal != null && _maskBase?.local == maskLocal ? _maskBase!.image : null,
      // 只按整图显示的时候（[_maskWhole]）蒙版 tile 不显示（它们这时已经放掉了；每个像素只由一张图画），除了会话的
      // 整图换上之前留着的那些（[_maskTilesHeld]）
      maskTiles: maskLocal != null && _maskTilesFor == maskLocal && (!_maskWhole || _maskTilesHeld)
          ? _maskTiles
          : const {},
      liveMaskTiles: liveMask ? _liveMaskTiles : const {},
      liveMask: liveMask ? _liveMaskImg : null,
      liveTraces: [
        ?_liveTrace,
        for (final p in _promoTraces.values) p.shown,
        for (final k in _keptTraces) k.trace,
      ],
    );
  }

  /// [d] 里有没有 id 为 [id] 的笔画：局部调整的画笔组件里的，或者修饰层里的（修饰笔画的 id 就是它那一笔的 id）
  static bool _docHasStroke(EditDocument d, NodeId id) {
    for (final l in d.locals) {
      for (final c in l.components) {
        if (c is BrushComponent && c.strokes.any((s) => s.id == id)) return true;
      }
    }
    for (final l in d.retouch.layers) {
      if (l.strokes.any((s) => s.id == id)) return true;
    }
    return false;
  }

  /// [d] 的渲染里有没有 id 为 [id] 的笔画：在文档里（[_docHasStroke]），而且不是还没有源点的污点修复
  /// （`SpotHealData.pending`：渲染图里跳过，等搜到源点写回）
  static bool _docRendersStroke(EditDocument d, NodeId id) {
    for (final l in d.retouch.layers) {
      for (final s in l.strokes) {
        if (s.id != id) continue;
        return !(s is RetouchStroke && s.data is SpotHealData && (s.data as SpotHealData).isPending);
      }
    }
    return _docHasStroke(d, id);
  }

  /// 笔画 [stroke] 留着的笔迹撤掉（它不会画出来了：污点修复的搜索出错、放弃了）
  void dropKeptTrace(NodeId stroke) {
    if (_disposed) return;
    final n = _keptTraces.length;
    _keptTraces.removeWhere((k) => k.stroke == stroke);
    if (_keptTraces.length != n) _set();
  }

  /// 留着的笔迹都撤掉
  void _dropKeptTraces({bool notify = true}) {
    if (_keptTraces.isEmpty) return;
    _keptTraces.clear();
    if (notify) _set();
  }

  /// 最近一次给出的状态（onDispose 里用：那时不能读 state）
  ViewportRenderState _current = const ViewportRenderState();

  /// 画面上完整显示着的那份文档（见 [ViewportRenderState.shownDoc]）
  EditDocument? _shown(EditDocument? baseDoc, Map<TileId, ui.Image> tiles) {
    if (tiles.isEmpty) return baseDoc;
    final td = _tilesDoc;
    if (_covered(tiles)) return td;
    if (td == null || baseDoc == null) return null;
    return td.revision <= baseDoc.revision ? td : baseDoc;
  }

  /// 可见区域此刻全被 tile 盖住（当前内容的，或者等着被替换的旧 tile），而且正在画一批：这一批结束时完成；
  /// 否则为 null。基层这时被 tile 挡着看不见，等这一批画完再画——两边同时画是在抢同一个 GPU，
  /// 看得见的那一个反而晚出来
  Future<void>? get coveringBatch {
    final batch = _batch;
    if (batch == null || !debugPreviewYields) return null;
    return _hiddenBehindTiles() ? batch.future : null;
  }

  /// [t] 是拖滑块时粗一层的那一层（比静止时要显示的层粗）
  bool _isCoarse(_Target t) => _coarse && t.lod != _lods(t.doc, coarse: false)?.lod;

  /// 一批开始时画的是粗一层（[coarse]），现在已经松手了：它的结果过时了，不能上屏
  bool _staleCoarse(bool coarse) => coarse && !_coarse;

  /// 基层此刻完全被 tile 盖住
  bool _hiddenBehindTiles() => _covered(state.tiles);

  /// 视口被 [tiles] 完全盖住：现在要显示的那一层里可见的 tile 都在；拖滑块换层的途中（[dragCoarserTiles]），
  /// 换之前那一层的可见 tile 都在也算（新的一层整批到齐之前，画面上是它们）
  bool _covered(Map<TileId, ui.Image> tiles) {
    if (tiles.isEmpty) return false;
    bool by(_Target? t) => t != null && t.visible.isNotEmpty && t.visible.every(tiles.containsKey);
    if (by(_target())) return true;
    return (_coarse || _coarseLod != null) && by(_target(coarse: !_coarse));
  }

  void _markStale() {
    if (state.complete) _set(complete: false);
  }

  /// 文档 / 源图变了：画面上的 tile 可能不是当前内容了（留着，新的一批就绪再换）
  void _markContentStale() {
    if (state.tiles.isNotEmpty) _contentStale = true;
    _markStale();
  }

  // ── 视口 ──

  /// 视口变了：先把缓存里有的补上（不动 GPU），停下 [kViewSettle] 后再画没有的——画新 tile 的 pass 会和
  /// 平移 / 缩放的帧抢 GPU。
  ///
  /// 去抖只管「没有在画的时候什么时候开始」。**已经在画的一批被视口的变化打断之后，不等停稳、马上按那一刻的视口
  /// 再起一批**（[_schedule] 的 finally）：连续平移时一批接一批。量过要不要也等停稳（阶段 6 审查的收尾，第 8 项 b；
  /// 手机 N = 500，250 ms 的连续平移到新区域 ×3，两种做法各两轮）：停下 → 清晰平均 523 ms 对 536 ms，平移中的
  /// 最长帧 22–35 ms 对 21–33 ms——没有差别，保留马上再起（在画的那一批说明这一带有没缓存的 tile，接着画的是
  /// 当下视口要的；按帧限量已经让这些 pass 不挡帧）
  void _onViewChanged() {
    _viewGen++;
    _prefetchGen++;
    _selGen++;
    // 为粗一层备的中间结果是上一个视口的：不再替它们保鲜（缓存紧的时候让它们先于刚离开的那一屏最终 tile 走——
    // 手机 N = 500：平移一下再回来 50 → 260–440 ms，就是它们占着「刚用过」的位置）；停稳、空闲之后按新的视口再备
    _coarseWarm = const [];
    _trackPan();
    _wantFullSource();
    final fine = _fineNow();
    if (!fine) {
      if (_wasFine) {
        _wasFine = false;
        // 不再需要 tile：留 2 s 再放（来回缩放时不闪）。有内容过时的 tile 时不留——不会再有人替换它们
        _contentStale ? _evictNow() : _evictLater();
      }
      // 基层重新看得见了：不用再等空闲（整图的蒙版提示同样）
      _wakeBase();
      _runMaskBase();
      _liveViewChanged();
      return;
    }
    _wasFine = true;
    // 新露出来的 tile 还没有：可见区域不再是「都清晰」
    final covered = _covered(state.tiles);
    if (state.complete && !covered) _markStale();
    if (!covered) _wakeBase();
    _fillFromCache();
    _triggerRender();
    _liveViewChanged();
  }

  void _trackPan() {
    final display = ref.read(hiResDisplaySizeProvider);
    final doc = ref.read(debouncedDocumentProvider);
    if (display == null || doc == null) return;
    final out = doc.chain.outputSize;
    final r = ViewTransform(
      outputSize: ui.Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: display,
      viewerMatrix: ref.read(viewportTransformProvider),
      viewportSize: ref.read(hiResViewportSizeProvider),
    ).visibleOutputRect();
    if (r == null) return;
    final last = _lastCenter;
    _lastCenter = r.center;
    if (last == null) return;
    final d = r.center - last;
    // 小于视口的 2%：算没动（缩放时中心的抖动）
    if (d.distance > 0.02 * math.max(r.width, r.height)) _panDir = d;
  }

  void _triggerRender() {
    _settlePending = true;
    _settle.run(kViewSettle, () {
      _settlePending = false;
      _schedule();
    });
  }

  /// 视口变了、还在等它停稳（[kViewSettle]）
  bool _settlePending = false;

  /// 把可见的、缓存里已经有的 tile 立刻补上（平移回看过的地方、预加载过的地方）。不画新的
  Future<void> _fillFromCache() async {
    // 上一笔还在晋升：等它把缓存放好（放好之后会再排）
    if (_promoting != null) return;
    if (_filling) {
      _fillAgain = true;
      return;
    }
    final t = _target();
    final shaders = ref.read(shaderRegistryProvider).value;
    if (t == null || shaders == null) return;
    final mask = _maskRenderLocal;
    // 蒙版提示的 tile 只在静止时要显示的那一层上补；拖动中不补（蒙版没变时 tile 照旧，改到了时显示整图）
    final maskFill =
        mask != null &&
        !ref.read(isUserDraggingSliderProvider) &&
        !_isCoarse(t) &&
        _hasMask(t.doc, mask) &&
        !_maskCurrent(t, mask);
    // 都已经在画面上、而且没有等着被替换的：没有可补的
    if (state.complete && t.visible.every(state.tiles.containsKey) && !maskFill) return;
    _filling = true;
    _fillAgain = false;
    final viewGen = _viewGen, docGen = _docGen;
    // 这一批取的是不是拖滑块时粗一层的那一层：现在就定下来（下面有 await，回来时可能已经松手）
    final coarse = _isCoarse(t);
    final fresh = <TileId, ui.Image>{};
    final keys = <TileId, int>{};
    try {
      await _executorFor(shaders).renderTiles(
        DocRenderRequest(
          document: t.doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(t.src, t.doc.source),
          outputLod: t.lod,
        ),
        t.visible,
        (id, image) => fresh[id] = image,
        want: (id, key) {
          keys[id] = key;
          return _keys[id] != key || !state.tiles.containsKey(id);
        },
        cacheOnly: true,
      );
      // 松手了（[_staleCoarse]）：粗一层的这一批不要了，原来那一层由松手时排的那一批画
      if (_disposed || viewGen != _viewGen || docGen != _docGen || _staleCoarse(coarse)) {
        _disposeTiles(fresh.values);
        return;
      }
      // 只填空位：等着被替换的旧 tile 由渲染的那一批一起换（不然同一屏里新旧参差）
      final add = <TileId, ui.Image>{};
      for (final e in fresh.entries) {
        if (state.tiles.containsKey(e.key)) {
          _disposeLater(e.value);
        } else {
          add[e.key] = e.value;
        }
      }
      // 这一批从这里起归画面（或已经排了释放）：后面出错时不能再当成手里的图放掉
      fresh.clear();
      if (add.isNotEmpty) _show(t.doc, add, keys, coarse: coarse);
      // 可见的都补齐了（平移回看过的地方）：已经清晰，不用等去抖之后的那一批来确认
      _settleOn(t.doc, t.visible, keys);
      // 蒙版提示的 tile（7d）：同样只补缓存里有的空位
      if (maskFill) {
        final m = mask!;
        final mfresh = <TileId, ui.Image>{};
        final mkeys = <TileId, int>{};
        try {
          await _executorFor(shaders).renderTiles(
            DocRenderRequest(
              document: t.doc,
              purpose: DocPurpose.maskView,
              maskLocal: mask,
              source: CanonicalSource(t.src, t.doc.source),
              outputLod: t.lod,
            ),
            t.visible,
            (id, image) => mfresh[id] = image,
            want: (id, key) {
              mkeys[id] = key;
              return _maskWhole || _maskTilesFor != mask || _maskKeys[id] != key || !_maskTiles.containsKey(id);
            },
            cacheOnly: true,
          );
        } catch (_) {
          _disposeTiles(mfresh.values);
          rethrow;
        }
        if (_disposed || viewGen != _viewGen || docGen != _docGen || _staleCoarse(coarse) || mask != _maskRenderLocal) {
          _disposeTiles(mfresh.values);
          return;
        }
        if (_maskWhole) {
          // 只按整图显示的时候：缓存里正好有整批当前的才换上、退出（[_runMaskTiles] 同一条规矩）
          if (_strokeIntent == null &&
              _promoting == null &&
              !ref.read(isUserDraggingSliderProvider) &&
              t.visible.every(mfresh.containsKey)) {
            _maskWhole = false;
            _selEvent('maskTiles');
            _showMaskTiles(m, mfresh, mkeys, visible: t.visible);
            _settleMaskOn(t.doc, m, t.visible, mkeys);
          } else {
            _disposeTiles(mfresh.values);
          }
          return;
        }
        final madd = <TileId, ui.Image>{};
        for (final e in mfresh.entries) {
          if (_maskTilesFor == mask && _maskTiles.containsKey(e.key)) {
            _disposeLater(e.value);
          } else {
            madd[e.key] = e.value;
          }
        }
        if (madd.isNotEmpty) _showMaskTiles(m, madd, mkeys);
        _settleMaskOn(t.doc, m, t.visible, mkeys);
      }
    } on DocRenderCancelled {
      _disposeTiles(fresh.values);
    } catch (e) {
      _disposeTiles(fresh.values);
      debugPrint('[ViewportRender] cache fill failed: $e');
    } finally {
      _filling = false;
      if (_fillAgain && !_disposed) _fillFromCache();
    }
  }

  Future<void> _schedule() async {
    // 上一笔还在晋升：提交后的文档的这一批等缓存里放好了再排（[liveCommit] 结束时会排），那时才全部命中
    if (_promoting != null) return;
    if (_rendering) {
      // 进行中的一批按它自己的规则结束（isCancelled），然后按最新的状态重排
      _pending = true;
      return;
    }
    final t = _target();
    if (t == null) return;
    ref.read(renderCacheProvider).setFocus(t.focus);
    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) return; // shader 未就绪，下次触发再试

    _rendering = true;
    _pending = false;
    _prefetchGen++;
    final batch = _batch = Completer<void>();
    final ticket = _scheduler.begin(RenderLane.visible);
    final viewGen = _viewGen, docGen = _docGen;
    final dragging = ref.read(isUserDraggingSliderProvider);
    if (debugRecordSelEvents) _selEvent('vb lod=${t.lod} drag=${dragging ? 1 : 0}');
    // 上一批被文档的变化打断了：这一批画完（像拖滑块途中那样），画面才换得上去
    final protected = _protectNext;
    final visible = t.visible;
    final keys = <TileId, int>{};
    final fresh = <TileId, ui.Image>{};
    // 这一批画的是拖滑块时粗一层的那一层
    final coarse = _isCoarse(t);
    if (coarse) {
      // 原来那一层的中间结果松手就要用：记成刚用过
      if (_fineKeys.isEmpty) {
        _fineKeys = [
          for (final e in _keys.entries)
            if (e.key.lod != t.lod) e.value,
        ];
      }
      final cache = ref.read(renderCacheProvider);
      for (final k in _fineKeys) {
        cache.touch(CacheKind.finalTile, k);
      }
    } else {
      _fineKeys = const [];
      if (_coarseWarm.isNotEmpty) {
        final cache = ref.read(renderCacheProvider);
        for (final k in _coarseWarm) {
          cache.touch(k.$1, k.$2);
        }
      }
    }
    // 换层（拖滑块：细的 → 粗一层；松手：粗一层 → 细的）：画面上另一层的 tile 盖着视口
    final swapsLevel =
        (coarse && state.tiles.keys.any((id) => id.lod != t.lod)) || (_coarseLod != null && _coarseLod != t.lod);

    // 这一批里有没有「要替换掉画面上旧 tile」的：有就整批就绪后一起换；只是填空位时来一个显示一个。
    // 换层时也整批换：新旧两层内容不同（旧的是拖动之前 / 拖动途中的），不能参差着显示
    bool replaces() => swapsLevel || visible.any((v) => state.tiles.containsKey(v) && _keys[v] != keys[v]);
    bool? atomic;
    var rendered = 0;
    var cancelledByDoc = false;
    // 这一批把画面上过时的 tile 换掉了（文档变了：撤销、重做……）
    var replacedStale = false;
    // 这一批往画面上换过 tile。一张都没有换（键都没变：晋升之后核对的那一批）时没有要先走的那一帧
    var presented = false;
    final stats = TileBatchStats();
    bool isCancelled() {
      if (_disposed) return true;
      // 松手了：粗一层的这一批不用画完，马上按原来的层画
      if (coarse && !_coarse) return true;
      // 视口、源图变了：画过至少一个 tile 之后让位（画好的已经在缓存里，重排后直接取）。画过几个看执行器
      // 自己记的（stats.rendered）：整批一起交的一批（要替换过时的 tile、按帧限量开着）里，onTile 要到最后
      // 才被调用，只数它的话这样的一批永远不让，视口变了也要把旧视口的 tile 全部画完
      if (viewGen != _viewGen) return rendered > 0 || stats.rendered > 0;
      // 文档变了：拖滑块途中的一批、上一批刚被打断过的这一批画完（否则每一步都被下一步打断，永远换不
      // 上去）；别的修改（画了一笔、撤销……）马上让位，没受影响的 tile 重排后从缓存取
      if (docGen != _docGen && !dragging && !protected) {
        cancelledByDoc = true;
        return true;
      }
      return false;
    }

    try {
      // 蒙版提示的 tile（7d）不在这一批里：跟在后面单独画（[_runMaskTiles]，`background` 档，下面 finally 里叫起来）。
      // 拖动中改到了蒙版时显示整图（[_runMaskBase]）
      // 与基层同一张渲染图，输出 LOD = 显示的层；只画看得见、内容不是当前文档的 tile
      await _executorFor(shaders).renderTiles(
        DocRenderRequest(
          document: t.doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(t.src, t.doc.source),
          outputLod: t.lod,
          transient: dragging,
          isCancelled: isCancelled,
        ),
        visible,
        (id, image) {
          rendered++;
          atomic ??= replaces();
          if (atomic!) {
            fresh[id] = image;
          } else if (_disposed || viewGen != _viewGen || docGen != _docGen || _staleCoarse(coarse)) {
            image.dispose();
          } else {
            _show(t.doc, {id: image}, keys, coarse: coarse);
            presented = true;
          }
        },
        want: (id, key) {
          keys[id] = key;
          return _keys[id] != key || !state.tiles.containsKey(id);
        },
        // 要替换画面上过时的 tile：反正等整批到齐才换，不用逐个等 GPU
        together: () => atomic ??= replaces(),
        stats: stats,
      );
      if (debugRecordSelEvents) _selEvent('vbe r=${stats.rendered} h=${stats.hits}');
      _protectNext = false;
      // 补画新露出来的 tile 的一批（不是替换、不是拖动途中）：记下每个 tile 的耗时备查
      if (atomic == false && !dragging && viewGen == _viewGen) _noteFillCost(stats);
      if (_disposed) {
        _disposeTiles(fresh.values);
        return;
      }
      if (viewGen != _viewGen) {
        // 画完才发现视口变了：都在缓存里，下一批会取到
        _disposeTiles(fresh.values);
        return;
      }
      // 画完才发现已经松手了：粗一层的这一批不上屏、不算「到齐」。isCancelled 里的同一个条件只在检查点上问，
      // 松手落在最后一个检查点之后时（整批命中缓存：一个检查点都没有；真机上等 GPU 做完的那一段）这一批是
      // 正常返回的——原来照样把它换上去，松手之后画面闪回粗一层、还报「已清晰」，接下来原来那一层的一批出错时
      // 这些粗的 tile 就一直留着。松手时已经排了原来那一层的一批（finally 里接着画）
      if (_staleCoarse(coarse)) {
        _disposeTiles(fresh.values);
        return;
      }
      // 文档又变了：拖滑块途中、或者这一批受保护时，仍然把它换上去（比画面上的新），下一批接着画最新的
      if (docGen != _docGen && !dragging && !protected) {
        _disposeTiles(fresh.values);
        return;
      }
      if (fresh.isNotEmpty) {
        _show(t.doc, fresh, keys, coarse: coarse);
        presented = true;
        replacedStale = !swapsLevel;
      }
      if (docGen == _docGen) {
        _settleOn(t.doc, visible, keys);
      } else {
        _noteShown(t.doc, visible, keys);
      }
    } on DocRenderCancelled {
      _disposeTiles(fresh.values);
      _protectNext = cancelledByDoc;
    } catch (e) {
      _disposeTiles(fresh.values);
      debugPrint('[ViewportRender] tiles failed: $e');
      // 画不出来：过时的 tile 不能一直盖在基层上
      if (!_disposed && _contentStale) _evictNow();
    } finally {
      ticket.end(presents: presented);
      _selEvent('vbx');
      _rendering = false;
      if (identical(_batch, batch)) _batch = null;
      batch.complete();
      // 期间又有人排过、或者视口 / 文档变了：马上按最新的状态再起一批。视口还在动（去抖还在等）时也不等它
      // 停稳——见 [_onViewChanged] 上面量的结果
      if (!_disposed && (_pending || viewGen != _viewGen || docGen != _docGen)) {
        _pending = false;
        _schedule();
      }
      // 蒙版提示的 tile 跟在效果的这一批后面（平时在 `background` 档：上面马上又起的一批、整图预览、会话的备料都先走；
      // 这一批刚把过时的效果 tile 换掉时，画面上的蒙版 tile 多半也过时了，紧跟着换）
      if (!_disposed && _maskRenderLocal != null) _runMaskTiles(afterStale: replacedStale && !dragging);
    }
  }

  /// 把 [images] 换到画面上（替换同一个 tile 的旧图）。[coarse]：它们是拖滑块时粗一层画的
  void _show(EditDocument doc, Map<TileId, ui.Image> images, Map<TileId, int> keys, {bool coarse = false}) {
    final tiles = Map<TileId, ui.Image>.from(state.tiles);
    for (final e in images.entries) {
      final old = tiles[e.key];
      tiles[e.key] = e.value;
      _keys[e.key] = keys[e.key]!;
      if (old != null) _disposeLater(old);
    }
    _placedDoc = doc;
    if (coarse && images.isNotEmpty) _coarseLod = images.keys.first.lod;
    _set(tiles: tiles, complete: false);
  }

  /// 画面上已经没有拖滑块时粗一层画的 tile 了
  void _forgetCoarseIfGone(Map<TileId, ui.Image> tiles) {
    final lod = _coarseLod;
    if (lod != null && !tiles.keys.any((id) => id.lod == lod)) _coarseLod = null;
  }

  /// 一批画完、但是文档已经又变了（拖滑块途中、受保护的一批）：可见的 tile 都是 [doc] 的内容，记下来
  /// （[ViewportRenderState.shownDoc]）；它们相对最新的文档仍然是过时的
  void _noteShown(EditDocument doc, List<TileId> visible, Map<TileId, int> keys) {
    final all = visible.every((v) => state.tiles.containsKey(v) && _keys[v] == keys[v]);
    if (!all || visible.isEmpty) return;
    _tilesDoc = doc;
    // 别的层的 tile 这时都比这一批旧，而视口已经被这一批盖满：放掉（拖滑块换层时，换之前那一层细的 tile 画在
    // 上面，不放的话新的一批看不见）
    final lod = visible.first.lod;
    final tiles = <TileId, ui.Image>{};
    for (final e in state.tiles.entries) {
      if (e.key.lod == lod) {
        tiles[e.key] = e.value;
      } else {
        _keys.remove(e.key);
        _disposeLater(e.value);
      }
    }
    _forgetCoarseIfGone(tiles);
    _set(tiles: tiles.length == state.tiles.length ? null : tiles);
  }

  /// 一批画完、状态是最新的：可见的 tile 都是当前内容。这时把不再需要的放掉（别的层级的、视口外的——
  /// 它们在缓存里，回来时直接取），并安排预加载
  void _settleOn(EditDocument doc, List<TileId> visible, Map<TileId, int> keys) {
    final keep = visible.toSet();
    final allCurrent = visible.every((v) => state.tiles.containsKey(v) && _keys[v] == keys[v]);
    if (!allCurrent) return;
    final tiles = <TileId, ui.Image>{};
    for (final e in state.tiles.entries) {
      if (keep.contains(e.key)) {
        tiles[e.key] = e.value;
      } else {
        _keys.remove(e.key);
        _disposeLater(e.value);
      }
    }
    _placedDoc = doc;
    _tilesDoc = doc;
    _contentStale = false;
    _forgetCoarseIfGone(tiles);
    _set(tiles: tiles, complete: visible.isNotEmpty);
    _armSelectedCoverage();
    _armLive();
    _armPrefetch();
  }

  /// 画面上的 tile 现在就放掉。[keepLive]：备好的会话留着
  void _evictNow({bool notify = true, bool keepLive = false}) {
    _disposeTiles(state.tiles.values);
    _keys.clear();
    // 蒙版提示的 tile 跟着走（同一层、同样的位置）；不要 tile 了，「只按整图显示」也就不作数了
    _dropMaskTiles(notify: false);
    _maskWhole = false;
    _placedDoc = null;
    _tilesDoc = null;
    _contentStale = false;
    _coarseLod = null;
    if (notify && (state.tiles.isNotEmpty || state.complete)) _set(tiles: const {}, complete: false);
    // 基层重新看得见了
    _wakeBase();
    // 备好的会话的目标没有了（涂抹中的不动：视口停稳之后按那时的情况另开）
    if (!keepLive && _strokeIntent == null) _dropLiveGroup();
  }

  /// 不再需要 tile 之后延迟放掉画面上的（2 s 宽限，避免来回缩放时闪）。缓存不动：它有自己的预算
  void _evictLater() {
    final tiles = state.tiles;
    Future.delayed(const Duration(seconds: 2), () {
      if (_disposed) return;
      if (_fineNow() || !identical(state.tiles, tiles)) return;
      // 视口停稳时会话已经按整图另开过了（[_liveViewChanged]），和这些 tile 无关：不撤，由 [_armLive] 比键，对不上才换
      _evictNow(keepLive: true);
      _armLive();
    });
  }

  void _disposeTiles(Iterable<ui.Image> tiles) {
    for (final img in tiles.toList()) {
      _disposeLater(img);
    }
  }

  void _disposeLater(ui.Image img) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      try {
        img.dispose();
      } catch (_) {}
    });
  }

  // ── 基层（整图预览）──

  /// 显示基层的 widget 挂上来了（主预览在画面上）。与 [detachBase] 成对
  void attachBase() {
    _dropBaseIfMisplaced(ref.read(debouncedDocumentProvider));
    _baseUsers++;
    _wantFullSource();
    _runBase();
    _runMaskBase();
  }

  /// 这一刻要显示的画面用得上全尺寸的像素、而手里还没有（从解码缓存取回来的 RAW）：让它现在就开始解码
  /// （`ImageNotifier.requestFullSource`：Android 上本来要等显示之后空闲 2 秒才解）。用得上 = 当前缩放要比基层细的
  /// 层，或者基层本身会因此不同（`DocRenderExecutor.benefitsFromFullSource`）
  void _wantFullSource() {
    if (ref.read(hiResSourceProvider) != null) return;
    final doc = ref.read(debouncedDocumentProvider);
    final src = ref.read(previewSourceProvider);
    if (doc == null || src == null) return;
    final l = _lods(doc);
    if (l == null) return;
    final need =
        l.lod < l.base ||
        (_baseUsers > 0 &&
            DocRenderExecutor.benefitsFromFullSource(
              DocRenderRequest(
                document: doc,
                purpose: DocPurpose.viewport,
                source: CanonicalSource(src, doc.source),
                outputLod: l.base,
              ),
            ));
    if (need) ref.read(imageNotifierProvider.notifier).requestFullSource();
  }

  /// 主预览不在画面上的时候（裁剪编辑、左右对比……）输出的几何变了：留着的基层是按旧的几何画的，回来时不能把它
  /// 拉伸到新的画幅里顶着——放掉，回来先出一帧草稿。主预览在画面上时不放（撤销一次裁剪：旧的顶一下，新的马上到）
  void _dropBaseIfMisplaced(EditDocument? doc) {
    final shown = state.baseDoc;
    if (state.base == null || shown == null) return;
    if (_baseUsers > 0 && doc != null) return;
    if (doc == null || doc.chain != shown.chain) _clearBase();
  }

  void detachBase() {
    if (_baseUsers > 0) _baseUsers--;
  }

  /// 整图的蒙版提示放掉（换了一张图）
  void _clearMaskBase() {
    _maskGen++;
    _maskBaseLater.cancel();
    _maskBaseScheduled = false;
    final b = _maskBase;
    if (b == null) return;
    _maskBase = null;
    _disposeLater(b.image);
    _set();
  }

  void _clearBase() {
    // 松手之后留着显示的那一张（晋升出来的）跟着放掉
    _dropKeptBase(notify: false);
    _baseKey = null;
    final old = state.base;
    if (old == null) {
      if (state.liveBase != null) _set();
      return;
    }
    _disposeLater(old);
    _set(dropBase: true);
  }

  Future<void> _runBase() async {
    if (_disposed || _baseUsers == 0) return;
    // 上一笔还在晋升：等它把缓存放好（[liveCommit] 结束时会再来）
    if (_promoting != null) return;
    if (_baseRendering) {
      _basePending = true;
      // 正在等空闲（被 tile 盖住）：让它重新计时
      _wakeBase();
      return;
    }
    if (ref.read(shaderRegistryProvider).value == null ||
        ref.read(previewSourceProvider) == null ||
        ref.read(debouncedDocumentProvider) == null) {
      return;
    }
    _baseRendering = true;
    _basePending = false;
    _prefetchGen++;
    RenderTicket? ticket;
    try {
      // 被 tile 挡着：让正在画的那一批先画完；完全被盖住时等到空闲。之后按那时最新的文档画
      await _baseTurn();
      if (_disposed || _baseUsers == 0) return;
      _basePending = false;
      final shaders = ref.read(shaderRegistryProvider).value;
      final src = ref.read(previewSourceProvider);
      final doc = ref.read(debouncedDocumentProvider);
      if (shaders == null || src == null || doc == null) return;
      final gen = _baseGen;
      final isDragging = ref.read(isUserDraggingSliderProvider);
      // 还什么都没有显示（刚打开这张图）：先出一帧「拖动途中」的画面，再换成正式的。带降噪的文档的正式渲染要先在
      // 全尺寸上降噪（执行器的 denoiseMode），手机上要等一两秒
      final draft = !isDragging && state.base == null;
      // 被 tile 完全盖住的基层没有人看：排在直方图、缩略图后面（它们等的是「比自己优先的都结束」）
      final hidden = state.base != null && _hiddenBehindTiles();
      ticket = _scheduler.begin(hidden ? RenderLane.prefetch : RenderLane.preview);
      final t = ticket;
      // 可见的一批刚结束：等显示它的那一帧走了再开始
      await t.turn();
      if (_disposed || _baseUsers == 0) return;
      final result = await _executorFor(shaders).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(src, doc.source),
          outputLod: baseLodFor(doc, dragging: isDragging),
          // 拖动途中的结果下一步就过时：在缓存里最先淘汰
          transient: isDragging || draft,
          // 正式的渲染可以很久（全尺寸降噪）：有新的修改在等就让位，算好的部分留在缓存里
          isCancelled: isDragging || draft ? null : () => _basePending || _disposed || _baseUsers == 0,
          pause: t.pause,
        ),
      );
      ticket.end();
      ticket = null;
      if (draft) _basePending = true;
      if (gen != _baseGen || _disposed) {
        result.dispose();
        return;
      }
      final old = state.base;
      // 松手之后留着显示的那一张（晋升出来的）到这里换成正常渲染的基层。落地的这一张不是最新的文档、里面又没有
      // 那一笔（松手之前就开始画的）时先留着：更新的一帧马上来，这时放掉的话画面会退回去一下。里面有那一笔的就
      // 放掉，哪怕不是最新的文档——拖滑块途中每一帧落地时文档都已经又变了，一直留着的话画面停在松手时的内容，
      // 滑块没有反馈（松手后基层还没换上就开始拖：晋升的条目没存进缓存时那一次是真的渲染）
      final kept = _keptBase;
      if (kept != null && (identical(doc, ref.read(debouncedDocumentProvider)) || _docHasStroke(doc, kept.stroke))) {
        _dropKeptBase(notify: false);
      }
      _baseKey = result.contentKey;
      _set(base: result.image, baseDoc: doc);
      if (old != null) _disposeLater(old);

      // overlay（修饰工具的涂抹预览）从显示中的输出图取内容
      ref.read(developOutputProvider.notifier).update(result.image.clone());
      ref.read(lastRenderedDocumentProvider.notifier).set(doc);
      // 递增渲染代数，通知 overlay / 性能脚本「这一帧已经出来了」
      ref.read(renderedPreviewGenerationProvider.notifier).increment();

      // 首次渲染后趁空闲按节点类型预热（内容不重要，只需一张纹理作 sampler）
      if (!_warmedUp && debugWarmup) {
        _warmedUp = true;
        _runWarmup(shaders, result.image);
      }
      // 这张图第一帧正式的画面出来了：趁空闲把源图细一层的层级算好。全尺寸的像素还没有到（从解码缓存取回来的
      // RAW）时预热什么都做不了，**不记「预热过了」**：像素之后挂到同一张图上（源图身份不变），那时基层再核对
      // 一遍（hiResSourceProvider 的监听），到这里再来。原来第一帧就记下了，identical 的判断把重试挡住，这样的
      // 图一直没有细一层的预热（第一次旋转 / 拉直要现从全尺寸缩小）。标准图没有像素，永远不用预热
      if (!draft &&
          !isDragging &&
          !identical(_levelWarmedFor, src) &&
          CanonicalSource(src, doc.source).pixels != null) {
        _levelWarmedFor = src;
        unawaited(_prewarmSourceLevel(shaders, src, doc));
      }
      if (!draft && !isDragging) {
        _armSelectedCoverage();
        _armLive();
        // 被 tile 盖住的这一张没有换上看得见的东西：可见的那一批到齐时安排的预加载还作数的话照它的排法，不重新等
        if (!(hidden && _prefetchArmed == _prefetchGen)) _armPrefetch();
      }
    } on DocRenderCancelled {
      // 让位给新的修改：下面的 finally 接着画
    } on DisposedImageException {
      // 纹理已 dispose，跳过本帧，等待下次渲染
      debugPrint('[ViewportRender] base skipped: source image disposed');
    } catch (e, st) {
      // 缺 shader 或某个节点失败：保留上一帧，不显示缺 pass 的结果
      debugPrint('[ViewportRender] base failed, keeping last frame: $e');
      debugPrint('$st');
    } finally {
      ticket?.end();
      _baseRendering = false;
      if (_basePending && !_disposed && _baseUsers > 0) {
        _basePending = false;
        _runBase();
      }
    }
  }

  void _wakeBase() {
    final wake = _baseWake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  /// 基层开始画之前：视口被 tile 盖住、正在画一批时等这一批（[coveringBatch]）；完全被盖住（看不见）时等到
  /// [kHiddenBaseDelay] 里没有新的修改。重新看得见（缩小、tile 被逐出）时马上返回。还没有第一帧时不等
  Future<void> _baseTurn() async {
    if (!debugPreviewYields) return;
    while (!_disposed) {
      final batch = coveringBatch;
      if (batch != null) {
        await batch;
        continue;
      }
      if (state.base == null || !_hiddenBehindTiles()) return;
      final docGen = _docGen;
      final wake = _baseWake = Completer<void>();
      final timer = Timer(kHiddenBaseDelay, () {
        if (!wake.isCompleted) wake.complete();
      });
      await wake.future;
      timer.cancel();
      if (identical(_baseWake, wake)) _baseWake = null;
      // 销毁时也会被叫醒：之后不能再读 state
      if (_disposed) return;
      // 等的时候没有新的修改：空闲够久了（或者被叫醒是因为重新看得见了：下一轮循环会返回）
      if (docGen == _docGen && _hiddenBehindTiles()) return;
    }
  }

  /// 源图比缩小图细一层的层级预先算好放进渲染缓存（[DocRenderExecutor.prewarmFinerLevel]）：文档第一次要
  /// 重采样（旋转、拉直……）时的整图预览、放大到 50% 上下的 tile 都读它，不预热的话那一次要等它从全尺寸的像素
  /// 缩小出来。换了图就停；有可见的渲染、交互时让路
  Future<void> _prewarmSourceLevel(ShaderRegistry shaders, ui.Image src, EditDocument doc) async {
    final ticket = _scheduler.begin(RenderLane.prefetch);
    try {
      await _executorFor(shaders).prewarmFinerLevel(
        CanonicalSource(src, doc.source),
        isCancelled: () => _disposed || !identical(ref.read(previewSourceProvider), src),
      );
    } on DocRenderCancelled {
      // 换图了
    } catch (e) {
      // 只是预热：失败了用到时照常现算
      debugPrint('[ViewportRender] source level prewarm failed: $e');
    } finally {
      ticket.end();
    }
  }

  void _runWarmup(ShaderRegistry shaders, ui.Image sample) {
    if (_disposed) return;
    ui.Image clone;
    try {
      clone = sample.clone();
    } catch (_) {
      return;
    }
    final tasks = buildWarmupTasks(shaders: shaders, sample: clone);
    if (tasks.isEmpty) {
      clone.dispose();
      return;
    }
    unawaited(
      runWarmupChain(
        tasks,
        clone,
        isMounted: () => !_disposed,
        idle: () => _scheduler.idleFor(RenderScheduler.kIdleBeforePrefetch),
      ),
    );
  }


  // ── 蒙版提示（7d）──
  //
  // 原来由局部调整的 overlay 自己画：整图一张（长边 ≤ 1024 px），放大时是糊的；拖渐变手柄时它排在可见的 tile 后面，
  // 1:1 时整个拖动期间一张都换不上。现在由这里出，overlay 只报「显示哪个局部调整的」（[showMask]）：
  // - 放大（有 tile）时，可见的 tile 按 `Tap.mask` 画（[_runMaskTiles]）：与效果的 tile 同一层、同一套键（结果按蒙版的键
  //   存成 `CacheKind.mask`），**跟在效果的那一批后面、单独一个任务，`background` 档**（7d 第二个会话：原来与效果同一批、
  //   先画，放大到 1:1 时效果的 tile 要等它——N = 500 那一段 808 ms，两边共用的覆盖率先在这一段光栅化）。换上的规矩与
  //   效果的 tile 一样；
  // - 整图一张（[maskBaseLodFor]）垫在下面：适应窗口时只有它；放大时新露出来的地方还没有 tile 时不出现空白。被蒙版的
  //   tile 完全盖住时推迟，[kHiddenBaseDelay] 里没有新的修改才画，排在最低的一档（与基层一样）；
  // - **蒙版 tile 只在画面稳定、它们是当前的时候用；拖动中、还没画好的时候用整图**（[_maskWhole]）：拖动中改到了蒙版
  //   （可见的蒙版 tile 的键对不上，[_runMaskBase] 核对）时画面上只有整图，整图有自己的节奏（每次文档变了按最新的画，
  //   单飞，与可见的 tile 同一档）；涂抹中蒙版那一侧的会话按整图时同样。之后一批可见的蒙版 tile 整批到齐再换上；
  // - 涂抹中蒙版那一侧的实时会话的目标就是这些（[_liveSpec]）：可见的蒙版 tile 都是当前的时候按 tile，否则按整图；
  //   松手晋升出来的连同键直接换进来；
  // - 画笔工具指着效果是中性、蒙版提示关着的局部调整时（涂抹期间临时显示它的蒙版提示，§3.5.33 规则 9），照样画它的
  //   蒙版、只是不显示：会话要拿它们当底（[_maskRenderLocal]）。
  // 关掉提示、换选中的局部调整时，旧的不主动从缓存里清：按最久没用淘汰（视口外的蒙版 tile 是「视口外 tile 的中间
  // 结果」，与别的中间结果一样先走）。

  /// overlay 报的：显示哪个局部调整的蒙版提示（null = 不显示）、谁报的
  NodeId? _maskWant;
  Object? _maskOwner;

  /// 画面上的蒙版提示 tile（[_maskTilesFor] 的）和它们的内容键（不在 [_maskKeys] 里的是等着被替换的）
  Map<TileId, ui.Image> _maskTiles = const {};
  final _maskKeys = <TileId, int>{};
  NodeId? _maskTilesFor;

  /// 可见的蒙版提示 tile 上一次全是当前内容时的那份文档（[_settleMaskOn]）
  EditDocument? _maskTilesDoc;

  /// 测试、性能脚本：可见的蒙版提示 tile 上一次全是当前内容时的那份文档
  @visibleForTesting
  EditDocument? get debugMaskTilesDoc => _maskTilesDoc;

  /// **蒙版提示只按整图显示**（7d 第二个会话）：要 tile 的缩放下，可见的蒙版 tile 现在不是当前的内容、而一时又不会补上——
  /// 拖动中改到了蒙版（[_runMaskBase] 按键核对），或者这一笔蒙版那一侧的会话按整图（[_beginLiveSlot]）。这期间画面上的
  /// 蒙版提示只有整图那一张（每个像素只由一张图画），蒙版 tile 都放掉；一批可见的蒙版 tile 整批到齐（当前的内容；不在拖动、
  /// 涂抹、晋升）时换上，在同一次状态更新里退出（[_runMaskTiles]、[_fillFromCache]）。之前不会闪回拖动 / 落笔之前的旧 tile
  bool _maskWhole = false;

  /// 测试：蒙版提示现在只按整图显示
  @visibleForTesting
  bool get debugMaskWhole => _maskWhole;

  /// 整图的那一张：图、内容键（null：没有晋升出东西的那一笔在画面上的最后一帧，只留着显示）、哪个局部调整的、哪份
  /// 文档的（晋升出来的为 null：它的键是提交后的文档的，下一次照常核对一遍，命中缓存）、是不是拖动中按 `transient` 画的
  /// （拖动中每一步都画一张，按 transient 存进缓存：最先淘汰；松手后按正式的请求再画一次）
  ({ui.Image image, int? key, NodeId local, EditDocument? doc, bool transient})? _maskBase;
  bool _maskBaseRendering = false;
  bool _maskBasePending = false;

  /// 正在画的那一次整图蒙版提示结束时完成。只在它排在整图预览那一档或更高时有：排在最低一档的那一次要等别的档
  /// 都空了才动，拿着票的任务等它的话两边互相等
  Completer<void>? _maskBaseDone;

  /// 整图从涂抹那一边换进来的次数（[_adoptPromotion]：晋升出来的，没晋升出东西的那一笔留着的最后一帧）。它们比正在画的
  /// 那一次新：那一次的文档是开始时读的，涂抹中不起新的（选中后马上落笔时，选中时排上的那一次停在检查点上，晋升完才接着
  /// 画完）。开始之后换过的话，画出来的不上屏（不然松手之后蒙版提示闪回落笔之前的样子一次），按最新的文档再来一次
  int _maskBaseAdopted = 0;
  final _maskBaseLater = Debouncer();

  /// 测试：整图的蒙版提示是按哪份文档画的（晋升出来的、留着的最后一帧为 null）
  @visibleForTesting
  EditDocument? get debugMaskBaseDoc => _maskBase?.doc;

  /// 蒙版提示的 tile 那个任务（[_runMaskTiles]）在画；画的期间又有人叫过（叫的人里有没有要它紧跟着效果换的）
  bool _maskTilesRendering = false;
  bool _maskTilesPending = false;
  bool _maskTilesPendingUrgent = false;

  /// 在画的那一次还在等轮到它（`background` 档）：这时来了要紧跟着换的，叫它别等了、让给后来的那一次
  Completer<void>? _maskTilesHurry;

  /// 蒙版 tile 从涂抹那一边换进来的次数（[_adoptPromotion]）。它们比在这之前开始的那一次（[_runMaskTiles]）新：那一次的
  /// 文档是开始时读的，涂抹中它停着，晋升完才接着画——画出来的不是现在的文档的就不换上（不然松手之后蒙版提示在这一笔
  /// 碰到的 tile 上闪回落笔之前的样子一次），按最新的文档再来一次
  int _maskTilesAdopted = 0;

  /// 整图的蒙版提示被 tile 盖住、推迟到点了才画：已经排上了（[debugIdle] 把它算作还没完）
  bool _maskBaseScheduled = false;

  /// 要画的局部调整变了、源图换了就加一：在画的那一张出来时不要了
  int _maskGen = 0;

  /// 上一次按哪个局部调整画的（[_maskRenderLocal] 变了才重画）
  NodeId? _maskRenderedFor;

  /// 现在显示哪个局部调整的蒙版提示：涂抹中是这一笔的（关着、效果是中性时临时显示），否则是 overlay 报的
  NodeId? get _maskShown => _strokeIntent?.mask?.local ?? _maskWant;

  /// 要画哪个局部调整的蒙版提示（不一定显示，见上面的说明）
  NodeId? get _maskRenderLocal => _maskWant ?? _armIntent?.mask?.local;

  /// 整图蒙版提示的输出 LOD：长边不超过 1024 px，与 7d 之前 overlay 画的那一张相同（适应窗口时看到的不变）。
  /// 按基层的 LOD 画会更清楚，但涂抹中整图的目标每帧要拼一整张：手机适应窗口时基层 1.6 MP，蒙版那一侧每帧多 1 MP
  /// 上下，而蒙版提示开着的 p90 已经在 50 ms 线上（7d 开头量的 a，`03-architecture.md` §3.5.35）
  static int maskBaseLodFor(EditDocument doc) => wholeImageLod(doc, DocPurpose.maskView, 1024);

  static final _maskMemo = Expando<Map<NodeId, bool>>('maskHint');

  /// [doc] 里 [local] 有没有可显示的蒙版（不存在、占位、组件全关的没有）：渲染图里的同一个判断，按文档记住
  static bool _hasMask(EditDocument doc, NodeId local) => (_maskMemo[doc] ??= {})[local] ??=
      DocGraphBuilder.build(doc, maskLocal: local).maskEnd.containsKey(local);

  /// 蒙版提示显示 [local] 的（局部调整的 overlay 在它变了的时候报；null = 不显示）。[owner]：谁报的（[hideMask]）
  void showMask(NodeId? local, {Object? owner}) {
    if (_disposed) return;
    _maskOwner = local == null ? null : owner;
    if (local == _maskWant) return;
    _maskWant = local;
    _maskChanged();
  }

  /// [owner] 的 overlay 卸载了：它报的蒙版提示不再显示。这期间已经有另一个 overlay 报过时什么都不做（新的先建、旧的
  /// 后卸载）
  void hideMask(Object owner) {
    if (_disposed || !identical(_maskOwner, owner)) return;
    showMask(null);
  }

  /// 测试：蒙版提示的 tile 现在的内容键
  @visibleForTesting
  Map<TileId, int> get debugMaskKeys => Map.unmodifiable(_maskKeys);

  /// 性能脚本：画面上的 tile 和基层在缓存里的键（[CacheKind.finalTile]）
  @visibleForTesting
  ({Map<TileId, int> tiles, int? base}) get debugShownKeys => (tiles: Map.unmodifiable(_keys), base: _baseKey);

  /// 显示的 / 要画的蒙版提示可能变了：状态跟着换，要画的变了就按它画（不是它的 tile、整图放掉）
  void _maskChanged() {
    final local = _maskRenderLocal;
    if (local != _maskRenderedFor) {
      _maskRenderedFor = local;
      _maskGen++;
      // 换了局部调整：上一个的「只按整图」不作数（新的那一个的 tile 本来就是整批到齐才换上）。涂抹中不动：这一笔
      // 显示的是它自己的
      if (_strokeIntent == null) _maskWhole = false;
      if (_maskTilesFor != local && _maskTilesFor != _maskShown) _dropMaskTiles(notify: false);
      final b = _maskBase;
      if (b != null && b.local != local && b.local != _maskShown) {
        _maskBase = null;
        _disposeLater(b.image);
      }
      _runMaskBase();
      if (local != null && _fineNow()) {
        _fillFromCache();
        _runMaskTiles();
      }
    }
    _set();
  }

  /// 蒙版提示切到只按整图显示（[_maskWhole]）：画面上的蒙版 tile 放掉。整图要是当前的：按现在的文档核对一遍。
  /// [keepTiles]：蒙版 tile 先留着显示（[_maskTilesHeld]）
  void _enterMaskWhole({bool keepTiles = false}) {
    if (_maskWhole) return;
    _maskWhole = true;
    _selEvent('maskWhole');
    if (keepTiles && _maskTiles.isNotEmpty) {
      _maskTilesHeld = true;
    } else {
      _dropMaskTiles(notify: false);
    }
    _set();
    _runMaskBase();
  }

  /// 这一笔蒙版那一侧的会话按整图（[_maskWholeIfWholeSlot]），它的第一张整图还没有出来：落笔前画面上的蒙版 tile 先留着
  /// ——整图那一张被它们盖着的时候是推迟画的，可能还停在几笔之前，落笔那一刻换成它的话提示会少掉最近几笔。会话的整图
  /// 换上（[_showLive]）、晋升出来的整图换上（[_adoptPromotion]）的同一次状态更新里放掉；这一笔一张整图都没有出过就结束
  /// 的（放弃、松手时还是笔迹）不放，画面照落笔前的样子（[_endMaskHold]）
  bool _maskTilesHeld = false;

  /// 留着的蒙版 tile（[_maskTilesHeld]）让位给刚换上的整图
  void _dropHeldMaskTiles() {
    if (_maskWhole && _maskTilesHeld) _dropMaskTiles(notify: false);
    _maskTilesHeld = false;
  }

  /// 这一笔结束了，会话的整图一张都没有换上过：留着的蒙版 tile 照旧显示，不再算只按整图显示
  void _endMaskHold() {
    if (_maskWhole && _maskTilesHeld) _maskWhole = false;
    _maskTilesHeld = false;
  }

  /// 画面上的蒙版提示 tile 都放掉
  void _dropMaskTiles({bool notify = true}) {
    _maskTilesHeld = false;
    if (_maskTiles.isEmpty && _maskKeys.isEmpty) return;
    _disposeTiles(_maskTiles.values);
    _maskTiles = const {};
    _maskKeys.clear();
    _maskTilesFor = null;
    _maskTilesDoc = null;
    if (notify) _set();
  }

  /// 把 [images]（局部调整 [local] 的蒙版提示 tile）换到画面上。[visible]：给了的话，换上之后可见的都是这一批的
  /// （[keys]）时，别的层的放掉——在同一次状态更新里，画面上不会有一帧细的旧 tile 盖在粗的新 tile 上
  void _showMaskTiles(NodeId local, Map<TileId, ui.Image> images, Map<TileId, int> keys, {List<TileId>? visible}) {
    if (_maskTilesFor != local) _dropMaskTiles(notify: false);
    var tiles = Map<TileId, ui.Image>.from(_maskTiles);
    for (final e in images.entries) {
      final old = tiles[e.key];
      tiles[e.key] = e.value;
      _maskKeys[e.key] = keys[e.key]!;
      if (old != null) _disposeLater(old);
    }
    if (visible != null &&
        visible.isNotEmpty &&
        visible.every((v) => tiles.containsKey(v) && _maskKeys[v] == keys[v])) {
      final lod = visible.first.lod;
      tiles = {
        for (final e in tiles.entries)
          if (e.key.lod == lod) e.key: e.value,
      };
      for (final e in _maskTiles.entries) {
        if (e.key.lod != lod) {
          _maskKeys.remove(e.key);
          _disposeLater(e.value);
        }
      }
    }
    _maskTiles = tiles;
    _maskTilesFor = local;
    _set();
  }

  /// 可见的蒙版提示 tile 都是 [local] 在 [doc] 里的内容（[keys]）时：记下 [doc]，别的（别的层、视口外的）放掉。
  /// [arm]：接着备蒙版那一侧的会话
  void _settleMaskOn(
    EditDocument doc,
    NodeId local,
    List<TileId> visible,
    Map<TileId, int> keys, {
    bool arm = true,
  }) {
    if (_maskTilesFor != local) return;
    if (!visible.every((v) => _maskTiles.containsKey(v) && _maskKeys[v] == keys[v])) return;
    _maskTilesDoc = doc;
    final keep = visible.toSet();
    final tiles = <TileId, ui.Image>{};
    for (final e in _maskTiles.entries) {
      if (keep.contains(e.key)) {
        tiles[e.key] = e.value;
      } else {
        _maskKeys.remove(e.key);
        _disposeLater(e.value);
      }
    }
    if (tiles.length != _maskTiles.length) {
      _maskTiles = tiles;
      _set();
    }
    // 蒙版那一侧的会话要拿它们当底：现在可以备了
    if (arm) _armLive();
  }

  /// [t] 的可见区域被 [local] 的蒙版提示 tile 盖满，而且都是当前内容
  bool _maskCurrent(_Target t, NodeId local) =>
      _maskTilesFor == local &&
      identical(_maskTilesDoc, t.doc) &&
      t.visible.isNotEmpty &&
      t.visible.every((v) => _maskTiles.containsKey(v) && _maskKeys.containsKey(v));

  /// 整图的蒙版提示被 tile 完全盖住（看不见）。只按整图显示的时候（[_maskWhole]）它就是画面上的蒙版提示
  bool _maskHidden() {
    final t = _fineNow() ? _target() : null;
    final local = _maskRenderLocal;
    return !_maskWhole &&
        t != null &&
        local != null &&
        _maskTilesFor == local &&
        t.visible.isNotEmpty &&
        t.visible.every(_maskTiles.containsKey);
  }

  /// 整图的蒙版提示要按哪份文档画。拖动中改到了这个局部调整的蒙版（组件、不透明度、反转）时是最新的那一份，不等
  /// [debouncedDocumentProvider] 的节流：提示要跟上手柄。蒙版没变（拖曝光……）时跟着节流走，不用每来一个事件核对一次
  /// 键；几何变了时也是，不然提示与画面对不上
  EditDocument? get _maskBaseWants {
    final shown = ref.read(debouncedDocumentProvider);
    final id = _maskRenderLocal;
    final latest = ref.read(renderDocumentProvider);
    if (id == null || latest == null || identical(latest, shown) || latest.chain != shown?.chain) return shown;
    final a = latest.localById(id), b = shown?.localById(id);
    if (a == null || b == null) return shown;
    final same = a.amount == b.amount && a.invert == b.invert && listEquals(a.components, b.components);
    return same ? shown : latest;
  }

  /// 整图的蒙版提示（[_maskRenderLocal] 的）按现在的文档（[_maskBaseWants]）画一张。只有一个在画；画的期间又变了，画完
  /// 按最新的再来一次。被 tile 完全盖住时推迟（[late]：推迟到点了）。
  ///
  /// **拖动中**（7d 第二个会话）：放大着、蒙版提示按 tile 显示时，先核对可见的蒙版 tile 的键是不是这份文档的（`tileKeys`，
  /// 不渲染；手机上 2–4 ms）——是（拖的是曝光之类，蒙版没变）就照旧显示 tile、整图照旧推迟；不是（拖手柄、拖蒙版的不透明度，
  /// 或者可见的 tile 还不全）就切到只按整图显示（[_enterMaskWhole]）。只按整图显示时整图有自己的节奏：每次文档变了就按最新的
  /// 画（单飞），**与可见的 tile 同一档**（不排在效果那一批后面、不在它的检查点上等），按拖动中的请求画（`transient`：拖动中
  /// 每一步一张，在缓存里最先淘汰；松手之后按正式的请求再画一次）。一张是 1 个 pass 上下（渐变；画笔组件多一个覆盖率的
  /// `warp`），手机 10–30 ms：放在效果那一批的开头的话它跟着批的节奏（每一批 70–170 ms）
  Future<void> _runMaskBase({bool late = false}) async {
    // 与基层一样：主预览不在画面上时不画（显示它的 `MaskHintLayer` 在主预览里）。涂抹中、晋升中不画：这一笔的蒙版提示是
    // 会话出的（按整图时是它的那一张），这一档在实时那一档下面，起了也是停在检查点上等到松手；松手之后再来
    if (_disposed || _promoting != null || _baseUsers == 0 || _strokeIntent != null) return;
    if (_maskBaseRendering) {
      _maskBasePending = true;
      return;
    }
    final local = _maskRenderLocal;
    final doc = _maskBaseWants;
    final shaders = ref.read(shaderRegistryProvider).value;
    final src = ref.read(previewSourceProvider);
    if (local == null || doc == null || shaders == null || src == null) return;
    final cur = _maskBase;
    if (!_hasMask(doc, local)) {
      // 没有可显示的蒙版（占位、组件全关）：不留旧的形状
      if (cur != null && cur.local == local) {
        _maskBase = null;
        _disposeLater(cur.image);
        _set();
      }
      if (_maskTilesFor == local) _dropMaskTiles();
      return;
    }
    final dragging = ref.read(isUserDraggingSliderProvider);
    // 已经是这份文档的。拖动中画的那一张（transient）松手之后按正式的请求再画一次
    if (cur != null && cur.local == local && identical(cur.doc, doc) && cur.key != null && (dragging || !cur.transient)) {
      return;
    }
    _maskBaseRendering = true;
    _maskBasePending = false;
    Completer<void>? done;
    final gen = _maskGen;
    final adopted = _maskBaseAdopted;
    RenderTicket? ticket;
    try {
      if (dragging && !_maskWhole) {
        final t = _fineNow() ? _target(coarse: false) : null;
        if (t != null) {
          final shown =
              _maskTilesFor == local &&
              t.visible.isNotEmpty &&
              t.visible.every((v) => _maskTiles.containsKey(v) && _maskKeys.containsKey(v));
          var same = false;
          if (shown) {
            final viewGen = _viewGen;
            final keys = await _executorFor(shaders).tileKeys(
              DocRenderRequest(
                document: doc,
                purpose: DocPurpose.maskView,
                maskLocal: local,
                source: CanonicalSource(t.src, doc.source),
                outputLod: t.lod,
              ),
              t.visible,
            );
            if (_disposed || gen != _maskGen) return;
            same = _maskTilesFor == local && t.visible.every((v) => _maskKeys[v] == keys[v]);
            // 拖的不是蒙版：画面上的 tile 就是这份文档的内容。核对的只是看得见的那些：视口外留着的放掉，核对期间视口
            // 变了的不记
            if (same && viewGen == _viewGen) _settleMaskOn(doc, local, t.visible, keys, arm: false);
          }
          if (!same && ref.read(isUserDraggingSliderProvider)) _enterMaskWhole();
        }
      }
      final hidden = !_maskWhole && cur != null && cur.local == local && _maskHidden();
      if (hidden && !late) {
        _maskBaseScheduled = true;
        _maskBaseLater.run(kHiddenBaseDelay, () {
          _maskBaseScheduled = false;
          _runMaskBase(late: true);
        });
        return;
      }
      _maskBaseLater.cancel();
      _maskBaseScheduled = false;
      // 拖动中只按整图显示：它是这时唯一的蒙版提示
      final lane = dragging && _maskWhole ? RenderLane.visible : (hidden ? RenderLane.prefetch : RenderLane.preview);
      if (lane.index >= RenderLane.preview.index) done = _maskBaseDone = Completer<void>();
      ticket = _scheduler.begin(lane);
      await ticket.turn();
      if (_disposed || gen != _maskGen) return;
      if (debugRecordSelEvents) _selEvent('mb0 hidden=${hidden ? 1 : 0} drag=${dragging ? 1 : 0}');
      final r = await _executorFor(shaders).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.maskView,
          maskLocal: local,
          source: CanonicalSource(src, doc.source),
          outputLod: maskBaseLodFor(doc),
          transient: dragging,
          pause: ticket.pause,
        ),
      );
      // 画的期间晋升换过整图（[_maskBaseAdopted]）：画面上的比这一次新，这一次的不要（下面按最新的文档再来）
      if (_disposed || gen != _maskGen || adopted != _maskBaseAdopted) {
        r.dispose();
        return;
      }
      final old = _maskBase;
      _maskBase = (image: r.image, key: r.contentKey, local: local, doc: doc, transient: dragging);
      if (old != null) _disposeLater(old.image);
      _set();
      _selEvent('mb1');
      // 蒙版那一侧的会话按整图时拿它当底（适应窗口；放大着、可见的蒙版 tile 不是当前的）
      if (!dragging) _armLive();
    } on DocRenderCancelled {
      // 作废了
    } catch (e) {
      debugPrint('[ViewportRender] mask hint failed: $e');
    } finally {
      ticket?.end();
      _maskBaseRendering = false;
      if (done != null) {
        if (identical(_maskBaseDone, done)) _maskBaseDone = null;
        done.complete();
      }
      if (!_disposed &&
          (_maskBasePending ||
              gen != _maskGen ||
              adopted != _maskBaseAdopted ||
              !identical(_maskBaseWants, doc))) {
        _maskBasePending = false;
        _runMaskBase();
      }
    }
  }

  /// 可见的蒙版提示 tile（[_maskRenderLocal] 的，静止时要显示的那一层）按现在的文档画（7d 第二个会话：**跟在效果的那一批
  /// 后面、单独一个任务，`background` 档**——整图预览、会话的备料、选中的覆盖率先走；原来与效果同一批、先画，放大到 1:1
  /// 时效果的 tile 要等它画完）。换上的规矩与效果的 tile 一样：要替换画面上过时的（或者换层、换局部调整）就整批到齐再换，
  /// 只是填空位时来一个换一个；只按整图显示的时候（[_maskWhole]）只在整批到齐、是当前的内容、不在拖动 / 涂抹 / 晋升时换上，
  /// 在同一次状态更新里退出。
  ///
  /// 只有一个在画；画的期间文档变了不作废（画完的照样换上：比画面上的新，连着撤销时蒙版提示也跟着走），画完按最新的
  /// 再来一次；视口变了在画完一个之后让位（画好的在缓存里）。拖动中不画（蒙版没变时 tile 照旧，改到了时显示整图，
  /// [_runMaskBase]）；涂抹中、上一笔在晋升时不画（这一笔的蒙版提示是会话出的；这一档在实时那一档下面，起了也是停在
  /// 检查点上等到松手。晋升出来的换进来，之后再来）
  ///
  /// [afterStale]：效果的那一批刚把画面上过时的 tile 换掉（撤销、重做、别的不在拖动中的修改）。这时画面上的蒙版 tile
  /// 也是这个局部调整的、盖着整图，它们多半同样过时：这一次**不排队**——等显示效果的那一帧走了就开始，不等会话的
  /// 重开、选中的覆盖率和它们留下的宽限（那样蒙版提示比效果晚一两百毫秒才跟上），也不在检查点上给它们让路（要换的只是
  /// 那一步改到的几个 tile，多半命中缓存）；落笔之后照常让路。档位照旧：别的任务都不用等它
  Future<void> _runMaskTiles({bool afterStale = false}) async {
    if (_disposed || _promoting != null || _strokeIntent != null) return;
    if (_maskTilesRendering) {
      _maskTilesPending = true;
      if (afterStale) {
        _maskTilesPendingUrgent = true;
        final hurry = _maskTilesHurry;
        if (hurry != null && !hurry.isCompleted) hurry.complete();
      }
      return;
    }
    final local = _maskRenderLocal;
    final shaders = ref.read(shaderRegistryProvider).value;
    if (local == null || shaders == null || ref.read(isUserDraggingSliderProvider)) return;
    final t = _target(coarse: false);
    if (t == null) return;
    if (!_hasMask(t.doc, local)) {
      // 没有可显示的蒙版了（组件全关……）：不留旧的形状
      if (_maskTilesFor == local) _dropMaskTiles();
      return;
    }
    // 都是当前的：没有要画的
    if (!_maskWhole && _maskCurrent(t, local)) return;
    _maskTilesRendering = true;
    _maskTilesPending = false;
    _maskTilesPendingUrgent = false;
    final viewGen = _viewGen, docGen = _docGen, gen = _maskGen, adopted = _maskTilesAdopted;
    final urgent =
        afterStale &&
        !_maskWhole &&
        _maskTilesFor == local &&
        t.visible.isNotEmpty &&
        t.visible.every(_maskTiles.containsKey);
    final ticket = _scheduler.begin(RenderLane.background);
    Future<void>? pause() => urgent && _strokeIntent == null && _promoting == null ? null : ticket.pause();
    final stats = TileBatchStats();
    final fresh = <TileId, ui.Image>{};
    final keys = <TileId, int>{};
    bool replaces() =>
        _maskWhole ||
        _maskTilesFor != local ||
        t.visible.any((v) => _maskTiles.containsKey(v) && _maskKeys[v] != keys[v]);
    bool? atomic;
    // 这一次画出来的不能再上屏了：视口变了、换了局部调整 / 源图；或者文档变了、画面上的又是这期间晋升换进来的
    // （[_maskTilesAdopted]：比这一次的新）
    bool gone() =>
        _disposed ||
        viewGen != _viewGen ||
        gen != _maskGen ||
        local != _maskRenderLocal ||
        (docGen != _docGen && adopted != _maskTilesAdopted);
    try {
      if (urgent) {
        // 显示效果那一批的那一帧先走（这一次开头的准备和头几个 pass 不挡在它前面）
        await Future.any([SchedulerBinding.instance.endOfFrame, Future<void>.delayed(_kTraceFrameWait)]);
      } else {
        final hurry = _maskTilesHurry = Completer<void>();
        await Future.any([ticket.turn(), hurry.future]);
        _maskTilesHurry = null;
        // 等的时候来了要紧跟着换的：让给它（下面 finally 里按那一档重来）
        if (hurry.isCompleted) return;
      }
      if (gone()) return;
      if (debugRecordSelEvents) _selEvent('vm lod=${t.lod} whole=${_maskWhole ? 1 : 0} urgent=${urgent ? 1 : 0}');
      await _executorFor(shaders).renderTiles(
        DocRenderRequest(
          document: t.doc,
          purpose: DocPurpose.maskView,
          maskLocal: local,
          source: CanonicalSource(t.src, t.doc.source),
          outputLod: t.lod,
          isCancelled: () =>
              _disposed || gen != _maskGen || local != _maskRenderLocal || (viewGen != _viewGen && stats.rendered > 0),
          pause: pause,
        ),
        t.visible,
        (id, image) {
          atomic ??= replaces();
          if (atomic!) {
            fresh[id] = image;
          } else if (gone()) {
            image.dispose();
          } else {
            _showMaskTiles(local, {id: image}, keys, visible: t.visible);
          }
        },
        want: (id, key) {
          keys[id] = key;
          return _maskWhole || _maskTilesFor != local || _maskKeys[id] != key || !_maskTiles.containsKey(id);
        },
        together: () => atomic ??= replaces(),
        stats: stats,
      );
      if (debugRecordSelEvents) _selEvent('vme r=${stats.rendered} h=${stats.hits}');
      if (gone()) {
        _disposeTiles(fresh.values);
        return;
      }
      final current = docGen == _docGen;
      if (_maskWhole) {
        final ok =
            current &&
            !ref.read(isUserDraggingSliderProvider) &&
            _strokeIntent == null &&
            _promoting == null &&
            t.visible.every(fresh.containsKey);
        if (!ok) {
          _disposeTiles(fresh.values);
          return;
        }
        // 整批到齐：换上，同一次状态更新里退出只按整图显示
        _maskWhole = false;
        _selEvent('maskTiles');
      }
      if (fresh.isNotEmpty) _showMaskTiles(local, fresh, keys, visible: t.visible);
      if (current) _settleMaskOn(t.doc, local, t.visible, keys);
    } on DocRenderCancelled {
      _disposeTiles(fresh.values);
    } catch (e) {
      _disposeTiles(fresh.values);
      debugPrint('[ViewportRender] mask hint tiles failed: $e');
    } finally {
      _maskTilesHurry = null;
      ticket.end();
      _maskTilesRendering = false;
      if (!_disposed && (_maskTilesPending || docGen != _docGen || viewGen != _viewGen)) {
        final again = _maskTilesPendingUrgent;
        _maskTilesPending = false;
        _maskTilesPendingUrgent = false;
        _runMaskTiles(afterStale: again);
      }
    }
  }


  // ── 实时会话：涂抹中的画面（阶段 7b）──
  //
  // overlay 把「画笔工具现在指着哪里」报上来（[liveArm]），这里趁空闲把会话备好（`DocRenderExecutor.beginLive`：
  // 渲染图、键、各个目标的检查点、已提交的覆盖率）；落笔（[liveStart]）时备好的还对得上就直接用，否则现在备。
  // 涂抹中 overlay 每来一个点报一次（[liveUpdate]），这里**每帧只算一次**——在那一帧开始的时候（transient 回调；备好的
  // 一笔的第一个点当场就算），用到那一刻为止的全部点：会话的 pass 不等提交，结果当场写进状态，这一帧构建时就带着它；栅格线程把这些 pass
  // 排在这一帧前面做完。松手（[liveCommit]）时会话把最后的图按提交后的文档的键放进缓存（晋升），这里把它们换进
  // 画面：tile 连同键换进 `state.tiles`；基层、蒙版提示的那一张留着显示（[_keptBase] / [_keptMask]），到正常的
  // 渲染把它们换掉。之后提交后的文档的那一批全部命中，画面不动。
  //
  // 目标：当前缩放要 tile 时是视口里看得见的 tile（那一层），否则是整层的基层。交给会话的图都带着内容键，由它核对
  // 是不是落笔前的文档的内容。涂抹中文档变了、视口变了：按新的文档 / 目标另开一个会话，把到目前为止的整笔补上。

  /// 画笔工具现在指着哪里（overlay 报的，[_armOwner] 是报的那个 overlay）；涂抹中的那一笔的（落笔到抬笔之间
  /// 不为 null）
  LiveBrushIntent? _armIntent;
  Object? _armOwner;
  LiveBrushIntent? _strokeIntent;

  /// 备好的 / 正在用的会话（效果的一个，蒙版提示的一个）
  _LiveGroup? _liveGroup;

  /// 这一帧要算的那一笔（最新的）；最近一次交上来的那一笔（另开会话时补上）
  Stroke? _liveStroke;
  Stroke? _lastLiveStroke;
  bool _liveFrameQueued = false;
  bool _liveBusy = false;

  /// 落笔时直接算的那一次结果（[liveUpdate]）换上了，还没有哪一帧画过它
  bool _firstWaiting = false;

  /// 这一笔现在显示的笔迹（真实结果出不来的帧，7b 第四段）；松手时还没有真实结果的笔的笔迹，留到画面上的文档
  /// 包含那一笔（`seen`：文档里已经有过它——之后文档里又没有了就是撤销了）
  LiveTrace? _liveTrace;

  /// overlay 交上来的这一笔在显示坐标里的样子（[liveUpdate]），画笔迹用
  LiveTrace? _liveDisplay;

  /// 这一笔已经换成了真实结果：之后不再显示整笔的笔迹，只有接在结果后面的那一段（[_tailSlot]）。会话重开时清掉
  /// （[_restartLive]）
  bool _strokeReal = false;

  /// [_liveFrame] 上一次判定这一笔的真实结果还出不来（显示了笔迹）：之后每帧由 [_queueTrace] 更新笔迹，直到换成真实结果
  bool _tracePending = false;

  /// [_liveFrame] 为这一笔（这一个会话）判定过备没备好
  bool _liveDecided = false;

  /// 落笔时会话没有备好（[_armedReady]；会话重开之后也是）：真实结果的第一帧算出来之前先显示笔迹，即使会话这一帧
  /// 就能出真实结果（7b 第五段：连着画时上一笔的覆盖率还在存回去、备料还在 GPU 上，那第一帧真实结果要 40–66 ms，
  /// 笔迹 20–30 ms）。备好的笔照旧直接出真实结果
  bool _traceFirst = false;
  bool _traceQueued = false;

  /// 涂抹中的这一笔结果不逐帧（修复，[LiveBrushIntent.lags]）
  bool get _lagging => _strokeIntent?.lags ?? false;

  /// 出过真实结果之后，笔迹接在哪个会话的结果后面画（从它的 `shownPoints` 画起）；null = 没有笔迹。
  ///
  /// 只认一个会话：有蒙版提示的会话就是它，没有才是效果的——笔迹和蒙版提示是同一种红色，接在提示后面画出来和提示到了
  /// 一个样子，不叠两层也不缺一段。它在等下一块（[_LiveSlot.waiting]）时才有，另一个在等不出笔迹；结果不逐帧的一笔
  /// 一直有。只看点数不行：平常的结果晚到一帧，笔迹就会闪一下
  _LiveSlot? get _tailSlot {
    final g = _liveGroup;
    if (g == null || !_strokeReal) return null;
    final m = g.mask;
    final slot = m != null && m.ready != null ? m : g.effect;
    return _lagging || slot.waiting != null ? slot : null;
  }

  /// 结果不逐帧的一笔松手之后、晋升出来之前留在画面上的笔迹（按那一笔的会话记）：`shown` 是松手时画面上的那一段
  /// （结果之后新加的；还没有结果时是整笔），`whole` 是整笔——晋升没有交出东西时换成它，留到画面上的文档包含这一笔
  final _promoTraces = Map<_LiveGroup, ({LiveTrace shown, LiveTrace whole})>.identity();

  /// 这一刻要画的这一笔的笔迹：没出过真实结果时是整笔；出过之后只是 [_tailSlot] 的结果之后新加的那一段（从结果的
  /// 最后一个点画起——整笔都画会把结果盖住）。不用画、结果已经追上最后一个点、还没有显示坐标的点时为 null
  LiveTrace? _traceNow() {
    final d = _liveDisplay;
    if (d == null || !_strokeReal) return d;
    final slot = _tailSlot;
    if (slot == null || slot.shownPoints >= d.points.length) return null;
    return d.startingAt(math.max(0, slot.shownPoints - 1));
  }

  /// 接在真实结果后面的那一段笔迹按最新的点更新（[_traceNow]）；没有变就什么都不做
  void _updateTail() {
    final tail = _traceNow();
    if (_sameTrace(_liveTrace, tail)) return;
    _liveTrace = tail;
    if (tail != null) {
      _lagging ? debugTraceFrames++ : debugTailFrames++;
      _feedbackReaches(tail.points.length);
    }
    _set();
  }

  void _feedbackReaches(int points) => debugFeedbackShownPoints = math.max(debugFeedbackShownPoints, points);

  static bool _sameTrace(LiveTrace? a, LiveTrace? b) =>
      identical(a, b) || (a != null && b != null && identical(a.points, b.points) && a.from == b.from);

  /// 备料做完之后没有新的点、自己补帧（[_liveFrame]）连着补了几次；来了新的点归零
  int _idleReplays = 0;
  static const _kMaxIdleReplays = 8;
  final _keptTraces = <_KeptTrace>[];

  /// 测试：晋升开始之前先等它（让下一笔落在「上一笔还在晋升」的那一段里）
  @visibleForTesting
  static Future<void> Function()? debugBeforePromote;

  /// 性能脚本：出了几帧笔迹；其中不含接在真实结果后面、等下一块时的那一段，它另记在 [debugTailFrames]
  int debugTraceFrames = 0;
  int debugTailFrames = 0;

  /// 性能脚本：画面上（两个会话的结果、笔迹，取最多的）已经包含这一笔的前几个点。一笔之内只往前走
  int debugFeedbackShownPoints = 0;

  /// 松手之后的晋升还没有完：这期间不排提交后的文档的渲染（等缓存里放好了再排，才会命中），下一笔也等它。
  /// [_promotingGroup]：正在晋升的那一笔的会话（换图、销毁时作废）
  Future<void>? _promoting;
  _LiveGroup? _promotingGroup;

  /// 晋升完了、提交后的覆盖率还在存回去的那些笔的会话（换图、销毁时作废）
  final _storingGroups = <_LiveGroup>{};

  /// 涂抹中的这一笔在调度器里占着的实时那一档（[RenderLane.live]）。落笔时登记，松手时交给晋升（留到晋升完），
  /// 放弃、换图时结束；**一笔按着不动超过 [liveIdleYield] 时先让出**（[_liveIdleCheck]），来了新的点再登记
  RenderTicket? _liveTicket;

  /// 一笔进行中、这么久没有新的点：让出实时那一档，下一个点来时重新登记；会话、画面上的东西都留着。
  ///
  /// 这一档只靠抬起 / 取消 / 卸载 / 换图结束，而指针可以一直不抬起也不取消：Windows 上按着鼠标时窗口失去焦点
  /// （Alt+Tab、别的程序弹窗）、在别处松开，光标又还停在我们的窗口上时，引擎什么事件都不补（3.44.1 的嵌入层只在
  /// `WM_MOUSELEAVE` 时补取消）。这一档占着的时候整图预览、直方图、缩略图、覆盖率的备料都停在检查点上，不让的话
  /// 它们停到用户回来再点一下为止。3 秒：正常画的时候笔按着不动这么久很少见；让出之后再动笔，最坏是下面那几档
  /// 已经交给 GPU 的活挡住这一笔的一两帧，所以不能更短。
  ///
  /// 可以改是给测试用的：逐帧拿冷渲染核对画面的用例里，两个点之间隔的真实时间由那些冷渲染定，会超过 3 秒
  static Duration liveIdleYield = const Duration(seconds: 3);

  /// 这一笔最近一次来点（或者落笔）的时刻（单调时钟）；到点核对的定时器（占着那一档时才有）
  Duration _lastLivePoint = Duration.zero;
  Timer? _liveIdleTimer;

  /// 正在备会话 / 正在晋升的个数（[debugIdle]）
  int _liveWork = 0;
  final _liveRetarget = Debouncer();

  /// 基层（`state.base`）的内容键：实时会话拿它核对这一张是不是落笔前的文档的内容（拖滑块途中的那一帧、像素还
  /// 没有到时的那一帧、换源图之前的那一帧，文档相同而像素不同）
  int? _baseKey;

  /// 测试 / 性能脚本：实时会话出了几帧；其中几帧的结果没有赶上发起它的那一帧（在那一帧构建之后才到，晚一帧上屏）；
  /// 画面上现在的实时结果里这一笔有几个点（落笔时归零；这一笔不影响画面——效果是中性的——时一直是 0）
  int debugLiveFrames = 0;
  int debugLiveLateFrames = 0;
  int debugLiveShownPoints = 0;

  /// 性能脚本（7b 第六段 b）：两个会话各自的 `update` 调了几次、提交了几个 pass、多少像素（`effect` / `mask`；后两项由
  /// 性能脚本的 pass 钩子按 [debugLiveSlotNow] 记）。含拼整图的那一个（[LiveSession.debugAssembles] 另记）
  final debugLiveWork = <String, List<int>>{'effect': [0, 0, 0], 'mask': [0, 0, 0]};

  /// 性能脚本：现在在 `update` 里的是哪个会话（`effect` / `mask`），不在时为 null
  static String? debugLiveSlotNow;

  /// 蒙版提示的会话隔帧更新（7b 第六段 b）：效果的会话出着真实结果时，蒙版提示每两帧更新一次（[_liveFrame]）。
  /// 手机适应窗口、蒙版提示开着时，两个会话每帧都更新的话延迟 p50 34–35 ms（判据 33），蒙版提示关着时 24 ms。
  /// 中途显示的每一张蒙版 ≡ 某个前缀的冷渲染；松手时 `commit` 用整笔补一帧，≡ 提交后的
  static bool maskEveryOtherFrame = true;

  /// 下一次 [_liveFrame] 跳过蒙版提示的会话；上一次跳过了、它还欠着最新的点
  bool _skipMaskNext = false;
  bool _maskOwed = false;

  /// 测试：蒙版提示的会话被隔过去的帧数
  int debugMaskSkips = 0;

  /// 涂抹中的这一笔显示在画面上的图（归这里；换掉时帧之后释放）
  Map<TileId, ui.Image> _liveTiles = const {};
  ui.Image? _liveBaseImg;

  /// 涂抹中蒙版提示的会话交出来的图（[_liveMaskLocal] 的）：有 tile 时按 tile，只有整图时是 [_liveMaskImg]
  Map<TileId, ui.Image> _liveMaskTiles = const {};
  ui.Image? _liveMaskImg;
  NodeId? _liveMaskLocal;

  /// 松手之后留着显示的基层（晋升出来的那一张和它的内容键）：到正常的渲染把基层换成当前文档的为止。下一笔拿它当底。
  /// 蒙版提示晋升出来的不另外留：直接换进视口自己显示的那几张（[_maskTiles] / [_maskBase]，7d）
  ///
  /// `key` 为 null：这一张是没有晋升出东西的那一笔在画面上的最后一帧（[_adoptPromotion]），不是按现在的请求算的，
  /// 只留着显示，下一笔不拿它当底
  ({ui.Image image, int? key, NodeId stroke})? _keptBase;

  /// 测试：现在有一个备好了、还没有用的会话
  @visibleForTesting
  bool get debugLiveArmed => _strokeIntent == null && _liveGroup?.effect.ready != null;

  /// 性能脚本：备好的会话全都备完了（效果的，和有蒙版提示时蒙版的那一个），还没有落笔。「稳定下来的笔」等的就是它。
  /// **成立 ⇒ 这时落笔，第一帧就是真实结果**（[_armedReady]）
  bool get debugLiveReady => _strokeIntent == null && _armedReady();

  /// 备好的会话开好了，而且落笔的第一帧不用等任何东西（`LiveSession.readyToStart`：各个目标的检查点、它们合起来
  /// 要读的那一块已提交覆盖率都在手上；[debugLiveReady] 不看是不是在画）。不成立时落笔先出笔迹（[_traceFirst]）
  bool _armedReady() {
    final g = _liveGroup;
    if (_promoting != null || g == null) return false;
    bool ok(_LiveSlot? s) => s == null || (s.ready != null && s.ready!.readyToStart);
    return ok(g.effect) && (g.mask == null || ok(g.mask));
  }

  /// 性能脚本：最近一次松手时晋升（会话的 commit 到换进画面）用了多少毫秒；null = 还没有过
  double? debugLastPromotionMs;

  /// 性能脚本：提交了的各笔在笔尖周围备已提交覆盖率的块（`LiveSession.debugTipBlocks`）一共几次、每次多少毫秒
  /// （效果的和蒙版提示的会话合在一起）
  int debugTipBlocks = 0;
  final debugTipBlockMs = <double>[];

  /// 测试：选中的局部调整的覆盖率备料开始了几次、作废了几次（[_armSelectedCoverage]），现在有几个没结束
  @visibleForTesting
  int debugSelJobs = 0;
  @visibleForTesting
  int debugSelCancels = 0;
  @visibleForTesting
  int get debugSelBusy => _selBusy;

  /// 性能脚本：覆盖率备料的事件（开始、停过之后接着做、做完、作废）和实时会话那一档结束（松手 / 放弃之后）的时刻
  final debugSelEvents = <(String, Duration)>[];

  /// 记不记 [debugSelEvents]：只有性能脚本打开（产品里每一笔、每一次备料都要走到这里，不该替一份没有人读的时间线
  /// 拼字符串、取时钟）
  static bool debugRecordSelEvents = false;

  void _selEvent(String what) {
    if (!debugRecordSelEvents) return;
    if (debugSelEvents.length >= 512) debugSelEvents.removeRange(0, 256);
    debugSelEvents.add((what, monotonicNow()));
  }

  /// 测试：交上来的点都已经算进画面了（没有等着算的那一笔、没有在算的一帧、没有在等下一块的会话）
  @visibleForTesting
  bool get debugLiveSettled =>
      !_liveBusy && !_liveFrameQueued && _liveStroke == null && !debugLiveWaiting.effect && !debugLiveWaiting.mask;

  /// 测试：两个会话各自在不在等下一块；蒙版提示的会话在画面上的结果里这一笔有几个点
  @visibleForTesting
  ({bool effect, bool mask}) get debugLiveWaiting =>
      (effect: _liveGroup?.effect.waiting != null, mask: _liveGroup?.mask?.waiting != null);
  @visibleForTesting
  int get debugLiveMaskShownPoints => _liveGroup?.mask?.shownPoints ?? 0;

  /// 测试：这个预览区的执行器（数节点执行的次数）
  @visibleForTesting
  DocRenderExecutor? get debugExecutor => _executor;

  /// 测试、性能脚本：正在用的 / 备好的效果会话
  LiveSession? get debugLiveSession => _liveGroup?.effect.ready;

  /// 性能脚本：正在用的 / 备好的蒙版提示的会话
  LiveSession? get debugLiveMaskSession => _liveGroup?.mask?.ready;

  /// 测试：现在看得见的 tile，离画面中心近的在前；用不着 tile 时是空的
  @visibleForTesting
  List<TileId> get debugVisibleTiles => (_fineNow() ? _target(coarse: false)?.visible : null) ?? const [];

  /// [_liveSpec] 上一次为什么没有给出（提前备的时候画面还没稳定下来的是哪一样）
  String? _specMiss;

  /// 性能脚本：这时落笔为什么不算备好（[debugLiveReady] 成立时为 null）：`stroke`（正在画）、`promoting`（上一笔在
  /// 晋升）、`noGroup <原因>`（没有备好的会话，原因是 [_liveSpec] 上一次没给的那一样）、`effect` / `mask` 加 `opening`
  /// （会话还在开）或 `notReady`（开好了，`readyToStart` 不成立）
  String? get debugNotReadyWhy {
    if (_strokeIntent != null) return 'stroke';
    if (_promoting != null) return 'promoting';
    final g = _liveGroup;
    if (g == null) return 'noGroup ${_specMiss ?? '-'}';
    String? of(_LiveSlot? s, String name) {
      if (s == null) return null;
      final r = s.ready;
      if (r == null) return '$name opening';
      return r.readyToStart ? null : '$name notReady';
    }

    return of(g.effect, 'effect') ?? of(g.mask, 'mask');
  }

  /// 画笔工具现在指着哪里（局部调整的 overlay 在它的放法、蒙版提示的那张图变了的时候报；没有画笔工具时报 null）。
  /// 这里趁空闲把实时会话备好。可以反复调用：指的地方没变就什么都不做。[owner]：谁报的（见 [liveDisarm]）
  void liveArm(LiveBrushIntent? intent, {Object? owner}) {
    if (_disposed) return;
    _armIntent = intent;
    _armOwner = intent == null ? null : owner;
    // 指着效果是中性、蒙版提示关着的局部调整：它的蒙版提示要画好（不显示，会话拿它当底）
    if (_maskRenderLocal != _maskRenderedFor) _maskChanged();
    _armLive();
    // 带着蒙版提示时它那一层的覆盖率也要备（同样的一次在进行时不重来）
    _armSelectedCoverage();
  }

  /// [owner] 的画笔工具收起来了（它的 overlay 卸载了）。这期间已经有另一个 overlay 报过（[liveArm]）时什么都
  /// 不做：新的 overlay 先建、旧的后卸载，不能把新的那一个报的冲掉
  void liveDisarm(Object owner) {
    if (_disposed || !identical(_armOwner, owner)) return;
    liveArm(null);
  }

  /// 落笔：这一笔开始了（还没有点）。返回这一笔的放法——备好的会话还对得上时是备它时用的那一个，提交要用它
  /// （放法里新建的东西的 id 才与涂抹中的画面一致）
  BrushStrokePlacement liveStart(LiveBrushIntent intent) {
    if (_disposed) return intent.placement;
    // 开不了会话的一笔（碰到带边缘感知的组件）：从落笔到松手只出笔迹
    final doc = ref.read(debouncedDocumentProvider);
    if (!intent.traceOnly && doc != null && _liveUnsupported(doc, intent)) intent = intent.asTraceOnly();
    if (_strokeIntent != null) liveCancel();
    _liveRetarget.cancel();
    _strokeIntent = intent;
    _liveStroke = null;
    _lastLiveStroke = null;
    _skipMaskNext = false;
    _maskOwed = false;
    debugLiveShownPoints = 0;
    debugFeedbackShownPoints = 0;
    _strokeReal = false;
    _tracePending = false;
    _liveDecided = false;
    _firstWaiting = false;
    _liveDisplay = null;
    _selEvent('lstart');
    _holdLiveLane();
    // 空闲时的覆盖率备料（[_armSelectedCoverage]）不和这一笔抢，但也不取消（7b 第四段，办法 1）：它在整图预览那一档，
    // 实时会话那一档开着的时候停在下一个检查点上（已经画好的那几段留着），松手 / 放弃之后接着
    // 这一笔期间显示它的蒙版提示（关着、效果是中性时临时显示）
    _set();
    final wait = _promoting;
    if (wait != null) {
      // 上一笔还在晋升（它换进画面的图、放进缓存的东西是这一笔的底）：等它完了再开，这期间交上来的点到时一起补。
      // 画面上上一笔的最后一帧留着，到晋升出来的换上（[_clearLiveDisplay]）
      _dropLiveGroup();
      _traceFirst = true;
      wait.then((_) {
        if (_disposed || !identical(_strokeIntent, intent) || _liveGroup != null) return;
        _ensureLiveGroup(intent);
        _replayLive();
      });
      return intent.placement;
    }
    final g = _ensureLiveGroup(intent);
    if (g != null) _strokeIntent = g.intent;
    // 结果不逐帧的一笔：第一次结果要几十到上百毫秒，备好了也先出笔迹
    _traceFirst = !_armedReady() || _lagging;
    return _strokeIntent!.placement;
  }

  /// 这一笔现在是 [stroke]（每来一个点报一次；同一个采样器的视图就行）。这一帧开始时按最新的那一笔算一次
  ///
  /// [display]：同一笔在显示坐标（预览内容的坐标，与 tile、基层同一个）里的点，采样器的视图；[displayWidth]：落笔处
  /// 笔在显示坐标里的直径。真实结果出不来的帧里画面画这条折线（笔迹，7b 第四段）
  void liveUpdate(Stroke stroke, {List<ui.Offset>? display, double? displayWidth}) {
    if (_disposed || _strokeIntent == null) return;
    _holdLiveLane();
    // 只出笔迹的一笔（污点修复）没有会话要更新：不排会话的那一帧，笔迹照常每帧跟上（[_queueTrace]）
    final traceOnly = _strokeIntent!.traceOnly;
    if (!traceOnly) _liveStroke = stroke;
    _lastLiveStroke = stroke;
    _idleReplays = 0;
    if (display != null && displayWidth != null) {
      if (debugRecordSelEvents && _liveDisplay == null) {
        _selEvent('lupd0 g=${_liveGroup == null ? 0 : 1} busy=${_liveBusy ? 1 : 0}');
      }
      _liveDisplay = LiveTrace(
        display,
        displayWidth,
        erase: stroke.mode == StrokeMode.erase,
        color: _strokeIntent?.traceColor,
        scale: LiveTrace.scaleOf(stroke),
      );
      _queueTrace();
    }
    if (traceOnly) return;
    // 落笔时备好的一笔，第一次结果现在就算，不等下一帧开始：算完正好赶上那一帧。之后的点每帧合成一次；正在一帧的中间
    // 时（构建、布局里）不能改状态，也照常排队
    final phase = SchedulerBinding.instance.schedulerPhase;
    final between = phase == SchedulerPhase.idle || phase == SchedulerPhase.postFrameCallbacks;
    if (between && !_traceFirst && !_liveDecided && !_liveBusy && _liveGroup != null) {
      _liveFrame(first: true);
    } else {
      _queueLiveFrame();
    }
  }

  /// 这一笔的笔迹按最新的点更新（每帧一次，帧开始时）。不经过 [_liveFrame]：没有会话（上一笔还在晋升、会话开不了）
  /// 时它不跑，它在等会话开好 / 等一帧真实结果时也不跑，笔迹不能跟着停（7b 第五段：连着画、刚平移完时第一帧笔迹
  /// 晚到 50–190 ms 的原因）。有会话、还不知道备没备好时由 [_liveFrame] 定（它在同一帧里接着跑）
  void _queueTrace() {
    if (_traceQueued || (_strokeReal && _tailSlot == null)) return;
    _traceQueued = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _traceQueued = false;
      if (_disposed || _strokeIntent == null || (_strokeReal && _tailSlot == null)) return;
      final display = _liveDisplay, stroke = _lastLiveStroke;
      if (display == null || stroke == null) return;
      if (_strokeReal) {
        // 已经出过结果（在等下一块，或者结果不逐帧）：结果之后新加的那一段每帧跟上笔尖
        _updateTail();
        return;
      }
      // 有会话：上一帧判定为没备好；或者这一笔还没被判定过、而 [_liveFrame] 还在忙上一笔 / 上一个会话的那一帧（它这一帧
      // 不跑）。还没判定过、它又不忙：交给它（同一帧里接着跑）
      if (_liveGroup != null && !_tracePending && (_liveDecided || !_liveBusy)) return;
      if (identical(_liveTrace, display)) return;
      if (_liveTrace == null) _selEvent('trace tq');
      _liveTrace = display;
      debugTraceFrames++;
      debugFeedbackShownPoints = stroke.points.length;
      _set();
    });
  }

  /// 这一笔不作数（待定的一笔被放弃、指针被取消）：实时的画面撤掉，缓存里什么都没有放
  void liveCancel() {
    if (_disposed || _strokeIntent == null) return;
    _strokeIntent = null;
    _liveStroke = null;
    _lastLiveStroke = null;
    _liveRetarget.cancel();
    _dropLiveGroup();
    _endLiveTicket();
    _endMaskHold();
    // 临时显示的蒙版提示收起来
    _set();
    _armLive();
    _armSelectedCoverage();
    // 涂抹中蒙版提示的整图、tile 都不画（这一笔的是会话出的）；文档没变，没有别的事会叫它们：这一笔把蒙版提示切到了
    // 只按整图显示的话，蒙版 tile 画回来、整批到齐再换上
    _runMaskBase();
    if (_fineNow()) _runMaskTiles();
  }

  /// [stroke] 这一笔的笔迹留在画面上，到画面上的文档包含它为止（[_set]）；文档里一直没有它（撤销了、提交没有成）
  /// 就撤掉
  void _keepTrace(LiveTrace trace, NodeId stroke) {
    final doc = ref.read(debouncedDocumentProvider);
    final kept = _KeptTrace(trace, stroke, doc);
    // 晋升出错之后才留的（[liveCommit]）：这时文档里可能已经有这一笔了
    kept.seen = doc != null && _docHasStroke(doc, stroke);
    _keptTraces.add(kept);
    // 提交、撤销在去抖的文档里并成一次（文档没有变过）时，文档的监听不会来：过一会儿文档里还没有这一笔就撤掉
    Timer(_kKeptTraceCheck, () {
      if (_disposed || !_keptTraces.contains(kept)) return;
      final d = ref.read(debouncedDocumentProvider);
      if (d == null || !_docHasStroke(d, kept.stroke)) {
        _keptTraces.remove(kept);
        _set();
      }
    });
  }

  /// 抬笔：这一笔定了，是 [stroke]。**在把它提交进文档之前调用**：会话把最后的画面按提交后的文档的键放进缓存
  /// （晋升），这期间不排新文档的渲染；放好之后提交后的文档的那一批全部命中，画面不动。
  /// 之后文档没有变（提交被拒绝）的话调用方再调 [liveCancelCommitted]
  void liveCommit(Stroke stroke) {
    if (_disposed || _strokeIntent == null) return;
    // 结果后面接着笔迹的一笔（结果不逐帧，或者在等下一块）：松手那一刻要留在画面上的那一段笔迹（结果之后新加的；还没有
    // 结果时是整笔）
    final tail = _tailSlot;
    final lag = _lagging || tail != null;
    final tempMask = _maskShown != _maskWant;
    // 接在临时显示的蒙版提示后面的笔迹跟着提示一起收，不留到晋升
    final dropTail = tempMask && (tail?.isMask ?? false);
    final lagShown = lag && !dropTail ? _traceNow() : null;
    final lagWhole = lag ? _liveDisplay : null;
    _strokeIntent = null;
    _liveStroke = null;
    _lastLiveStroke = null;
    _liveRetarget.cancel();
    // 涂抹期间临时显示的蒙版提示（关着、效果是中性）：松手就按开关收起
    if (dropTail) _liveTrace = null;
    if (tempMask) _set();
    final g = _liveGroup;
    // 这样的一笔：会话备好了（或者已经在出结果）就照常晋升——会话在 `commit` 里把整笔算最后一次，这期间画面上
    // 留着「上一次的结果 + 末尾的笔迹」（[_promoTraces]）。会话还没开出来、没备好的走下面「留着笔迹」那条路
    final lagPromote = lag && g != null && _lagPromotable(g, stroke);
    // 松手时这一笔在画面上还不是真实结果：走「留着笔迹」那条路。**还没有走到第一帧的笔也一样**（很快的一点；界面线程
    // 正忙、帧来得晚）——[_liveTrace] 要到这一笔的第一个帧回调才有，这里按第一帧会怎么判来判
    final trace = lagPromote ? null : (_liveTrace ?? _traceBeforeFirstFrame(g, stroke));
    if (g == null && trace == null) {
      // 这一笔没有会话（开不了，或者还在等上一笔晋升），也没有可画的笔迹（调用方没有给显示坐标）：提交之后照常渲染
      _endMaskHold();
      _clearLiveDisplay();
      _endLiveTicket();
      return;
    }
    if (trace != null) {
      // 松手时还没有真实结果（7b 第四段；没有会话的笔也一样，7b 第五段）：不晋升，提交之后照常渲染；笔迹留到画面上的
      // 文档包含这一笔
      _liveGroup = null;
      g?.close();
      _liveTrace = null;
      // 留最新交上来的那一份：松手前最后几个点可能还没有走到一帧，[trace] 里没有它们
      _keepTrace(_liveDisplay ?? trace, stroke.id);
      _endMaskHold();
      _clearLiveDisplay(notify: false);
      _endLiveTicket();
      _selEvent('up');
      _selEvent('liveEnd');
      _set();
      return;
    }
    if (g == null) return; // 上面已经处理（g 为 null 时 trace 一定不为 null）
    _liveGroup = null;
    if (lagPromote) {
      // 末尾的笔迹从「涂抹中的」转成「等晋升的」：提交进文档、下一笔落下都不撤它，晋升出来的换进画面时才撤
      _liveTrace = null;
      if (lagShown != null && lagWhole != null) _promoTraces[g] = (shown: lagShown, whole: lagWhole);
      _set();
    }
    final before = _promoting;
    final done = Completer<void>();
    _promoting = done.future;
    _promotingGroup = g;
    _liveWork++;
    // 这一笔的那一档留到晋升完（下一笔落笔时另登记它自己的）。按着不动让出去过的（[_liveIdleCheck]）：晋升照常占着
    _holdLiveLane();
    final ticket = _liveTicket;
    _liveTicket = null;
    _liveIdleTimer?.cancel();
    _liveIdleTimer = null;
    _selEvent('up');
    // 这一笔在显示坐标里的折线（调用方给了的话）：晋升因为栅格化失败而不成时换成它
    final display = _liveDisplay;
    () async {
      LivePromotion? effect, mask;
      var adopting = false;
      final sw = Stopwatch()..start();
      try {
        if (before != null) await before;
        final gate = debugBeforePromote;
        if (gate != null) await gate();
        final se = await g.effect.session, sm = await g.mask?.session;
        // 两个会话的晋升一起做，不是一个做完再做另一个：各自在放缓存之前要等栅格线程把它留下来的图做完（Impeller 上查
        // 栅格化失败，`LiveSession._verifyAll`），先后做就是等两次（手机上各 7 ms 上下，松手 → 上屏多出一帧多）。
        // 一个不成时另一个照样做完：它交出来的照常换进画面
        Future<({LivePromotion? value, Object? error})> settled(Future<LivePromotion>? f) => f == null
            ? Future.value((value: null, error: null))
            : f.then((v) => (value: v, error: null), onError: (Object e) => (value: null, error: e));
        final fe = settled(se?.commit(stroke)), fm = settled(sm?.commit(stroke));
        final re = await fe, rm = await fm;
        effect = re.value;
        mask = rm.value;
        for (final s in [?se, ?sm]) {
          debugTipBlocks += s.debugTipBlocks;
          debugTipBlockMs.addAll(s.debugTipBlockMs);
        }
        // 有栅格化失败的按栅格化失败处理（下面：那个会话的最后一帧不留）
        final failed = [re.error, rm.error].where(isRasterizationFailure).firstOrNull ?? re.error ?? rm.error;
        if (failed != null) throw failed;
        if (_disposed || g.cancelled) {
          effect?.dispose();
          mask?.dispose();
          if (!_disposed) {
            _clearLiveDisplay(promoted: true, notify: false);
            _promoTraces.remove(g);
            _set();
          }
        } else {
          // 画面换好就算晋升完（7b 后半段 a 的后续）：这个组件在规范层的覆盖率在后台存回去，不等它——下一笔要现备
          // 覆盖率之前由会话自己等（`LiveSession._storing`）
          adopting = true;
          _adoptPromotion(g, stroke.id, effect, mask);
          debugLastPromotionMs = sw.elapsedMicroseconds / 1000;
        }
      } catch (e) {
        // 晋升不成：提交后的文档照常渲染。已经交出来的那个会话的结果照常换进画面，没有交出来的那一个在画面上的
        // 最后一帧留到正常的渲染出来（[_adoptPromotion]）；换图、销毁了的，和换进画面时出的错，都撤掉
        debugPrint('[ViewportRender] live promotion failed: $e');
        if (_disposed || g.cancelled || adopting) {
          if (!adopting) {
            effect?.dispose();
            mask?.dispose();
          }
          if (!_disposed) {
            _clearLiveDisplay(promoted: true, notify: false);
            _promoTraces.remove(g);
            _set();
          }
        } else if (isRasterizationFailure(e)) {
          // 会话留下来的图栅格化失败（`LiveSession._verifyAll`）：没有交出东西的那个会话在画面上的最后一帧可能就是
          // 失败的那一张（画它会抛），不留。效果的会话没有交出东西时，这一笔换成笔迹，留到画面上的文档包含它
          if (effect == null && display != null) _keepTrace(display, stroke.id);
          _adoptPromotion(g, stroke.id, effect, mask, keepLast: false);
        } else {
          _adoptPromotion(g, stroke.id, effect, mask);
        }
      } finally {
        if (identical(_promoting, done.future)) _promoting = null;
        if (identical(_promotingGroup, g)) _promotingGroup = null;
        if (!_disposed) _endMaskHold();
        _selEvent('promoted');
        done.complete();
        // 画面换好了：实时那一档放开——等着的补齐、下一笔的会话马上接着做，不等覆盖率存回去。覆盖率还在存：改登记在
        // 整图预览那一档；这一笔的会话（请求的取消看它）、「在忙」的计数留到存完
        ticket?.end();
        final stores = [?effect?.coverageStored, ?mask?.coverageStored];
        final storing = stores.isEmpty || _disposed ? null : _scheduler.begin(RenderLane.preview);
        void finish() {
          _storingGroups.remove(g);
          g.close();
          _liveWork--;
          // 存回去的东西不上屏：比它低的不用再等
          storing?.end(presents: false);
          _selEvent('liveEnd');
        }

        if (storing == null) {
          finish();
        } else {
          _storingGroups.add(g);
          Future.wait(stores).whenComplete(finish);
        }
        if (!_disposed && _promoting == null) {
          // 提交后的文档的渲染现在可以排了（文档变化的通知多半已经来过、在 [_promoting] 那里被挡了回去）
          if (_fineNow()) {
            _markContentStale();
            _schedule();
          }
          _runBase();
          _runMaskBase();
          _armLive();
          _armSelectedCoverage();
        }
      }
    }();
  }

  /// 结果不逐帧的一笔 [stroke] 松手时能不能走晋升：会话开出来了，而且已经在出结果、或者不用备料就能算
  /// （`LiveSession.commit` 里把整笔算最后一次，几十到上百毫秒；这期间笔迹留在画面上）。会话还在开、要先备料的
  /// 不走：那是几百毫秒，提交后的渲染都要等它
  bool _lagPromotable(_LiveGroup g, Stroke stroke) {
    final s = g.effect.ready;
    return s != null && (s.realShown || s.readyFor(stroke));
  }

  /// 会话 [s] 现在出不出得来 [stroke] 的真实结果：还在开（刚选中就落笔）、或者落笔要用的东西没备好（7b 第四段）
  bool _sessionPending(LiveSession? s, Stroke stroke) =>
      s == null || (!s.realShown && !LiveSession.debugWaitForCoverage && !s.readyFor(stroke));

  /// 松手时这一笔的第一帧还没有走到：那一帧会不会显示笔迹（[_liveFrame] 的判断：落笔时没备好、还没有会话、会话
  /// 还在开、落笔要用的东西没备好）。会的话返回要留着的笔迹——不这样，这样的笔会走晋升，在 `LiveSession.commit`
  /// 里现备（各个目标的检查点、笔尖周围的块：没备好时是几百毫秒），做完才换进画面，这期间画面上没有这一笔的任何
  /// 反馈，提交后的渲染也都等着它。备好的会话照常晋升（真实结果一两帧就到）。调用方没有给显示坐标时为 null
  LiveTrace? _traceBeforeFirstFrame(_LiveGroup? g, Stroke stroke) {
    final display = _liveDisplay;
    if (_strokeReal || display == null) return null;
    // 第一帧已经判过、判的是「备好了」：真实结果的那一帧正在算，晋升会等它
    if (_liveDecided && !_tracePending) return null;
    if (g == null || _traceFirst) return display;
    return [g.effect, ?g.mask].any((slot) => _sessionPending(slot.ready, stroke)) ? display : null;
  }

  /// [liveCommit] 之后文档没有变（只读、提交被拒绝）：画面上换进去的是「提交后」的内容，要换回来
  void liveCancelCommitted() {
    if (_disposed) return;
    _dropKeptTraces();
    final wait = _promoting;
    void undo() {
      if (_disposed) return;
      _dropKeptBase();
      // 晋升换进来的蒙版提示是「提交后」的内容：放掉，按现在的文档重画
      _dropMaskTiles(notify: false);
      _clearMaskBase();
      if (_fineNow()) {
        _markContentStale();
        _schedule();
      }
      _runBase();
      _runMaskBase();
    }

    wait == null ? undo() : wait.then((_) => undo());
  }

  void _endLiveTicket() {
    _liveIdleTimer?.cancel();
    _liveIdleTimer = null;
    _liveTicket?.end();
    _liveTicket = null;
  }

  /// 这一笔刚落下 / 来了新的点（每个点一次，只记时刻）：占着实时那一档——让出去过就重新登记
  void _holdLiveLane() {
    _lastLivePoint = monotonicNow();
    if (_liveTicket == null) {
      _liveTicket = _scheduler.begin(RenderLane.live);
      _selEvent('liveHold');
    }
    _liveIdleTimer ??= Timer(liveIdleYield, _liveIdleCheck);
  }

  /// [_liveIdleTimer] 到点：这一笔已经 [liveIdleYield] 没有新的点就让出那一档（见那里的说明），否则按还差的时间
  /// 再等。只动调度：会话、画面上的真实结果 / 笔迹都不动，之后松手照常提交
  void _liveIdleCheck() {
    _liveIdleTimer?.cancel();
    _liveIdleTimer = null;
    if (_disposed || _strokeIntent == null || _liveTicket == null) return;
    final left = liveIdleYield - (monotonicNow() - _lastLivePoint);
    if (left > Duration.zero) {
      _liveIdleTimer = Timer(left, _liveIdleCheck);
      return;
    }
    _selEvent('liveYield');
    _liveTicket!.end();
    _liveTicket = null;
  }

  /// 测试：涂抹中的这一笔现在占着实时那一档；到点核对的定时器开着
  @visibleForTesting
  bool get debugHoldsLiveLane => _liveTicket != null;
  @visibleForTesting
  bool get debugLiveIdleArmed => _liveIdleTimer != null;

  /// 测试：[_liveIdleTimer] 到点时做的那一次核对（时钟换成假的之后，不用真的等 [liveIdleYield]）
  @visibleForTesting
  void debugLiveIdleFire() => _liveIdleCheck();

  /// 换了一张图：涂抹中的一笔不作数，画面上实时的、松手之后留着的都放掉
  void _liveReset() {
    _strokeIntent = null;
    _armIntent = null;
    _liveStroke = null;
    _lastLiveStroke = null;
    _liveRetarget.cancel();
    _dropLiveGroup(keepDisplay: true);
    _releaseCheckpoints();
    // 画面上的都是上一张图的，连同正在晋升的那一笔的最后一帧
    _clearLiveDisplay(force: true);
    // 正在晋升的那一笔是上一张图的：它的结果不换进画面，覆盖率也不再存回去
    _promotingGroup?.close();
    for (final sg in [..._storingGroups]) {
      sg.close();
    }
    _endLiveTicket();
    _dropKeptBase();
    _dropKeptTraces();
  }

  void _queueLiveFrame() {
    if (_liveFrameQueued) return;
    _liveFrameQueued = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _liveFrameQueued = false;
      // 第一次结果还没画过：这一帧画它，后来的点下一帧一起算。整个重算一遍的话，两遍都排在 GPU 的队列里，第一帧更晚
      if (_firstWaiting) return _queueLiveFrame();
      _liveFrame();
    });
  }

  /// 到目前为止的整笔再算一次（另开了会话之后）
  void _replayLive() {
    final last = _lastLiveStroke;
    // 只出笔迹的一笔没有会话可重算
    if (last == null || (_strokeIntent?.traceOnly ?? false)) return;
    _liveStroke = last;
    _queueLiveFrame();
  }

  /// 这一帧：按最新的那一笔更新会话，把它交出来的图换进画面。[first]：落笔时直接算的那一次（[liveUpdate]），不是由
  /// 哪一帧发起的，不算晚到
  Future<void> _liveFrame({bool first = false}) async {
    if (_disposed || _strokeIntent == null || _liveBusy) return;
    final g = _liveGroup;
    final stroke = _liveStroke;
    if (g == null || stroke == null) return;
    _liveBusy = true;
    _liveStroke = null;
    if (debugRecordSelEvents && !_liveDecided) _selEvent('lf0 ready=${g.effect.ready == null ? 0 : 1}');
    // 这一次更新到的会话：交出来的图（没有变化时为 null）、更新到哪一笔
    final reached = <(_LiveSlot, LiveOverlay?, Stroke)>[];
    try {
      final slots = [g.effect, ?g.mask];
      // 出过真实结果、下一次更新要现备一块的会话：这一帧不更新它。在第一个 await 之前判，笔迹这一帧就接上
      final judged = <_LiveSlot>{};
      for (final slot in slots) {
        if (slot.isMask && _skipsMask(g)) continue;
        judged.add(slot);
        _waitIfOutside(g, slot, stroke);
      }
      if (_strokeReal && _tailSlot != null) _updateTail();
      // 会话这一帧出不出得来真实结果
      bool pendingOf(LiveSession? s) => _sessionPending(s, stroke);
      // 笔迹先上：它只是画面那一层直接画的折线，不等会话、不进 GPU 的队列
      final display = _liveDisplay;
      _liveDecided = true;
      if (!_strokeReal && display != null && (_traceFirst || slots.any((slot) => pendingOf(slot.ready)))) {
        _tracePending = true;
        if (!identical(_liveTrace, display)) {
          if (_liveTrace == null) _selEvent('trace lf');
          _liveTrace = display;
          debugTraceFrames++;
          _feedbackReaches(stroke.points.length);
          _set();
        }
      }
      var pending = false;
      _maskOwed = false;
      for (final slot in slots) {
        // 还在开：等它（笔迹已经在画面上了）
        final s = slot.ready ?? await slot.session;
        // 上面、上一个会话的 `update` 都会等：其间松了手、换了会话的，这一帧不再碰它们（`commit` 自己把整笔算最后一次）
        if (g.cancelled || _disposed || !identical(_liveGroup, g)) return;
        if (s == null) continue;
        if (slot.isMask && maskEveryOtherFrame && s.realShown && slot.waiting == null) {
          final skip = _skipsMask(g);
          _skipMaskNext = !skip;
          if (skip) {
            debugMaskSkips++;
            _maskOwed = true;
            continue;
          }
        }
        if (judged.add(slot)) _waitIfOutside(g, slot, stroke);
        // 在等：结果留着，备好了才接着更新
        if (slot.waiting != null && !slot.blockReady) continue;
        if (pendingOf(s)) {
          pending = true;
          // 备料等显示这一帧笔迹的那一帧提交之后再开始：不抢在它前面进 GPU 的队列
          if (!s.preparing) {
            SchedulerBinding.instance.addPostFrameCallback((_) {
              if (_disposed || !identical(_liveGroup, g)) return;
              s.prepare(stroke).whenComplete(() {
                // 备完了。帧是新的点催的：笔按着不动（鼠标按住不动常见）就没有下一帧，笔迹会一直留着，这时松手还走
                // 「留着笔迹」那条路。用到目前为止的整笔补一帧：备好了就换成真实结果；这期间笔又走出了备好的范围，
                // 那一帧接着备下一块。备料出错的不补（没有新的点时每帧重试一次没有意义），等下一个点
                if (_disposed || !identical(_liveGroup, g) || _strokeIntent == null || _strokeReal) return;
                // 有上限：备料「做完」了而会话仍说没备好的情形不该有，万一有，也不能没有新的点时每帧空转
                if (!s.prepareFailed && _idleReplays++ < _kMaxIdleReplays) _replayLive();
              });
            });
            SchedulerBinding.instance.scheduleFrame();
          }
          continue;
        }
        final slotName = slot.isMask ? 'mask' : 'effect';
        debugLiveWork[slotName]![0]++;
        debugLiveSlotNow = slotName;
        // 等的那一块备好了，而最新的点又走到它外面去了：先更新到备它时的那一笔，结果往前走一次，再等下一块。不这样，画得
        // 快的一笔可能到松手都没有下一次真实结果
        final waited = slot.waiting;
        final to = waited == null || s.readyForNext(stroke) ? stroke : waited;
        final LiveOverlay? o;
        try {
          o = await s.update(to);
        } finally {
          debugLiveSlotNow = null;
        }
        if (o != null && o.pending) {
          pending = true;
          continue;
        }
        reached.add((slot, o, to));
      }
      if (g.cancelled || _disposed || !identical(_liveGroup, g)) return;
      final onScreen = _liveTrace?.points.length ?? 0;
      for (final (slot, o, to) in reached) {
        slot.shownPoints = to.points.length;
        if (!identical(to, stroke)) {
          _waitForBlock(g, slot, stroke);
        } else if (slot.waiting != null) {
          // 算这一帧的时候笔迹又跟着笔往前走了：留到结果追上它，画面上的点不变少
          final tail = _strokeReal && identical(slot, _tailSlot) && onScreen > to.points.length;
          slot.waiting = tail ? to : null;
        }
        if (o == null) continue;
        if (!slot.isMask) {
          debugLiveFrames++;
          // 帧开始的回调之后、构建之前（微任务）到的：这一帧就带着它
          if (!first && SchedulerBinding.instance.schedulerPhase != SchedulerPhase.midFrameMicrotasks) {
            debugLiveLateFrames++;
          }
          debugLiveShownPoints = to.points.length;
        }
        _feedbackReaches(to.points.length);
        _showLive(slot, o, notify: false);
      }
      final shown = [for (final (slot, o, _) in reached) if (o != null) slot];
      reached.clear();
      final anyShown = shown.isNotEmpty;
      if (first && anyShown) {
        _firstWaiting = true;
        SchedulerBinding.instance.addPostFrameCallback((_) => _firstWaiting = false);
      }
      // 不要 tile 了、缩小之前的那些还留着（[_evictLater]）：会话的整图换上的这一次更新里放掉，不让它们盖在上面
      final evict = !_fineNow() && shown.any((e) => e.onBase) && (state.tiles.isNotEmpty || _maskTiles.isNotEmpty);
      if (!pending && anyShown) {
        // 换成真实结果：之后不再显示整笔的笔迹
        if (!_strokeReal) _selEvent('real');
        _strokeReal = true;
        _tracePending = false;
      }
      var tailChanged = false;
      if (_strokeReal) {
        // 结果换上的同一次状态更新里，把它包含的那一段笔迹收掉，只留它之后新加的（[_tailSlot]）
        final tail = _traceNow();
        tailChanged = !_sameTrace(_liveTrace, tail);
        _liveTrace = tail;
      }
      if (evict) {
        _evictNow(notify: false);
        _set(tiles: const {}, complete: false);
      } else if (anyShown || tailChanged) {
        _set();
      }
    } catch (e) {
      // 这一笔的实时画面出不来：会话放掉，余下的部分退回笔迹（同一次状态更新里换上，画面上不能两样都没有），
      // 松手之后照常渲染。不另开会话接着试：多半还会再出错（涂抹中视口 / 文档变了另开的那一个照常）
      debugPrint('[ViewportRender] live frame failed: $e');
      if (!_disposed && identical(_liveGroup, g)) {
        _strokeReal = false;
        _tracePending = false;
        _liveDecided = false;
        _traceFirst = true;
        _dropLiveGroup(keepDisplay: true);
        _clearLiveDisplay(notify: false);
        final display = _liveDisplay, last = _lastLiveStroke;
        if (display != null && last != null && _strokeIntent != null) {
          _liveTrace = display;
          debugTraceFrames++;
          debugFeedbackShownPoints = last.points.length;
        }
        _set();
      }
    } finally {
      for (final (_, o, _) in reached) {
        o?.dispose();
      }
      _liveBusy = false;
      // 隔过去的蒙版提示欠着最新的点，而之后没有新的点（笔停着）：下一帧用同一笔补上（效果的会话那一帧没有变化，不出东西）
      if (_maskOwed && _liveStroke == null && identical(_liveGroup, g)) _liveStroke = stroke;
      if (!_disposed && _strokeIntent != null && _liveStroke != null) _queueLiveFrame();
    }
  }

  /// 下一次 [_liveFrame] 隔过去蒙版提示的会话：效果的会话这一笔出着真实结果。效果是中性的（蒙版提示是唯一的反馈）、
  /// 效果在等下一块时每帧都更新
  bool _skipsMask(_LiveGroup g) {
    final eff = g.effect.ready;
    return maskEveryOtherFrame &&
        _skipMaskNext &&
        (g.mask?.ready?.realShown ?? false) &&
        g.mask?.waiting == null &&
        eff != null &&
        eff.affects &&
        eff.realShown &&
        g.effect.waiting == null;
  }

  /// [slot] 出过真实结果，而更新到 [stroke] 要读的那一块不在手上（`LiveSession.readyForNext`）：记成在等
  void _waitIfOutside(_LiveGroup g, _LiveSlot slot, Stroke stroke) {
    final s = slot.ready;
    if (s == null || !s.realShown || slot.waiting != null || s.readyForNext(stroke)) return;
    _waitForBlock(g, slot, stroke);
  }

  /// [slot] 在等：结果留在画面上，它要的那一块在后台备。等显示这一帧笔迹的那一帧提交之后再开始，按那时最新的一笔备
  void _waitForBlock(_LiveGroup g, _LiveSlot slot, Stroke stroke) {
    slot.waiting = stroke;
    slot.blockReady = false;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      final s = slot.ready;
      if (_disposed || !identical(_liveGroup, g) || s == null) return;
      final want = slot.waiting = _lastLiveStroke ?? stroke;
      s.prepareNext(want).whenComplete(() {
        if (_disposed || !identical(_liveGroup, g) || _strokeIntent == null) return;
        slot.blockReady = true;
        // 笔停着就没有下一帧：自己补。出过错的也补，由那一次 `update` 现备，还出错就从它那里出去
        if (_idleReplays++ < _kMaxIdleReplays) _replayLive();
      });
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  /// 会话这一帧交出来的图换进画面（图的所有权转到这里）
  void _showLive(_LiveSlot slot, LiveOverlay o, {bool notify = true}) {
    if (slot.isMask) {
      _liveMaskLocal = slot.maskLocal;
      // 会话换了一种目标（涂抹中视口变了另开的：tile ↔ 整图）：另一种留下来的那几张放掉
      if (slot.onBase) {
        final img = o.images.values.firstOrNull;
        if (img == null) return;
        if (_liveMaskImg != null) _disposeLater(_liveMaskImg!);
        _liveMaskImg = img;
        _disposeTiles(_liveMaskTiles.values);
        _liveMaskTiles = const {};
        _dropHeldMaskTiles();
      } else {
        final tiles = <TileId, ui.Image>{};
        for (final e in o.images.entries) {
          final id = slot.ids[e.key];
          id == null ? e.value.dispose() : tiles[id] = e.value;
        }
        _disposeTiles(_liveMaskTiles.values);
        _liveMaskTiles = tiles;
        if (_liveMaskImg != null) _disposeLater(_liveMaskImg!);
        _liveMaskImg = null;
      }
    } else if (slot.onBase) {
      final img = o.images.values.firstOrNull;
      if (img == null) return;
      if (_liveBaseImg != null) _disposeLater(_liveBaseImg!);
      _liveBaseImg = img;
      _disposeTiles(_liveTiles.values);
      _liveTiles = const {};
    } else {
      final tiles = <TileId, ui.Image>{};
      for (final e in o.images.entries) {
        final id = slot.ids[e.key];
        id == null ? e.value.dispose() : tiles[id] = e.value;
      }
      _disposeTiles(_liveTiles.values);
      _liveTiles = tiles;
      if (_liveBaseImg != null) _disposeLater(_liveBaseImg!);
      _liveBaseImg = null;
    }
    if (notify) _set();
  }

  /// 松手之后留着的那张基层放掉（正常的渲染已经把基层换成当前文档的了，或者它不作数了）。[notify]：现在就更新状态
  void _dropKeptBase({bool notify = true}) {
    final k = _keptBase;
    if (k == null) return;
    _keptBase = null;
    _disposeLater(k.image);
    if (notify) _set();
  }

  /// 涂抹中显示在画面上的东西撤掉（松手之后留着的那两张不动）。[notify]：现在就更新状态。
  ///
  /// **晋升期间画面上的那几张图（tile、基层、蒙版提示）是正在晋升的那一笔的最后一帧**——下一笔这时还没有会话
  /// （[liveStart] 等晋升完才开），它在画面上只有笔迹。那几张图由晋升自己换成晋升出来的（[_adoptPromotion]）或者
  /// 撤掉（晋升不成、作废），那些调用给 [promoted]；别的调用在这期间只撤笔迹：提交进文档（文档的监听 →
  /// [_evictNow]）、下一笔落下、下一笔被放弃都不能让画面退回到没有这一笔的内容（Windows 适应窗口每次松手退回
  /// 1–3 帧，量到过）。[force]：换了一张图，全都撤掉
  void _clearLiveDisplay({bool notify = true, bool keepTrace = false, bool promoted = false, bool force = false}) {
    var changed = false;
    if (!keepTrace && _liveTrace != null) {
      _liveTrace = null;
      changed = true;
    }
    if (force && _promoTraces.isNotEmpty) {
      _promoTraces.clear();
      changed = true;
    }
    if (_promoting != null && !promoted && !force) {
      if (changed && notify) _set();
      return;
    }
    if (_liveTiles.isNotEmpty) {
      _disposeTiles(_liveTiles.values);
      _liveTiles = const {};
      changed = true;
    }
    if (_liveBaseImg != null) {
      _disposeLater(_liveBaseImg!);
      _liveBaseImg = null;
      changed = true;
    }
    if (_liveMaskImg != null || _liveMaskTiles.isNotEmpty) {
      if (_liveMaskImg != null) _disposeLater(_liveMaskImg!);
      _disposeTiles(_liveMaskTiles.values);
      _liveMaskImg = null;
      _liveMaskTiles = const {};
      _liveMaskLocal = null;
      changed = true;
    }
    if (changed && notify) _set();
  }

  /// 放弃现在的会话（备好的 / 正在用的）。[keepDisplay]：它显示在画面上的东西先留着（马上另开一个接上）
  void _dropLiveGroup({bool keepDisplay = false}) {
    final g = _liveGroup;
    if (g != null) {
      _liveGroup = null;
      g.close();
    }
    if (!keepDisplay) _clearLiveDisplay();
  }

  /// 松手：晋升出来的图换进画面（与涂抹中最后显示的是同样的像素：画面不动）。旧的图帧之后才释放，状态只更新
  /// 一次。
  ///
  /// **没有晋升出东西的会话**（[LivePromotion.promoted] 为 false：请求的属性与开会话时对不上；null：晋升出错，或者
  /// 这个会话没有开出来）：它在画面上的最后一帧接着留着，到正常的渲染把它换掉——撤掉的话画面退回到没有这一笔，
  /// 等提交后的文档渲染出来才又有。留法都是已有的：基层、蒙版提示的进 [_keptBase] / [_keptMask]，tile 的换进
  /// `state.tiles`；都**不带内容键**（它们不是按现在的请求算的，[_keys] 里没有的 tile 就是「等着被替换的」）：下一笔
  /// 不拿它们当底，提交后的那一批照常重画、整批换上
  ///
  /// [keepLast] 为 false（晋升因为栅格化失败而不成）：没有晋升出东西的会话的最后一帧不留，撤掉
  void _adoptPromotion(_LiveGroup g, NodeId stroke, LivePromotion? effect, LivePromotion? mask, {bool keepLast = true}) {
    // 结果不逐帧的一笔等晋升时留着的笔迹：晋升出来的在这同一次状态更新里换上，撤掉。没有晋升出东西（请求的属性
    // 对不上、出了错）时画面上的结果不含这一笔末尾的那一段：整笔的笔迹留到画面上的文档包含它
    final lagTrace = _promoTraces.remove(g);
    if (lagTrace != null && (effect == null || !effect.promoted) && !_keptTraces.any((k) => k.stroke == stroke)) {
      _keepTrace(lagTrace.whole, stroke);
    }
    Map<TileId, ui.Image>? tiles;
    var unkeyed = false;
    if (keepLast && (effect == null || !effect.promoted)) {
      final base = _liveBaseImg;
      if (base != null) {
        _liveBaseImg = null;
        _dropKeptBase(notify: false);
        _keptBase = (image: base, key: null, stroke: stroke);
      } else if (_liveTiles.isNotEmpty) {
        tiles = Map<TileId, ui.Image>.from(state.tiles);
        final visible = _fineNow() ? _target(coarse: false)?.visible.toSet() : null;
        for (final e in _liveTiles.entries) {
          // 已经不在画面上的不留（与下面晋升出来的 tile 同一个判断）
          if (!(tiles.containsKey(e.key) || (visible?.contains(e.key) ?? false))) {
            _disposeLater(e.value);
            continue;
          }
          final old = tiles[e.key];
          tiles[e.key] = e.value;
          _keys.remove(e.key);
          if (old != null) _disposeLater(old);
          unkeyed = true;
        }
        _liveTiles = const {};
      }
    }
    if (keepLast && (mask == null || !mask.promoted)) {
      // 蒙版提示的会话没有晋升出东西：它在画面上的最后一帧换进视口自己显示的那几张，不带键（等着被正常的渲染替换）
      final local = _liveMaskLocal;
      final m = _liveMaskImg;
      if (local != null && m != null) {
        _liveMaskImg = null;
        final old = _maskBase;
        _maskBase = (image: m, key: null, local: local, doc: null, transient: false);
        _maskBaseAdopted++;
        if (old != null) _disposeLater(old.image);
      }
      if (local != null && _liveMaskTiles.isNotEmpty) {
        if (_maskTilesFor != local) _dropMaskTiles(notify: false);
        final tiles = Map<TileId, ui.Image>.from(_maskTiles);
        for (final e in _liveMaskTiles.entries) {
          final old = tiles[e.key];
          tiles[e.key] = e.value;
          _maskKeys.remove(e.key);
          if (old != null) _disposeLater(old);
        }
        _maskTiles = tiles;
        _maskTilesFor = local;
        _maskTilesAdopted++;
        _liveMaskTiles = const {};
      }
    }
    _clearLiveDisplay(notify: false, promoted: true);
    if (effect != null && effect.promoted) {
      if (g.effect.onBase) {
        final f = effect.finals.values.firstOrNull;
        if (f != null) {
          // 基层：留着显示，等正常的渲染（命中缓存）把基层换成提交后的文档的
          _dropKeptBase(notify: false);
          _keptBase = (image: f.image, key: f.key, stroke: stroke);
        }
      } else {
        // tile：连同键换进去——提交后的文档的那一批看到键相同，就不再要它们。已经不在画面上的（途中缩小了、
        // 平移走了）不换进去：它在缓存里，回来时命中
        tiles = Map<TileId, ui.Image>.from(state.tiles);
        final visible = _fineNow() ? _target(coarse: false)?.visible.toSet() : null;
        for (final e in effect.finals.entries) {
          final id = g.effect.ids[e.key];
          if (id == null || !(tiles.containsKey(id) || (visible?.contains(id) ?? false))) {
            e.value.image.dispose();
            continue;
          }
          final old = tiles[id];
          tiles[id] = e.value.image;
          _keys[id] = e.value.key;
          if (old != null) _disposeLater(old);
        }
      }
    }
    // 蒙版提示晋升出来的（7d）：连同键换进视口自己显示的那几张——与效果的 tile 一样，提交后的文档的那一批看到键
    // 相同就不再要它们；整图的那一张由整图的那一次照常核对（命中缓存）
    final ms = g.mask;
    final local = ms?.maskLocal;
    if (mask != null && mask.promoted && ms != null && local != null) {
      if (ms.onBase) {
        final f = mask.finals.values.firstOrNull;
        if (f != null) {
          final old = _maskBase;
          _maskBase = (image: f.image, key: f.key, local: local, doc: null, transient: false);
          _maskBaseAdopted++;
          if (old != null) _disposeLater(old.image);
          _dropHeldMaskTiles();
        }
      } else {
        if (_maskTilesFor != local) _dropMaskTiles(notify: false);
        final tiles = Map<TileId, ui.Image>.from(_maskTiles);
        final visible = _fineNow() ? _target(coarse: false)?.visible.toSet() : null;
        for (final e in mask.finals.entries) {
          final id = ms.ids[e.key];
          if (id == null || !(tiles.containsKey(id) || (visible?.contains(id) ?? false))) {
            e.value.image.dispose();
            continue;
          }
          final old = tiles[id];
          tiles[id] = e.value.image;
          _maskKeys[id] = e.value.key;
          if (old != null) _disposeLater(old);
        }
        _maskTiles = tiles;
        _maskTilesFor = local;
        _maskTilesAdopted++;
      }
    }
    _endMaskHold();
    if (unkeyed) {
      // 画面上有了不是当前内容的 tile：不算「都清晰」，等提交后的那一批把它们换掉
      _contentStale = true;
      _set(tiles: tiles, complete: false);
    } else {
      _set(tiles: tiles);
    }
  }

  /// 空闲时把会话备好（见上面的说明）。画面还没有稳定下来（tile 没到齐、基层不是当前文档的、在拖滑块）时先不备，
  /// 稳定下来的时候会再来
  void _armLive() {
    if (_disposed || _strokeIntent != null || _promoting != null) return;
    final intent = _armIntent;
    // 画笔工具收起来了：检查点不再留着
    if (intent == null) _releaseCheckpoints();
    final spec = intent == null ? null : _liveSpec(intent, settledOnly: true);
    if (spec == null) {
      _dropLiveGroup();
      return;
    }
    final g = _liveGroup;
    if (g != null && _sameLiveKey(g.key, spec.key)) {
      _keepOrReplaceMask(g, spec, intent!);
      return;
    }
    _dropLiveGroup();
    _liveGroup = _openLive(intent!, spec, urgent: false);
  }

  /// [g] 的效果那一侧与 [spec] 对得上：蒙版提示那一侧也对得上就什么都不动，否则只换蒙版的会话（[_replaceMaskSlot]）。
  /// 组的放法留着开会话时的那一个，蒙版提示的目标换成 [intent] 的（落笔时 `_strokeIntent` 取的是组的：不换的话这一笔
  /// 按开会话时的那一个——比如那时蒙版提示关着——涂抹中视口变了重开时就没有蒙版的会话）。[spec] 用完（释放 / 交给新开的会话）。
  ///
  /// 留下来的会话重新留住它的检查点：视口一动它们就放开了（[_liveViewChanged]）。还在开的不用，开出来时自己留
  void _keepOrReplaceMask(_LiveGroup g, _LiveSpec spec, LiveBrushIntent intent) {
    if (g.intent.mask?.local != intent.mask?.local) g.intent = g.intent.withMask(intent.mask);
    final effect = g.effect.ready;
    if (effect != null) _holdCheckpoints(g.effect, effect);
    if (_sameLiveKey(g.maskKey, spec.maskKey)) {
      final m = g.mask, mask = m?.ready;
      if (m != null && mask != null) _holdCheckpoints(m, mask);
      spec.dispose();
      return;
    }
    spec.effect.dispose();
    _replaceMaskSlot(g, spec);
  }

  /// 只换 [g] 蒙版提示那一侧的会话（7d 第二个会话）：蒙版 tile 到齐了 / 整图换了一张，效果那一侧的会话留着——开一次会话
  /// 在界面线程上要几十毫秒，而这时它对得上。旧的关掉（还在开的开完就关），它在缓存里留着的检查点放开（新的开出来时
  /// 留它自己的）
  void _replaceMaskSlot(_LiveGroup g, _LiveSpec spec) {
    final old = g.mask;
    if (old != null) {
      old.dropped = true;
      old.ready?.cancel();
      old.session.then((s) => s?.cancel(), onError: (Object _) {});
      ref.read(renderCacheProvider).releaseEntryHold(_kMaskCkHold);
    }
    g.maskKey = spec.maskKey;
    final m = spec.mask;
    if (m == null) {
      g.mask = null;
      return;
    }
    final slot = g.mask = _LiveSlot.of(m);
    slot.session = _beginLiveSlot(g, slot, spec, m);
  }

  /// 涂抹中这一笔蒙版提示那一侧的会话按整图（放大着）：画面上的蒙版提示切到整图（[_enterMaskWhole]）。会话还没定下来
  /// 按什么（在核对 tile 的键）时由 [_beginLiveSlot] 定下来之后再来
  void _maskWholeIfWholeSlot(_LiveGroup? g) {
    final s = g?.mask;
    if (s == null || !s.onBase || _strokeIntent == null || !identical(_liveGroup, g) || !_fineNow()) return;
    _enterMaskWhole(keepTiles: true);
  }

  /// 落笔时：备好的会话对得上就用它，否则现在开一个（不排队）
  _LiveGroup? _ensureLiveGroup(LiveBrushIntent intent, {bool keepDisplay = false}) {
    final spec = _liveSpec(intent, settledOnly: false);
    if (spec == null) {
      _dropLiveGroup(keepDisplay: keepDisplay);
      return null;
    }
    var g = _liveGroup;
    if (g != null && _sameLiveKey(g.key, spec.key)) {
      _keepOrReplaceMask(g, spec, intent);
    } else {
      _dropLiveGroup(keepDisplay: keepDisplay);
      g = _liveGroup = _openLive(intent, spec, urgent: true);
    }
    g.hurry();
    _maskWholeIfWholeSlot(g);
    return g;
  }

  /// 文档 / 视口 / 源图变了。没有在画：按现在的情况重新备。涂抹中：另开一个会话，把到目前为止的整笔补上
  /// （同一个放法）
  void _restartLive() {
    if (_disposed) return;
    final intent = _strokeIntent;
    final had = _liveGroup, hadMask = had?.mask;
    // 上一笔还在晋升：这一笔的会话等它完了才开（[liveStart]），那时按最新的情况开
    final reopen = intent != null && _promoting == null;
    if (reopen) _ensureLiveGroup(intent, keepDisplay: true);
    // 会话重开了（涂抹中缩放 / 平移、文档变了）：新的会话备好之前可以再显示笔迹（7b 第四段）。两个会话都还是原来的（视口
    // 只动了一点）：画面上的结果照样有效，不回到笔迹
    if (!reopen || had == null || !identical(_liveGroup, had) || !identical(had.mask, hadMask)) {
      _strokeReal = false;
      _liveDecided = false;
      _traceFirst = true;
    }
    if (intent == null) _armLive();
    if (reopen) _replayLive();
  }

  /// 视口变了：等它停一下（[kViewSettle]）再按新的目标备 / 另开——平移、缩放的每一步都重开一次会话的话，那些帧
  /// 要替它等。涂抹中这期间旧的会话接着出（新露出来的 tile 上暂时没有这一笔）
  void _liveViewChanged() {
    if (_armIntent == null && _strokeIntent == null) return;
    // 留着的检查点是原来那些目标的：视口一动就撤，它们照常按远近、新旧淘汰；停稳之后再留（目标没变、会话照旧的话
    // 还是它们，[_keepOrReplaceMask]；否则新的会话按新的目标）
    _releaseCheckpoints();
    _liveRetarget.run(kViewSettle, _restartLive);
  }

  EditDocument? _unsupportedDoc;
  Object? _unsupportedKey;
  bool _unsupported = false;

  /// 这一笔开不了实时会话（`DocRenderExecutor.liveUnsupported`：碰到带边缘感知的画笔组件）：涂抹中只出笔迹，
  /// 松手后照常渲染。同一份文档、同一个放法只问一次
  bool _liveUnsupported(EditDocument doc, LiveBrushIntent intent) {
    final key = intent.placement.key;
    if (identical(doc, _unsupportedDoc) && key == _unsupportedKey) return _unsupported;
    _unsupportedDoc = doc;
    _unsupportedKey = key;
    return _unsupported = DocRenderExecutor.liveUnsupported(doc, intent.placement.apply) != null;
  }

  /// 会话的键里一批 tile 的那一段：每个 tile 和它的内容键，按行列排。[ids] 是按离画面中心的远近排的，照它的次序放的话
  /// 平移一点次序就变了，看得见的还是那几块也对不上
  static Iterable<Object?> _tilesInKey(List<TileId> ids, int? Function(TileId) keyOf) sync* {
    final sorted = [...ids]..sort((a, b) => a.iy != b.iy ? a.iy.compareTo(b.iy) : a.ix.compareTo(b.ix));
    for (final id in sorted) {
      yield id;
      yield keyOf(id);
    }
  }

  static bool _sameLiveKey(List<Object?> a, List<Object?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i]) && a[i] != b[i]) return false;
    }
    return true;
  }

  /// 现在开会话要用的东西：文档、源图、层、目标（图各 clone 了一份，开完会话由 [_LiveSlotSpec.dispose] 释放）。
  /// 开不了时为 null。[settledOnly]：画面还没有稳定下来（在拖滑块；要 tile 而 tile 没到齐 / 不是当前文档的；
  /// 只有基层而基层不是当前文档的）时也返回 null
  _LiveSpec? _liveSpec(LiveBrushIntent intent, {required bool settledOnly}) {
    final doc = ref.read(debouncedDocumentProvider);
    final shaders = ref.read(shaderRegistryProvider).value;
    // 只出笔迹的一笔（污点修复）不开会话
    _specMiss = null;
    if (doc == null || shaders == null || _comparing() || intent.traceOnly || _liveUnsupported(doc, intent)) {
      _specMiss = 'cannot';
      return null;
    }
    if (settledOnly && ref.read(isUserDraggingSliderProvider)) {
      _specMiss = 'dragging';
      return null;
    }
    final key = <Object?>[doc, intent.placement.key];
    // 源图有没有全尺寸的像素：像素挂在同一张图上（句柄、源图身份都不变），而会话的检查点、每帧的补丁是按开它时的
    // 状态算的——像素到了要按有像素另开（否则涂抹中的画面还是没有像素时的，松手时也不能晋升，`LiveSession.commit`）
    bool hasPixels(ui.Image src) => CanonicalSource(src, doc.source).pixels != null;
    _LiveSlotSpec effect;
    final t = _fineNow() ? _target(coarse: false) : null;
    final m = intent.mask;
    // 提前备不等蒙版提示的 tile（7d 第二个会话）：蒙版那一侧的会话按 tile 还是按整图在下面定，按整图时不需要它们
    if (t != null) {
      final current = state.complete && identical(_tilesDoc, doc) && !_contentStale && _coarseLod == null;
      if (settledOnly && !current) {
        _specMiss = 'tiles';
        return null;
      }
      final targets = <_LiveTargetSpec>[];
      // 没有键的图不交（不知道它是哪份文档的内容）
      int? keyOf(TileId id) => state.tiles[id] == null ? null : _keys[id];
      for (final id in t.visible) {
        final k = keyOf(id);
        targets.add(_LiveTargetSpec(t.layer.rectOf(id), id, k == null ? null : state.tiles[id]!.clone(), k));
      }
      // 键里放内容键，不放图的句柄：同样的内容换了一张图（晋升之后、从缓存补上的）时备好的会话还能用
      key.addAll(['tiles', t.src, hasPixels(t.src), t.lod, ..._tilesInKey(t.visible, keyOf)]);
      effect = _LiveSlotSpec(t.src, t.lod, false, targets);
    } else {
      final src = ref.read(previewSourceProvider);
      if (src == null || _baseUsers == 0) {
        _specMiss = 'noBase';
        return null;
      }
      final lod = baseLodFor(doc, dragging: false);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod).bounds;
      ui.Image? img;
      int? k;
      bool fits(ui.Image i) => i.width == layer.width && i.height == layer.height;
      final kept = _keptBase;
      final base = state.base;
      if (kept != null && kept.key != null && fits(kept.image)) {
        // 上一笔晋升出来的那一张（正常的渲染还没有把基层换掉）。没有键的（上一笔没有晋升出东西，留着的是它的
        // 最后一帧）不交
        img = kept.image;
        k = kept.key;
      } else if (base != null && _baseKey != null && fits(base)) {
        img = base;
        k = _baseKey;
        // 提前备：等基层是当前文档的再备（否则备出来的会话第一帧要整块画，基层到了又要重备）
        if (settledOnly && !identical(state.baseDoc, doc)) {
          _specMiss = 'baseDoc';
          return null;
        }
      }
      if (settledOnly && img == null) {
        _specMiss = 'baseImage';
        return null;
      }
      key.addAll(['base', src, hasPixels(src), lod, k]);
      effect = _LiveSlotSpec(src, lod, true, [_LiveTargetSpec(layer, null, img?.clone(), k)]);
    }
    // 蒙版提示（7d）：目标与视口显示的蒙版提示相同——交出去的图带着内容键（不是落笔前的文档的内容的，会话不拿它当底）。
    // 第二个会话：**可见的蒙版 tile 都有、都带键（这个局部调整的），蒙版提示又没有切到整图（[_maskWhole]）时按 tile**，开会话
    // 时再核对这些键是不是这份文档的、有一个不是就改按整图（[_LiveSlotSpec.wholeAlt]，[_beginLiveSlot]）；**否则按整图**（长边
    // ≤ 1024 px 的那一张，[maskBaseLodFor]：适应窗口时本来就是它）。原来放大时一律按 tile：刚选中、蒙版 tile 还在画的时候落笔，
    // 会话第一帧要把 9 个 tile 整块画一遍（第二个会话开头量的 c）
    final maskKey = <Object?>[];
    _LiveSlotSpec? mask;
    final src = ref.read(previewSourceProvider);
    if (m != null) {
      final tilesOk = t != null &&
          !_maskWhole &&
          _maskTilesFor == m.local &&
          t.visible.isNotEmpty &&
          t.visible.every((id) => _maskKeys.containsKey(id) && _maskTiles.containsKey(id));
      _LiveSlotSpec? whole;
      if (src != null) {
        final lod = maskBaseLodFor(doc);
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.maskView, lod).bounds;
        final b = _maskBase;
        final ok = b != null &&
            b.local == m.local &&
            b.key != null &&
            b.image.width == layer.width &&
            b.image.height == layer.height;
        final k = ok ? b.key : null;
        whole = _LiveSlotSpec(src, lod, true, [_LiveTargetSpec(layer, null, ok ? b.image.clone() : null, k)], maskLocal: m.local);
        if (!tilesOk) maskKey.addAll(['maskWhole', m.local, hasPixels(src), lod, k]);
      }
      if (tilesOk) {
        final targets = <_LiveTargetSpec>[];
        for (final id in t.visible) {
          targets.add(_LiveTargetSpec(t.layer.rectOf(id), id, _maskTiles[id]!.clone(), _maskKeys[id]!));
        }
        maskKey.addAll(['maskTiles', m.local, t.lod, ..._tilesInKey(t.visible, (id) => _maskKeys[id])]);
        mask = _LiveSlotSpec(t.src, t.lod, false, targets, maskLocal: m.local, wholeAlt: whole);
      } else {
        mask = whole;
      }
    }
    return _LiveSpec(doc, key, maskKey, shaders, effect, mask);
  }

  _LiveGroup _openLive(LiveBrushIntent intent, _LiveSpec spec, {required bool urgent}) {
    final g = _LiveGroup(intent, spec.key, spec.maskKey, spec.doc);
    if (urgent) g.hurry();
    g.effect = _LiveSlot.of(spec.effect);
    g.effect.session = _beginLiveSlot(g, g.effect, spec, spec.effect);
    final m = spec.mask;
    if (m != null) {
      final slot = g.mask = _LiveSlot.of(m);
      slot.session = _beginLiveSlot(g, slot, spec, m);
    }
    return g;
  }

  Future<LiveSession?> _beginLiveSlot(_LiveGroup g, _LiveSlot slot, _LiveSpec spec, _LiveSlotSpec s) async {
    _liveWork++;
    // 排在整图预览那一档：可见的一批先画完。落笔了（[_LiveGroup.hurry]）就不再等
    final ticket = _scheduler.begin(RenderLane.preview);
    bool gone() => g.cancelled || slot.dropped || _disposed;
    try {
      while (!g.urgent && !gone()) {
        final wait = ticket.pause();
        if (wait == null) break;
        await Future.any([wait, g.hurried]);
      }
      if (gone()) return null;
      if (g.urgent && _strokeIntent != null) {
        // 涂抹中才开的会话（刚平移完、刚选中就落笔、上一笔晋升完）：开会话的准备在界面线程上要几十到上百毫秒
        // （N = 500 的手机），先让显示这一笔第一帧笔迹的那一帧出去（7b 第五段：不等的话落笔 → 第一帧笔迹 30–210 ms）。
        // 最多等 [_kTraceFrameWait]：没有帧的时候（测试里不走帧、进了后台）不卡住
        await Future.any([SchedulerBinding.instance.endOfFrame, Future<void>.delayed(_kTraceFrameWait)]);
        if (gone()) return null;
      }
      // 蒙版提示的 tile 目标（7d 第二个会话）：先核对它们的键是不是这份文档的（只算键、不渲染；手机上 2–4 ms）。有一个
      // 不是（拖动 / 撤销之后还没重画的、换了内容的）就改按整图开：按 tile 开的话会话第一帧要把它整块画一遍
      var use = s;
      final alt = s.wholeAlt;
      if (alt != null) {
        final keys = await _executorFor(spec.shaders).tileKeys(
          DocRenderRequest(
            document: g.doc,
            purpose: DocPurpose.maskView,
            maskLocal: slot.maskLocal,
            source: CanonicalSource(s.src, g.doc.source),
            outputLod: s.lod,
          ),
          [for (final t in s.targets) t.id!],
        );
        if (gone()) return null;
        if (!s.targets.every((t) => t.key != null && t.key == keys[t.id])) {
          use = alt;
          slot.onBase = true;
          slot.ids = _LiveSlot._idsOf(alt);
        }
      }
      // 涂抹中定下来按整图：画面上的蒙版提示切到整图
      if (slot.isMask && use.whole) _maskWholeIfWholeSlot(g);
      _selEvent(slot.isMask ? (use.whole ? 'open mask whole' : 'open mask tiles') : 'open');
      slot.pause = () => g.pauseOn(ticket);
      final session = await _executorFor(spec.shaders).beginLive(
        DocRenderRequest(
          document: g.doc,
          purpose: slot.isMask ? DocPurpose.maskView : DocPurpose.viewport,
          maskLocal: slot.maskLocal,
          source: CanonicalSource(use.src, g.doc.source),
          outputLod: use.lod,
          isCancelled: gone,
          pause: () => slot.pause?.call(),
        ),
        apply: g.intent.placement.apply,
        targets: [for (final t in use.targets) LiveTarget(t.rect, image: t.image, key: t.key)],
        retouchReach: g.intent.retouchReach,
      );
      if (gone()) {
        session.cancel();
        return null;
      }
      slot.ready = session;
      // 各个目标的检查点在缓存里留着（会话重开时只从缓存取），缺的趁空闲备上
      _holdCheckpoints(slot, session);
      scheduleMicrotask(_armCheckpoints);
      return session;
    } on DocRenderCancelled {
      return null;
    } catch (e) {
      // 开不了（蒙版提示：这个局部调整还没有可显示的蒙版……）：这一笔没有实时的画面，松手之后照常渲染
      debugPrint('[ViewportRender] live session not prepared: $e');
      return null;
    } finally {
      s.dispose();
      slot.pause = null;
      ticket.end();
      _liveWork--;
    }
  }

  // ── 画笔工具指着时：会话各个目标的检查点（`warp` 之后的图、别的组件在输出空间的覆盖率）──
  //
  // 落笔的第一帧要它们都在手上（`LiveSession.readyToStart`），而会话只从缓存取。两件事：
  // - **缺的趁空闲备上**（[_armCheckpoints]）：缓存挤的时候它们被淘汰了；平移到预加载过的 tile 上时那一圈只存了最终
  //   结果。排在选中的局部调整的覆盖率备料之后（先有覆盖率），整图预览那一档；落笔时不取消，改成不让路接着做完——
  //   那一笔本来就要它们，这期间画面上是笔迹。
  // - **备好之后在缓存里留着**（[_holdCheckpoints]，`TileCache.holdEntries`）：会话每一笔之后、视口停稳之后都重开，
  //   重开时再取。不留的话缓存挤的时候每次重开都要现算。视口一动就撤（那些条目照常按远近、新旧淘汰：平移回去
  //   只要最终 tile），停稳之后新的会话按新的目标再留；画笔工具收起来、换图也撤。

  static const _kViewCkHold = #viewportCheckpointHold;
  static const _kMaskCkHold = #maskCheckpointHold;

  void _holdCheckpoints(_LiveSlot slot, LiveSession session) {
    ref.read(renderCacheProvider).holdEntries(slot.isMask ? _kMaskCkHold : _kViewCkHold, session.checkpointKeys);
  }

  void _releaseCheckpoints() {
    final cache = ref.read(renderCacheProvider);
    cache.releaseEntryHold(_kViewCkHold);
    cache.releaseEntryHold(_kMaskCkHold);
  }

  /// 测试：落笔前的检查点备料开始了几次
  @visibleForTesting
  int debugCheckpointJobs = 0;

  /// 备好的会话还缺检查点、底图（`LiveSession.prepareUnderlays`）：趁空闲现算（见上面的说明）。可以反复调用：在画、
  /// 在晋升、会话还在开、选中的覆盖率还在备、已经在做时什么都不做——这些结束的时候都会再来
  void _armCheckpoints() {
    final g = _liveGroup;
    if (_disposed || g == null || g.cancelled || g.preparing) return;
    if (_strokeIntent != null || _promoting != null || _selBusy > 0) return;
    final mask0 = g.mask;
    final slots = [g.effect, ?mask0];
    if (slots.any((s) => s.ready == null)) return;
    if (!slots.any((s) => s.ready!.needsPrepare) && !g.effect.ready!.lacksUnderlays) return;
    g.preparing = true;
    debugCheckpointJobs++;
    _liveWork++;
    _selEvent('ckstart');
    final ticket = _scheduler.begin(RenderLane.preview);
    () async {
      try {
        // 先排队：可见的一批刚到齐时叫起来的，等显示那一批的帧走了再开始。落笔了就不排了
        for (var wait = g.pauseOn(ticket); wait != null; wait = g.pauseOn(ticket)) {
          await wait;
        }
        for (final slot in slots) {
          slot.pause = () => g.pauseOn(ticket);
        }
        try {
          for (final slot in slots) {
            if (g.cancelled || _disposed) break;
            await slot.ready!.prepareAhead();
          }
          // 换底的一笔的底图：都备好了才画，不挡着「备好」。落笔了就停
          await g.effect.ready!.prepareUnderlays(stop: () => g.urgent || _disposed);
        } finally {
          for (final slot in slots) {
            slot.pause = null;
          }
        }
        if (!g.cancelled && !_disposed) _selEvent('ckdone');
      } finally {
        ticket.end();
        _liveWork--;
        g.preparing = false;
        // 备的时候落笔了：这一笔在等它（画面上是笔迹）。没有新的点时自己补一帧，换成真实结果
        if (!_disposed && identical(_liveGroup, g) && _strokeIntent != null && !_strokeReal) _replayLive();
        // 备的时候蒙版提示那一侧的会话换了（[_replaceMaskSlot]）：新的那一个开出来时这里还在忙，没有备上——再来一次
        if (!_disposed && identical(_liveGroup, g) && !g.cancelled && !identical(g.mask, mask0)) {
          scheduleMicrotask(_armCheckpoints);
        }
      }
    }();
  }

  // ── 预加载 ──

  /// 安排一次预加载：等空闲（没有交互、没有可见的渲染）之后做。期间视口、文档、源图变了就作废
  void _armPrefetch() {
    if (!debugPrefetch || _disposed) return;
    final gen = ++_prefetchGen;
    _prefetchArmed = gen;
    debugPrefetchArms++;
    _prefetchBusy++;
    () async {
      try {
        // 从这一刻起（可见的刚到齐）至少等这么久：调度器的「空闲」只看交互和渲染任务，平移回看过的地方（全部从
        // 缓存补上，没有渲染任务）之后它一直是空闲的，不等的话预加载在显示那些 tile 的那一帧之前就开始了
        await Future<void>.delayed(RenderScheduler.kIdleBeforePrefetch);
        // 等空闲的时候已经作废了就不再等。被 tile 盖住的基层这时多半到点在画（它与预加载同一档，不算忙）：等它画完
        while (!_disposed &&
            gen == _prefetchGen &&
            (_baseRendering || !_scheduler.idleFor(RenderScheduler.kIdleBeforePrefetch))) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
        if (_disposed || gen != _prefetchGen) return;
        await _prefetch(gen);
      } finally {
        if (_prefetchArmed == gen) _prefetchArmed = null;
        _prefetchBusy--;
      }
    }();
  }

  /// 选中的局部调整的画笔覆盖率在这一刻要显示的区域上备好（见类的说明）：放大时是可见的 tile 合起来读的那一块，
  /// 适应窗口时是基层那一层的整幅。按整图预览那一档的优先级（让可见的 tile 先画），画笔交互不取消它；视口、文档、
  /// 选中的项变了就作废。已经在缓存里时只是查一下
  void _armSelectedCoverage() {
    if (_disposed) return;
    final selected = ref.read(selectedLocalIdProvider);
    final shaders = ref.read(shaderRegistryProvider).value;
    final doc = ref.read(debouncedDocumentProvider);
    final src = ref.read(previewSourceProvider);
    if (selected == null || shaders == null || doc == null || src == null) {
      _selGen++;
      ref.read(renderCacheProvider).releaseCoverageHold();
      return;
    }
    final local = doc.locals.where((l) => l.id == selected).firstOrNull;
    if (local == null || !local.components.any((c) => c is BrushComponent)) {
      _selGen++;
      ref.read(renderCacheProvider).releaseCoverageHold();
      return;
    }
    // 涂抹中、晋升中不备（落笔时取消了，晋升完再来）
    if (_strokeIntent != null || _promoting != null) return;
    // 按静止时要显示的那一层备（不跟着拖滑块时粗一层走）：这份覆盖率是给接下来的那一笔用的，那一笔落在原来的
    // 层上。跟着粗一层走的话，拖动途中每一批都按「正在画的」（钉住）存一块松手之后用不上的覆盖率
    final t = _target(coarse: false);
    final lod = t?.lod ?? baseLodFor(doc, dragging: false);
    // 放大时只备可见区域（7b 第四段：外加一圈时每次停稳之后要画的面积大约 2.8 倍，平移回看慢约 10 ms；笔走出可见区域时
    // 在笔尖周围备块，那一段由笔迹兜底给第一帧），适应窗口时整幅
    final tiles = (t?.visible ?? DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod).tiles).toList();
    // 画笔工具指着这个局部调整：备好的那一块在缓存里留着（[TileCache.holdCoverage]）
    final hold = _armIntent?.placement.local == selected;
    final cache = ref.read(renderCacheProvider);
    if (!hold) cache.releaseCoverageHold();
    // 蒙版提示的实时会话：放大时与效果的会话同一层（上面备的就是它要的），适应窗口时在整图蒙版那一层上读覆盖率——
    // 画笔工具指着这个局部调整、带着蒙版提示时那一层也备
    final m = _armIntent?.mask;
    final maskLod = m != null && m.local == selected && hold && t == null ? maskBaseLodFor(doc) : null;
    if (maskLod == null) cache.releaseCoverageHold(_kMaskHold);
    // 同一块的备料还在进行（一批 tile 画完、基层出了一帧、画笔工具指过来都会来叫一次）：不重来。文档、留不留、
    // 蒙版那一层与它开始时不同的，让它做完，之后按现在的补（[_selRerun]）
    final job = _selJob;
    if (job != null && job.gen == _selGen && job.local == selected && job.lod == lod && listEquals(job.tiles, tiles)) {
      _selRerun = !identical(job.doc, doc) || job.maskLod != maskLod || job.hold != hold;
      return;
    }
    final gen = ++_selGen;
    _selRerun = false;
    _selJob = (doc: doc, local: selected, lod: lod, tiles: tiles, maskLod: maskLod, hold: hold, gen: gen);
    debugSelJobs++;
    _selEvent('start');
    _selBusy++;
    final ticket = _scheduler.begin(RenderLane.preview);
    // 性能脚本：停在检查点上之后什么时候接着做（松手之后多久）
    Future<void>? pause() {
      final w = ticket.pause();
      return w?.then((_) => _selEvent('resume'));
    }

    () async {
      try {
        // 先排队：可见的一批刚到齐时由它叫起来的，等显示那一批的帧走了再开始
        await ticket.turn();
        if (_disposed || gen != _selGen) return;
        await _executorFor(shaders).prewarmCoverage(
          DocRenderRequest(
            document: doc,
            purpose: DocPurpose.viewport,
            source: CanonicalSource(t?.src ?? src, doc.source),
            outputLod: lod,
            isCancelled: () => _disposed || gen != _selGen,
            pause: pause,
          ),
          tiles,
          selected,
          holdSlot: hold ? _kViewHold : null,
        );
        // 整图的蒙版提示正在画：它读的就是这一层上的这一块覆盖率，等它画完再查（不各画一遍）
        if (maskLod != null) await _maskBaseDone?.future;
        if (maskLod != null && !_disposed && gen == _selGen) {
          await _executorFor(shaders).prewarmCoverage(
            DocRenderRequest(
              document: doc,
              purpose: DocPurpose.maskView,
              maskLocal: selected,
              source: CanonicalSource(src, doc.source),
              outputLod: maskLod,
              isCancelled: () => _disposed || gen != _selGen,
              pause: pause,
            ),
            DocRenderExecutor.outputLayer(doc, DocPurpose.maskView, maskLod).tiles,
            selected,
            holdSlot: _kMaskHold,
          );
        }
        if (!_disposed && gen == _selGen) _selEvent('done');
      } on DocRenderCancelled {
        // 作废了
        debugSelCancels++;
        _selEvent('cancel');
      } catch (e) {
        debugPrint('[ViewportRender] coverage prewarm failed: $e');
      } finally {
        ticket.end();
        _selBusy--;
        if (_selJob?.gen == gen) {
          _selJob = null;
          if (_selRerun) {
            _selRerun = false;
            if (!_disposed) _armSelectedCoverage();
          }
        }
        // 覆盖率备完了：会话还缺的检查点接着备
        if (!_disposed && _selBusy == 0) _armCheckpoints();
      }
    }();
  }

  /// [holdCoverage] 的两个槽：视口的效果、蒙版提示
  static const _kViewHold = #viewportCoverageHold;
  static const _kMaskHold = #maskCoverageHold;


  /// 预加载（最低的优先级，见类的说明）。[gen] 不是当前的一代、开始交互、有可见的渲染要做时在检查点结束
  Future<void> _prefetch(int gen) async {
    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null || _rendering || _baseRendering) return;
    final ticket = _scheduler.begin(RenderLane.prefetch);
    bool stop() => _disposed || gen != _prefetchGen || ticket.cancelled || _rendering || _pending;
    var stored = 0;
    debugRingSkipped = false;
    // 预加载往缓存里放的东西不该把屏幕上正显示的 tile 的条目挤出去（它们只在画下一批时才被记成「刚用过」，
    // 缓存满的时候排在最久没用的一头的就是它们；被挤掉的话平移走再回来就要重画）：开始前、每做完一步都记一次
    final cache = ref.read(renderCacheProvider);
    void keepShown() {
      for (final k in _keys.values) {
        cache.touch(CacheKind.finalTile, k);
      }
      // 画面上的蒙版提示 tile 也是看得见的结果（7d）
      for (final k in _maskKeys.values) {
        cache.touch(CacheKind.mask, k);
      }
      // 刚为粗一层备好的也算：不然上面这一记之后，它们反倒成了缓存里最久没用的，下一侧的 tile 一放进来先走的就是它们
      for (final k in _coarseWarm) {
        cache.touch(k.$1, k.$2);
      }
    }

    try {
      // 先排队（与别的渲染循环一样）：可见的一批、整图预览刚结束时，等显示它们的那一帧走了再开始——
      // 备料开头的准备（建图、规划、算键）不落在那一帧前面
      await ticket.turn();
      if (stop()) return;
      final ex = _executorFor(shaders);
      final t = _target();
      // 适应窗口：没有视口外的东西可以预加载
      if (t == null) return;
      keepShown();
      final req = DocRenderRequest(
        document: t.doc,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(t.src, t.doc.source),
        outputLod: t.lod,
        prefetch: true,
        isCancelled: stop,
        pause: ticket.pause,
      );
      // ① 视口周围一个视口那么宽的源图区域：平移到新区域时不用现上传
      final focus = t.focus;
      if (focus != null) {
        final s = (1 << t.lod).toDouble();
        await ex.prewarmSource(
          req,
          TileRect.enclosing(
            ui.Rect.fromLTRB(
              (focus.left - focus.width) / s,
              (focus.top - focus.height) / s,
              (focus.right + focus.width) / s,
              (focus.bottom + focus.height) / s,
            ),
          ),
        );
        if (stop()) return;
      }
      // ①′ 拖滑块时要画的粗一层：把可见区域在那一层的中间结果备好（按拖动途中的请求，键才对得上）
      if (dragCoarserTiles) {
        final ct = _target(coarse: true);
        if (ct != null && ct.lod != t.lod) {
          final sw = Stopwatch()..start();
          final warm = await ex.prewarmIntermediates(
            DocRenderRequest(
              document: ct.doc,
              purpose: DocPurpose.viewport,
              source: CanonicalSource(ct.src, ct.doc.source),
              outputLod: ct.lod,
              transient: true,
              yielding: true,
              isCancelled: stop,
              pause: ticket.pause,
            ),
            ct.visible,
          );
          // 备的时候视口、文档变了（这一次预加载已经作废）：这些键是上一个视口的，不再替它们保鲜
          // （[_onViewChanged] 刚把 [_coarseWarm] 清掉，不能再写回去）
          if (gen == _prefetchGen) _coarseWarm = warm.keys;
          debugCoarsePrewarm = (tiles: warm.rendered, ms: sw.elapsedMilliseconds);
          keepShown();
          if (stop()) return;
        }
      }
      // ② 视口外一圈 tile，平移的前进方向那一侧先、多一排。一侧一批：每一批合用一块规范层区域和覆盖率。
      // 每画完一侧量一次每个 tile 的耗时：太贵就停（见类的说明）；已经知道太贵时不画，隔一阵再画一侧重新量。
      // 重新量的那一侧要真的量到东西才算数：全在缓存里的一侧什么都量不到，接着用下一侧量（原来探测的机会被它
      // 用掉、「上一次量的时刻」又不刷新，那一圈就一直关着）
      var probed = false;
      for (final strip in prefetchStrips(t.layer, t.visible, _panDir)) {
        if (stop()) return;
        final closed = (prefetchTileMs ?? 0) > prefetchMaxTileMs;
        final measured = _ringMeasuredAt;
        if (closed && (probed || (measured != null && monotonicNow() - measured < ringProbeInterval))) {
          debugRingSkipped = true;
          return;
        }
        final stats = TileBatchStats();
        var finished = false;
        try {
          stored += await ex.prefetchTiles(req, strip, stats: stats);
          finished = true;
        } finally {
          // 怎么记见 [ringEstimateAfter]：被打断的、只画了一两个的一侧不会把准备的时间压在这一两个 tile 上
          if (_noteRingCost(stats, strip.length, interrupted: !finished) && closed) probed = true;
        }
        keepShown();
      }
    } on DocRenderCancelled {
      // 让路：算完的留在缓存里
    } catch (e) {
      debugPrint('[ViewportRender] prefetch failed: $e');
    } finally {
      ticket.end();
      debugPrefetched = stored;
    }
  }
}

/// 预加载的 tile：[visible]（层 [layer] 里视口看得见的 tile）外面一圈，按侧分成几批（上、下、左、右；角上的 tile 归
/// 上下两排），平移方向 [panDir]（输出空间，零向量 = 没有在平移）指着的那一侧排在最前、并且再往外多一排。
/// 单 tile 的层、没有可见的 tile 时为空
List<List<TileId>> prefetchStrips(TileLayer layer, List<TileId> visible, ui.Offset panDir) {
  if (layer.isSingle || visible.isEmpty) return const [];
  var x0 = visible.first.ix, x1 = x0, y0 = visible.first.iy, y1 = y0;
  for (final t in visible) {
    x0 = math.min(x0, t.ix);
    x1 = math.max(x1, t.ix);
    y0 = math.min(y0, t.iy);
    y1 = math.max(y1, t.iy);
  }
  final all = {for (final t in layer.tiles) (t.ix, t.iy)};
  List<TileId> strip(Iterable<(int, int)> cells) => [
    for (final c in cells)
      if (all.contains(c)) TileId(layer.space, layer.lod, c.$1, c.$2),
  ];
  // 前进方向：分量明显的那一侧多一排
  final ahead = panDir.distance == 0 ? ui.Offset.zero : panDir / panDir.distance;
  final sides = <({double along, List<TileId> tiles})>[];
  void side(double along, List<TileId> Function(int depth) at) {
    final tiles = [...at(1), if (along > 0.5) ...at(2)];
    if (tiles.isNotEmpty) sides.add((along: along, tiles: tiles));
  }

  side(-ahead.dy, (d) => strip([for (var x = x0 - 1; x <= x1 + 1; x++) (x, y0 - d)]));
  side(ahead.dy, (d) => strip([for (var x = x0 - 1; x <= x1 + 1; x++) (x, y1 + d)]));
  side(-ahead.dx, (d) => strip([for (var y = y0; y <= y1; y++) (x0 - d, y)]));
  side(ahead.dx, (d) => strip([for (var y = y0; y <= y1; y++) (x1 + d, y)]));
  sides.sort((a, b) => b.along.compareTo(a.along));
  return [for (final s in sides) s.tiles];
}

final viewportRenderProvider = NotifierProvider<ViewportRenderNotifier, ViewportRenderState>(
  ViewportRenderNotifier.new,
);

/// 一笔的笔迹（7b 第四段）：显示坐标（预览内容的坐标）里的折线，由画面那一层直接画（`LiveTraceLayer`）。
/// [points] 是采样器的视图（不再变），[width] 是落笔处笔在显示坐标里的直径
@immutable
class LiveTrace {
  final List<ui.Offset> points;
  final double width;

  /// 逐点的宽度倍率（压力控制大小的一笔：第 i 个点处的直径 = [width] × 它，与 [points] 的下标一一对应）；null 时
  /// 处处是 [width]
  final List<double>? scale;

  /// 擦除的笔（画面用另一种画法，能和画的区分开）
  final bool erase;

  /// 笔迹的颜色（已经带着不透明度）；null 时是蒙版提示的颜色（`kTraceColor`，局部画笔）
  final ui.Color? color;

  /// 从第几个点画起（它前面的那一段已经在画面上的真实结果里了：结果不逐帧的一笔，`LiveBrushIntent.lags`）
  final int from;

  const LiveTrace(this.points, this.width, {this.erase = false, this.color, this.from = 0, this.scale});

  /// 同一笔的笔迹，从第 [from] 个点画起
  LiveTrace startingAt(int from) => LiveTrace(points, width, erase: erase, color: color, from: from, scale: scale);

  static final _scaleLut = Expando<Float64List>('traceScale');

  /// [stroke] 的笔迹逐点的宽度倍率：压力控制大小的一笔按它自己的映射和点里的压力（点的视图，不拷贝），别的为 null
  static List<double>? scaleOf(Stroke stroke) {
    final map = stroke.pressure;
    if (!map.size) return null;
    final lut = _scaleLut[map] ??= Float64List.fromList([for (var p = 0; p < 256; p++) map.sizeScale(p / 255)]);
    return _PressureScale(lut, stroke.points.pressure);
  }
}

/// 点里的压力（0..255）经一张 256 项的表给出的倍率，当作 `List<double>`，只读
final class _PressureScale extends ListBase<double> {
  _PressureScale(this._lut, this._pressure);
  final Float64List _lut;
  final Uint8List _pressure;

  @override
  int get length => _pressure.length;

  @override
  set length(int _) => throw UnsupportedError('只读');

  @override
  double operator [](int i) => _lut[_pressure[i]];

  @override
  void operator []=(int i, double v) => throw UnsupportedError('只读');
}

/// 松手时还没有真实结果的一笔的笔迹（[ViewportRenderNotifier._keptTraces]）
class _KeptTrace {
  final LiveTrace trace;
  final NodeId stroke;

  /// 提交之前的文档（去抖后的）：之后来的文档不是它、又没有这一笔，就是撤销了或者提交没有成
  final EditDocument? before;
  bool seen = false;
  _KeptTrace(this.trace, this.stroke, this.before);
}

/// 涂抹中才开的会话最多等多久让第一帧笔迹先出去（[ViewportRenderNotifier._beginLiveSlot]）
const _kTraceFrameWait = Duration(milliseconds: 50);

/// 松手时留着的笔迹最晚多久核对一次文档里有没有那一笔（见 [ViewportRenderNotifier.liveCommit]）
const _kKeptTraceCheck = Duration(seconds: 1);
