import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../utils/monotonic.dart';
import '../../utils/system_memory.dart';
import 'tile_id.dart';

/// 缓存里的一类东西（阶段 6 子步骤 g）。键是内容键（`tile_key.dart`）：同一类里键相同 ⇒ 像素相同
enum CacheKind {
  /// 输出层的一个 tile（或整层）的最终结果：截断点的图
  finalTile,

  /// `GeometryWarp` 之后：规范层（源图、降噪、修饰层）经几何采样到输出层的一个矩形
  warped,

  /// 局部调整的蒙版用的图，输出层的一个矩形：一个带纹理的组件（画笔、栅格）warp 到输出空间的覆盖率
  /// （`TileKeyer.covOKey`），或者蒙版显示的结果（`TileKeyer.maskKey`）。6i 起出效果时蒙版本身不是一张图
  mask,

  /// 规范层整层的修饰结果（整图渲染：源图 → 降噪 → 修饰层）
  retouched,

  /// 修饰层的笔画补丁（`RetouchUnit.key`）
  patch,

  /// 修复的膜（`RetouchUnit.membraneKey`，颜色 / 权重各一张）
  membrane,

  /// 画笔组件在规范层的一块区域上的覆盖率（按区域存，见 [TileCache.findCoverage]）
  coverage,

  /// 源图的规范层（从给的源图缩小出来的）
  sourceLevel,

  /// 降噪后的底图在规范层的一块区域（按区域存，见 [TileCache.findRegion]）
  denoised,

  /// 恢复历史画面用的快照的画面（快照的子文档截到局部调整之后）在输出层的一块区域（按区域存，见
  /// [TileCache.findRegion]）
  snapshot,
}

/// 淘汰的先后：数值小的先淘汰
enum CachePriority {
  /// 拖滑块途中的结果：下一步就过时，也不是撤销点
  transient,

  /// 不在画的画笔组件的覆盖率：蒙版算出来之后它只是「以后也许接着画」的底，又占得多（整图预览的一张就是一整层）。
  /// 正在画的那个组件的在 [pinned]。源图的区域里不是最近用的那些也在这一级（[TileCache.sourceRegionShare]）：重新
  /// 上传很便宜。恢复历史画面的快照子图放的中间结果（源图的区域、降噪块、补丁、膜、`warp` 结果）也在这一级：不都
  /// 便宜，但快照的画面在缓存里时用不上它们
  bulk,

  /// 预加载（源图细一层的层级 `DocRenderExecutor.prewarmFinerLevel`；视口外一圈的 tile，
  /// `DocRenderRequest.prefetch`）：还没有人看过，先于看过的条目淘汰。被正式的渲染取用（[TileCache.get]）、
  /// 或者显示出来（[TileCache.touch] 带 `keep`）之后，它和它的来源变成 [normal]
  prefetch,

  normal,

  /// 正在画的那个画笔组件的覆盖率（[TileCache.putCoverage]；有上限 [TileCache.coveragePinShare]）：最后淘汰。
  /// 它不会被取用到「刚用过」——蒙版一直命中——却是下一笔一定要用的
  pinned,
}

/// 可用内存的读法（Android 的硬下限用；测试里换掉）
typedef AvailableMemory = int? Function();

/// 缓存里的一块画笔覆盖率：规范层的像素矩形 [rect] 上画了 [strokes]（与它相交的笔画，文档顺序）。
/// [lineage]：它是哪一个画笔组件的（只用来整理：同一个组件的旧版本、被包住的小块；不进内容键）
final class CoverageRegion {
  final int key;
  final int frameKey;
  final int lineage;
  final TileRect rect;
  final List<Stroke> strokes;

  /// 带颜色门的组件：这一块还依赖的内容（容差、这一块规范层的内容）的键；不带门时为 0
  final int gate;

  /// 带颜色门的组件：[strokes] 各笔的参照色的键；不带门时为 null
  final List<int>? refs;

  /// 拖着改中间一笔时垫在下面的：只画了它前面的笔画。包住它的一块画完时，最近用过的一个留着
  final bool under;
  const CoverageRegion(
    this.key,
    this.frameKey,
    this.lineage,
    this.rect,
    this.strokes, {
    this.gate = 0,
    this.refs,
    this.under = false,
  });
}

/// 渲染的统一缓存（§3.1.9，阶段 6 子步骤 g）：按字节的预算，一个源图一份，各个用途（预览、超清、直方图、
/// 蒙版显示、缩略图、取色器）的执行器共用。
///
/// **内容寻址**：键由 `TileKeyer` 从文档内容、源图身份、LOD、矩形推出，64 位；键相同的两次渲染结果逐位相同，
/// 所以撤销 / 重做、改了又改回来、平移回看过的地方都直接命中，不需要任何「失效」的调用——过时的条目只是不再被
/// 请求，按下面的顺序淘汰。
///
/// **所有权**：[put] 的图归缓存；[get] 返回一份 clone（调用方释放）。淘汰只释放缓存自己那一份，所以一次渲染
/// 开始时把要用的项取出来就等于在这次渲染里钉住了它们。放进来之前调用方要先 `detachImage`（Skia 上
/// `toImageSync` 的图带着整条链的输入）。
///
/// **预算**（§3.5.20 第 4 条）：标称字节（8 位 RGBA）。Windows 768 MB；Android 按设备内存 384 MB（标称 8 GB
/// 及以上）或 192 MB，标称 12 GB 及以上的大屏设备 768 MB（[androidBudgetFor]；离屏图实际占标称的 2 倍，S3）。Android 另有硬下限：系统可用内存低于 [stopBelowBytes] 时不再让缓存变大（放新的就要先淘汰同样多），
/// 低于 [clearBelowBytes] 时清空。
///
/// **淘汰顺序**：先按 [CachePriority]；同一级里先淘汰视口（[setFocus]）之外的 tile 的中间结果（`warp` 的结果、
/// 蒙版），从最远的起；其余的——视口外的最终 tile、视口里的条目、没有位置的条目（补丁、膜、整层的修饰结果……）——
/// 一起按最久没用（同样久时远的先走，同时用过的先淘汰后放进来的）。这是手机上量出来的：192 MB 的预算里，平移到新
/// 的地方要腾出一个视口的量（最终 tile 4 MB、中间结果 26 MB）。全按「最远的先走」会把刚离开的那个视口的最终 tile
/// 一起腾掉，平移回去要重画（100 笔时 0.3–0.6 秒）；先让出中间结果、最终 tile 只和别的条目比新旧，回去就是直接命中。
///
/// **来源**（[link]）：一个条目命中时，它是从哪些条目算出来的也记为刚用过（递归）：最终结果 ← 同一个矩形的
/// `warp` 结果和蒙版；`warp` 结果 ← 规范空间里用到的补丁、膜、降噪后的底图、源图的层。不这样的话，最终 tile
/// 一直命中的时候它背后的东西一次也不会被取用，慢慢排到最久没用的一头被淘汰——而它们是下一次编辑要用的。
///
/// **画笔覆盖率另有规矩**（[putCoverage]）：它只在这个组件的笔画变了的时候才用得上（接着画），蒙版命中说明不了
/// 什么，所以不算蒙版的来源。正在画的那个组件——笔画数刚变过的——的块最后淘汰（[CachePriority.pinned]，
/// 不超过预算的 1 / [coveragePinShare]），别的组件的最先淘汰（[CachePriority.bulk]）。两头都试过、都量出来
/// 不对：全部先淘汰，缓存满了以后正在画的组件每一笔都从头重画（2000 笔时松手到预览 0.15 → 0.7 秒）；全部按普通
/// 条目、蒙版命中还刷新它，手机上 192 MB 的预算里覆盖率占到 136 MB，tile 和蒙版留不住（100 笔时平移回看
/// 0.4 秒、滑块改回去 0.66 秒，与没有缓存一样）
final class TileCache {
  static int get defaultBudgetBytes =>
      debugDefaultBudgetBytes ?? (defaultTargetPlatform == TargetPlatform.android ? _androidBudget : 768 << 20);

  /// Android 的预算按设备分三档。离屏图在 Android 上实际占标称的 2 倍；可用内存的硬下限（[androidStopBelowBytes]、
  /// [androidClearBelowBytes]）各档都一样，内存紧的时候照样不再变大、清空。
  /// - 标称 8 GB 以下：192 MB；
  /// - 标称 8 GB 及以上：384 MB（2026-11-20 的决定，手机上量过；约多占 0.4 GB 显存）；
  /// - **标称 12 GB 及以上，而且屏幕的物理像素不少于 [androidWideScreenPixels]：768 MB**（2026-12-07，平板
  ///   23046RP50C 上量的）。两个条件都要：屏幕大的设备上，适应窗口的基层细一层（输出 L1），文档要重采样时它读规范层
  ///   L0，整层的修饰结果和源图的层各 92 MB，1:1 可见的 tile 是 16 个而不是 9 个——384 MB 时按住撤销每一步都要重画
  ///   （p50 109–180 ms，10 步里画面只换 3–5 次），一份整幅的已提交覆盖率 114 MB 超过单个条目的上限，适应窗口时画笔
  ///   永远备不好。768 MB 时按住撤销 35 ms、10 步换 10 次，适应窗口备得好；可用内存最少 2.6 GB。内存同样大、屏幕小的
  ///   手机（2304FPN6DC，12 GB、1116×2480）不缺这些，留在 384 MB：它是基线和验收的设备，余量都是在 384 MB 下量的。
  ///   再大一档（1536 MB）不行：平板上可用内存最少 1852 MB，贴着保护线
  static const int androidBudgetBytes = 192 << 20;
  static const int androidLargeBudgetBytes = 384 << 20;
  static const int androidWideBudgetBytes = 768 << 20;

  /// 「标称 8 GB 及以上」的界线：`MemTotal` 比标称的少（8 GB 的报 7.2–7.7 GB，6 GB 的报 5.4–5.7 GB），按 7 GB 分
  static const int androidLargeMemoryBytes = 7 << 30;

  /// 「标称 12 GB 及以上」的界线：12 GB 的报 10.9–11.3 GiB（平板 23046RP50C 11.24，手机 2304FPN6DC 11.02），按 10.5 分
  static const int androidWideMemoryBytes = 21 << 29;

  /// 大屏的界线：屏幕的物理像素数（平板 23046RP50C 1800×2880 = 5.2 MP，手机 2304FPN6DC 1116×2480 = 2.8 MP）
  static const int androidWideScreenPixels = 4000000;

  /// 物理内存为 [totalBytes]（读不到时 null）、屏幕的物理像素数为 [screenPixels]（不知道时 null：按小屏）的
  /// Android 设备的预算
  static int androidBudgetFor(int? totalBytes, {int? screenPixels}) {
    if (totalBytes == null || totalBytes < androidLargeMemoryBytes) return androidBudgetBytes;
    final wide =
        totalBytes >= androidWideMemoryBytes && screenPixels != null && screenPixels >= androidWideScreenPixels;
    return wide ? androidWideBudgetBytes : androidLargeBudgetBytes;
  }

  /// 这台设备最大的那块屏幕的物理像素数；引擎还没有报上屏幕时为 null。
  ///
  /// 读的是**屏幕**，不是窗口：分屏、小窗时窗口只占一部分，但随时可以拉满，那时基层和可见的 tile 就是整屏的量；
  /// 多占的内存由可用内存的两条保护线管着。折叠屏读到的是这一刻用着的那一块：折着启动的按小屏的档
  static int? screenPixels() {
    var best = 0;
    for (final d in ui.PlatformDispatcher.instance.displays) {
      final n = (d.size.width * d.size.height).round();
      if (n > best) best = n;
    }
    return best > 0 ? best : null;
  }

  /// 只在真的 Android 上读设备内存（flutter_test 里 `defaultTargetPlatform` 也是 android：那里按小的一档）
  static final int? _androidTotal = Platform.isAndroid ? SystemMemory.totalBytes() : null;
  static int? _androidBudgetMemo;

  /// 这台设备的预算。**在建缓存的时候定**（渲染缓存整个进程一份，第一次渲染时建）：屏幕的信息那时已经有了；
  /// 万一还没有，这一次按小屏算、不记下来，下一次建缓存再读
  static int get _androidBudget {
    if (!Platform.isAndroid) return androidBudgetBytes;
    final memo = _androidBudgetMemo;
    if (memo != null) return memo;
    final screen = screenPixels();
    final budget = androidBudgetFor(_androidTotal, screenPixels: screen);
    if (screen != null) _androidBudgetMemo = budget;
    return budget;
  }

  /// 测试、性能脚本用：换掉默认的预算（null = 按平台）。只影响之后新建的缓存
  @visibleForTesting
  static int? debugDefaultBudgetBytes;

  /// Android：可用内存低于它时缓存不再变大 / 清空（§3.5.20）。别的平台不设
  static const int androidStopBelowBytes = 2000 << 20;
  static const int androidClearBelowBytes = 1500 << 20;

  final int budgetBytes;
  final int? stopBelowBytes;
  final int? clearBelowBytes;
  final AvailableMemory _available;

  /// 可用内存在「不再变大」这一档（[stopBelowBytes] 以下、[clearBelowBytes] 以上）时，缓存至少可以长到预算的
  /// 几分之一（384 MB 档 96 MB，192 MB 档 48 MB）；到了这个底线才是「放一张先腾一张」。
  /// 没有底线的话上限就是「现在的大小」，而缓存每次切图都清空：空的时候上限是 0，这张图的每一次 put 都被拒，
  /// 直到可用内存回到那一档以上——渲染缓存等于关着（阶段 6 审查的收尾，第 12 项；2026-11-23 的决定）。
  /// [clearBelowBytes] 的清空不变
  static const int stopFloorShare = 4;

  /// 单个条目不超过预算的这个比例（更大的不存：一张就把别的都挤掉）
  static const double maxEntryFraction = 0.25;

  /// 每多久读一次可用内存（读 /proc/meminfo 约 0.1 ms）
  static const Duration memoryCheckInterval = Duration(milliseconds: 250);

  TileCache({
    int? budgetBytes,
    int? stopBelowBytes,
    int? clearBelowBytes,
    AvailableMemory? availableMemory,
  }) : budgetBytes = budgetBytes ?? defaultBudgetBytes,
       stopBelowBytes =
           stopBelowBytes ?? (Platform.isAndroid ? androidStopBelowBytes : null),
       clearBelowBytes =
           clearBelowBytes ?? (Platform.isAndroid ? androidClearBelowBytes : null),
       _available = availableMemory ?? SystemMemory.availableBytes;

  final _map = <(CacheKind, int), _Entry>{};
  int _bytes = 0;
  int _clock = 0;
  ui.Rect? _focus;

  /// 覆盖率 / 区域条目的附加信息（按区域查找用）：键 → 信息
  final _coverage = <int, CoverageRegion>{};
  final _regions = <int, _RegionMeta>{};

  int get bytes => _bytes;
  int get length => _map.length;

  // ── 统计（测试、性能脚本）──

  final hits = <CacheKind, int>{};
  final misses = <CacheKind, int>{};
  final puts = <CacheKind, int>{};
  int evictions = 0;

  /// 因为内存硬下限被拒绝的 [put] 次数、清空的次数
  int refusedByMemory = 0;
  int clearedByMemory = 0;

  int hitsOf(CacheKind k) => hits[k] ?? 0;
  int missesOf(CacheKind k) => misses[k] ?? 0;
  int putsOf(CacheKind k) => puts[k] ?? 0;

  int bytesOf(CacheKind kind) {
    var n = 0;
    for (final e in _map.values) {
      if (e.kind == kind) n += e.bytes;
    }
    return n;
  }

  int countOf(CacheKind kind) => _map.values.where((e) => e.kind == kind).length;

  /// 视口在输出 L0 像素里的范围：淘汰时先淘汰离它远的 tile。null = 不知道（只按最久没用）
  void setFocus(ui.Rect? outputL0) => _focus = outputL0;

  bool contains(CacheKind kind, int key) => _map.containsKey((kind, key));

  /// [width]×[height] 的图有没有可能放进来（单个条目不超过预算的 [maxEntryFraction]）。算之前先问一下，
  /// 免得算出来又被 [put] 退回
  bool canHold(int width, int height) => width * height * 4 <= budgetBytes * maxEntryFraction;

  /// 命中时返回一份 clone（调用方释放），并记为刚用过。
  ///
  /// [keep]：取用它的这次渲染不是拖动途中的（[CachePriority.normal]）时给。命中的条目和它的来源如果是按
  /// [CachePriority.transient] 存的，提成 [keep]：整图预览的第一帧是草稿、拖滑块时的每一步，都按「下一步就过时」
  /// 存它们算出来的一切，可是其中不随滑块变的那些（整层的修饰结果、`warp` 的结果、蒙版）正是之后正式的渲染要用的。
  /// 不提的话它们一直排在最先淘汰的一档（比不在画的覆盖率还靠前），缓存一满就没了：手机上放大后画一笔，
  /// 整图预览那一遍要把 100 笔修饰重算（松手 → 预览约 1 秒）
  ///
  /// [guest]：取用它的是预先备料的工作（`DocRenderExecutor.prewarmIntermediates`），不是谁在看：记为刚用过，
  /// 但不改任何条目的优先级——预加载的条目还是「没有人看过」，拖动途中的还是拖动途中的
  ui.Image? get(CacheKind kind, int key, {CachePriority? keep, bool guest = false}) {
    final e = _map[(kind, key)];
    if (e == null) {
      misses[kind] = missesOf(kind) + 1;
      return null;
    }
    _touch(e, ++_clock, guest ? null : keep);
    // 预加载的条目有人取用了：之后按平常的条目淘汰。取用它的是另一次预加载、备料时不算（还是没有人看过）
    if (!guest && e.priority == CachePriority.prefetch && keep != CachePriority.prefetch) {
      e.priority = CachePriority.normal;
    }
    hits[kind] = hitsOf(kind) + 1;
    return e.image.clone();
  }

  /// [kind] / [key] 这个条目现在的优先级（测试用）；不在缓存里时为 null
  @visibleForTesting
  CachePriority? priorityOf(CacheKind kind, int key) => _map[(kind, key)]?.priority;

  /// 测试：缓存里现在的图（种类和图本身——是缓存自己的句柄，不要释放）
  @visibleForTesting
  List<(CacheKind, ui.Image)> get debugImages => [for (final e in _map.values) (e.kind, e.image)];

  /// 测试 / 性能脚本：现在的各个条目（种类、键、优先级、输出 L0 里的位置、上一次用过的时刻、字节数；按区域存的
  /// 还有它在层里的矩形 [region]，[forSnapshot]：快照子图放的、当前文档还没有取用过的，见 [putRegion]）
  @visibleForTesting
  List<
    ({
      CacheKind kind,
      int key,
      CachePriority priority,
      ui.Rect? at,
      int lastUse,
      int bytes,
      TileRect? region,
      bool forSnapshot,
    })
  >
  get debugEntries => [
    for (final e in _map.values)
      (
        kind: e.kind,
        key: e.key,
        priority: e.priority,
        at: e.at,
        lastUse: e.lastUse,
        bytes: e.bytes,
        region: _regionMetaOf(e)?.rect,
        forSnapshot: _regionMetaOf(e)?.forSnapshot ?? false,
      ),
  ];

  _RegionMeta? _regionMetaOf(_Entry e) {
    final m = _regions[e.key];
    return m != null && m.kind == e.kind ? m : null;
  }

  /// [kind] 这一类的条目现在各自的优先级（测试用）
  @visibleForTesting
  List<CachePriority> prioritiesOf(CacheKind kind) => [
    for (final e in _map.values)
      if (e.kind == kind) e.priority,
  ];

  /// [kind] 这一类的条目各自的图的尺寸、字节数、优先级、是不是按区域存的（[putRegion]）——性能脚本看缓存里有哪些
  /// 源图的层
  @visibleForTesting
  List<({int width, int height, int bytes, CachePriority priority, bool region})> sizesOf(CacheKind kind) => [
    for (final e in _map.values)
      if (e.kind == kind)
        (
          width: e.image.width,
          height: e.image.height,
          bytes: e.bytes,
          priority: e.priority,
          region: _regions.containsKey(e.key),
        ),
  ];

  /// 记为刚用过（连同它的来源），不取图：调用方手里已经有这份内容了（正显示着的 tile）。[keep] 同 [get]
  void touch(CacheKind kind, int key, {CachePriority? keep}) {
    final e = _map[(kind, key)];
    if (e != null) _touch(e, ++_clock, keep);
  }

  /// 把 [deps] 记成 [entries] 里各个条目的来源（见类的说明）。[deps] 可以包含 [entries] 自己、已经不在缓存里
  /// 的键；同一次渲染放进来的条目共用一份列表
  void link(Iterable<(CacheKind, int)> entries, List<(CacheKind, int)> deps) {
    if (deps.isEmpty) return;
    for (final k in entries) {
      _map[k]?.deps = deps;
    }
  }

  void _touch(_Entry e, int t, [CachePriority? keep]) {
    e.lastUse = t;
    // 拖动途中算的（transient）、预加载的（prefetch）被更正式的渲染取用：它和它的来源提到那一级
    if (keep != null &&
        keep.index > e.priority.index &&
        (e.priority == CachePriority.transient || e.priority == CachePriority.prefetch)) {
      e.priority = keep;
    }
    final deps = e.deps;
    if (deps == null) return;
    for (final k in deps) {
      final d = _map[k];
      if (d != null && d.lastUse != t) _touch(d, t, keep);
    }
  }

  /// 放进 [image]（归缓存所有）。[at]：这个条目在输出 L0 像素里的位置（tile 类的条目给，淘汰时按离视口的
  /// 远近）。同一个键已经有图时保留原来的（内容相同），[image] 被释放。
  /// 返回 false = 没有存（太大，或者内存硬下限不让），[image] 已释放。
  ///
  /// [guest]：预先备料的工作放进来的（`DocRenderExecutor.prewarmIntermediates`：按 [priority] 存，通常是普通
  /// 条目）。和预加载一样是客人（§3.5.28 第 7 条）：**不为它淘汰画笔覆盖率**（不在画的组件的覆盖率排在最先淘汰
  /// 的一档，可重画一次是几百笔），腾不出地方就不存；也不把已有的预加载条目提上来
  bool put(
    CacheKind kind,
    int key,
    ui.Image image, {
    CachePriority priority = CachePriority.normal,
    ui.Rect? at,
    bool guest = false,
  }) {
    final size = _sizeOf(image);
    final k = (kind, key);
    final old = _map[k];
    if (old != null) {
      image.dispose();
      _touch(old, ++_clock);
      // 更高的优先级留下（拖动中算过、松手后又要的那一个不该再当成临时的）
      if (priority.index > old.priority.index && !(guest && old.priority == CachePriority.prefetch)) {
        old.priority = priority;
      }
      return true;
    }
    if (size > budgetBytes * maxEntryFraction) {
      image.dispose();
      return false;
    }
    var limit = budgetBytes;
    final avail = _availableNow();
    if (avail != null) {
      final clearBelow = clearBelowBytes, stopBelow = stopBelowBytes;
      if (clearBelow != null && avail < clearBelow) {
        clear();
        clearedByMemory++;
        refusedByMemory++;
        image.dispose();
        return false;
      }
      // 不再变大：放这一张之前要先腾出同样多。但至少可以长到预算的 1 / [stopFloorShare]（见那里）
      if (stopBelow != null && avail < stopBelow) {
        final floor = budgetBytes ~/ stopFloorShare;
        final now = limit < _bytes ? limit : _bytes;
        limit = now > floor ? now : floor;
      }
    }
    // 预加载的条目只用空着的地方和预加载自己那一份（[prefetchShare]）：超过之后不再为它淘汰看过的内容
    final overShare =
        priority == CachePriority.prefetch && _bytesAt(CachePriority.prefetch) + size > budgetBytes ~/ prefetchShare;
    final isPrefetch = priority == CachePriority.prefetch;
    // 拖动途中的条目在自己那一份（[transientShare]）之内时，让出地方的是别的条目（不动画笔覆盖率）；腾不出来、
    // 或者超过那一份之后，才是它们自己里最久没用的
    final transientRoom =
        priority == CachePriority.transient &&
        _bytesAt(CachePriority.transient) + size <= budgetBytes ~/ transientShare &&
        _makeRoom(size, limit, priority, spare: CachePriority.transient, keepCoverage: true);
    if (!transientRoom &&
        !_makeRoom(
          size,
          limit,
          priority,
          keepHigher: overShare,
          spare: isPrefetch && !overShare ? CachePriority.prefetch : null,
          keepCoverage: isPrefetch || guest,
        )) {
      if ((isPrefetch || guest) && limit >= budgetBytes) {
        refusedPrefetch++;
      } else {
        refusedByMemory++;
      }
      image.dispose();
      return false;
    }
    // 画笔工具指着时留着的检查点（[holdEntries]）：放进来就是最后淘汰的一级
    final kept = _heldEntries.isNotEmpty && _entryHeld(k) ? CachePriority.pinned : priority;
    _map[k] = _Entry(kind, key, image, size, kept, at, ++_clock);
    _bytes += size;
    puts[kind] = putsOf(kind) + 1;
    return true;
  }

  /// 拖动途中的条目（[CachePriority.transient]）加起来不超过预算的几分之一时，放新的不淘汰它们自己，而是照常淘汰
  /// 别的条目里最先该走的（画笔覆盖率除外）；超过之后才轮换它们自己（最久没用的先走）。384 MB 时是 48 MB。
  ///
  /// 为什么要留这一份（阶段 6 子步骤 h 的收尾，手机上量的）：拖动途中算出来的东西里，不随滑块变的中间结果
  /// （`warp` 的结果、蒙版）下一步就要用。它们按「最先淘汰」存，缓存一满，同一批里后放的就把先放的挤掉——留不住
  /// 任何一个。平时看不出来（这些中间结果早就由正式的渲染按普通条目存好了），拖滑块时 tile 改画粗一层
  /// （`ViewportRenderNotifier.dragCoarserTiles`）就露出来了：那一层的中间结果只有拖动途中的渲染算过，每一步都
  /// 从头算（N = 500：一步 0.4–0.7 s，2 s 里只更新 3 次）。留了这一份之后，每一步都用到的中间结果总是「刚用过」，
  /// 轮换掉的是之前各步的最终 tile
  static const int transientShare = 8;

  /// 腾出地方让总量加上 [size] 不超过 [limit]。腾不出来（剩下的都比 [priority] 优先，而且是内存硬下限在限制、
  /// 或者 [keepHigher]）时返回 false；平时的预算下总能腾出来。
  /// [keepHigher]：不为这个新条目淘汰比它优先的旧条目（超出份额的预加载）。
  /// [spare]：先不动这一级的条目，别的腾不出来才动（份额之内的预加载：让出地方的是最久没用的普通条目，
  /// 不是别的预加载条目——否则缓存满了以后预加载的 tile 只能一个换一个，永远只留得下一个）。
  /// [keepCoverage]：不淘汰画笔覆盖率（预加载的条目：覆盖率按 `bulk` 排在最先淘汰的一档，可它是下一笔、下一次
  /// 改蒙版要接着画的底，重画一次几百笔；为了「可能会看」的东西把它挤掉不值——手机 N = 500 放大后预加载一圈，
  /// 覆盖率从 92 MB 掉到 27–54 MB，之后画的第一笔在直方图、蒙版显示、整图预览各自的层上都从头重画）。
  /// 这时可能腾不出来（返回 false）
  bool _makeRoom(
    int size,
    int limit,
    CachePriority priority, {
    bool keepHigher = false,
    CachePriority? spare,
    bool keepCoverage = false,
  }) {
    if (_bytes + size <= limit) return true;
    final order = _map.values.toList()..sort(_evictFirst);
    final hard = limit < budgetBytes || keepHigher;
    for (final pass in spare == null ? const [0] : const [0, 1]) {
      for (final e in order) {
        if (_bytes + size <= limit) break;
        if (!_map.containsKey((e.kind, e.key))) continue; // 上一遍已经淘汰了
        // 内存硬下限下不为了低优先级的新条目淘汰高优先级的旧条目
        if (hard && e.priority.index > priority.index) continue;
        if (pass == 0 && e.priority == spare) continue;
        if (keepCoverage && e.kind == CacheKind.coverage) continue;
        _remove(e);
        evictions++;
      }
    }
    return _bytes + size <= limit || (!hard && !keepCoverage);
  }

  /// 预加载的条目（[CachePriority.prefetch]）加起来不超过预算的几分之一时，放新的可以照常淘汰最久没用的普通条目；
  /// 超过之后只能用空着的地方、或者换掉别的预加载条目（和更低的）。384 MB 时是 48 MB：视口外一圈、前进方向两排的
  /// 最终 tile（每个 1 MB）放得下，源图细一层的层级（2400 万像素 24.5 MB）也放得下。
  /// 不设的话，停在一个地方时预加载每换一处视口就放一圈，慢慢把看过的 tile 都挤走（手机 N = 500：平移回看 38 → 190 ms）
  static const int prefetchShare = 8;

  /// 客人（预加载、备料）因为超出预加载的份额、或者只剩画笔覆盖率可以淘汰，又没有空地方而没有存的次数
  int refusedPrefetch = 0;

  int _bytesAt(CachePriority p) {
    var n = 0;
    for (final e in _map.values) {
      if (e.priority == p) n += e.bytes;
    }
    return n;
  }

  /// 先淘汰的排前面：优先级低的；视口外的中间结果（从最远的起）；其余的按最久没用（同样久时离视口远的先走）
  int _evictFirst(_Entry a, _Entry b) {
    final p = a.priority.index.compareTo(b.priority.index);
    if (p != 0) return p;
    final fa = _farness(a), fb = _farness(b);
    final ia = _farIntermediate(a, fa), ib = _farIntermediate(b, fb);
    if (ia != ib) return ia ? -1 : 1;
    if (ia) {
      final d = fb.compareTo(fa);
      if (d != 0) return d;
    }
    final u = a.lastUse.compareTo(b.lastUse);
    if (u != 0) return u;
    final d = fb.compareTo(fa);
    if (d != 0) return d;
    // 同时用过的（一个条目和它的来源）：后放进来的是结果，先淘汰它——有来源在，重算它最便宜
    return b.seq.compareTo(a.seq);
  }

  /// 视口外的中间结果（`warp` 的结果、蒙版）：平移回去只要最终 tile（一张 1 MB，命中就什么都不用算），它背后的
  /// 中间结果占的是它的好几倍，要到回去之后再改参数才用得上——最先让出它们。
  ///
  /// 视口外的最终 tile 不单列一档，和视口里的、没有位置的条目一起按最久没用：没有位置的条目里有很久不用的
  /// （放大之后整图预览的那一套：整层的修饰结果、蒙版、每改一次参数一张的整图结果），让它们排在刚离开的视口
  /// 的最终 tile 后面的话，192 MB 的预算下平移回去的 tile 留不住（手机上量的：100 笔时第二次平移回看 0.6 秒）
  static bool _farIntermediate(_Entry e, int farness) => farness > 0 && e.kind != CacheKind.finalTile;

  /// 离视口多远：0 = 与视口相交（或者没有位置、不知道视口），否则是距离除以视口的长边，取到 1 / 4
  int _farness(_Entry e) {
    final f = _focus, at = e.at;
    if (f == null || at == null) return 0;
    final dx = at.left > f.right ? at.left - f.right : (f.left > at.right ? f.left - at.right : 0.0);
    final dy = at.top > f.bottom ? at.top - f.bottom : (f.top > at.bottom ? f.top - at.bottom : 0.0);
    final d = dx > dy ? dx : dy;
    if (d <= 0) return 0;
    final unit = (f.width > f.height ? f.width : f.height) / 4;
    return unit <= 0 ? 1 : 1 + (d / unit).floor();
  }

  void _remove(_Entry e) {
    _map.remove((e.kind, e.key));
    _bytes -= e.bytes;
    e.image.dispose();
    if (e.kind == CacheKind.coverage) _coverage.remove(e.key);
    if (_byRegion(e.kind)) _regions.remove(e.key);
  }

  /// 把总量降到 [bytes] 以下（内存紧张时由持有者调用）
  void trimTo(int bytes) => _makeRoom(0, bytes, CachePriority.normal);

  void clear() {
    for (final e in _map.values) {
      e.image.dispose();
    }
    _map.clear();
    _coverage.clear();
    _regions.clear();
    _lineageTotals.clear();
    _activeLineages = const {};
    _holds.clear();
    _holdLast.clear();
    _refLevels.clear();
    _bytes = 0;
  }

  // ── 自动蒙版：参照色取的那一层的字节 ──

  final _refLevels = <int, Uint8List>{};

  /// 留几份 [refLevelBytes]（一份不到 3 MB，不计预算）：当前文档的、规范层不同的快照的，带降噪时拖动途中的另算
  static const refLevelsKept = 4;

  /// 参照色取的那一层（`autoMaskRefLevel`）读回的 RGBA8，按那一层的内容键；没有时为 null
  Uint8List? refLevelBytes(int key) {
    final hit = _refLevels.remove(key);
    if (hit != null) _refLevels[key] = hit;
    return hit;
  }

  void putRefLevelBytes(int key, Uint8List bytes) {
    _refLevels.remove(key);
    _refLevels[key] = bytes;
    if (_refLevels.length > refLevelsKept) _refLevels.remove(_refLevels.keys.first);
  }

  /// 只清一类
  void clearKind(CacheKind kind) {
    for (final e in _map.values.where((e) => e.kind == kind).toList()) {
      _remove(e);
    }
  }

  // ── 画笔覆盖率：按区域存，按内容查 ──

  /// 规范层 [frameKey]（层的身份：尺寸和范围）上缓存着的、组件 [lineage] 的覆盖率区域。哪些能用、怎么拼由
  /// 执行器决定（`_Run._coverageFromCache`）；图用 [get]（[CacheKind.coverage]，[CoverageRegion.key]）取
  List<CoverageRegion> coverageRegions(int frameKey, int lineage) => [
    for (final m in _coverage.values)
      if (m.frameKey == frameKey && m.lineage == lineage) m,
  ];

  /// 同一个矩形的覆盖率留几个版本：最近的 [coverageRecent] 个，加 [coverageAnchors] 个锚点（笔画数是
  /// [coverageAnchorStep] 的倍数的那些）。撤销通常靠蒙版和最终 tile 的条目直接命中；撤销到一个没有渲染过的
  /// 状态时（连着画了几笔、中间的状态没来得及渲染）从这些版本里最长的那个前缀接着画，最多补画
  /// `coverageAnchorStep − 1` 笔
  static const int coverageRecent = 2;
  static const int coverageAnchors = 2;
  static const int coverageAnchorStep = 16;

  /// 存一块覆盖率（[image] 归缓存）：[rect] 上画了 [strokes]（与它相交的笔画，文档顺序）。[key] 是它的内容键。
  /// **同一个组件**（[lineage]）在同一层上被它包住的更小的块随之去掉（以后的查找都会先用这一块）；同一个矩形的
  /// 旧版本只留几个（[coverageRecent]、[coverageAnchors]，加起来不超过预算的 1 / [coverageVersionShare]）。
  /// 别的组件的块不动：几个局部调整各有画笔时，它们的
  /// 覆盖率是同一层上同样的矩形（整图预览都是整幅），按矩形整理的话只留得下两个组件的（第一版是这样，
  /// 给第一个局部调整画一笔要把它的笔画全部重画）。
  ///
  /// [under]：见 [CoverageRegion.under]。
  ///
  /// [total]：这个组件现在一共有多少笔。与上一次见到的不同 ⇒ 用户在画（或撤销）这个组件，它成为「正在画的
  /// 组件」：它的块最后淘汰（[CachePriority.pinned]，下一笔从它接着画），别的组件的块降到 [CachePriority.bulk]
  bool putCoverage(
    int key,
    int frameKey,
    int lineage,
    TileRect rect,
    List<Stroke> strokes,
    ui.Image image, {
    required int total,
    int gate = 0,
    List<int>? refs,
    bool under = false,
  }) {
    final known = _lineageTotals.remove(lineage);
    _lineageTotals[lineage] = total; // 重新放到末尾：最近见过的在后
    if (_lineageTotals.length > 256) _lineageTotals.remove(_lineageTotals.keys.first);
    if (known != null && known != total && !_activeLineages.contains(lineage)) _setActiveLineages({lineage});
    final active = _activeLineages.contains(lineage);
    final ok = put(CacheKind.coverage, key, image, priority: active ? CachePriority.pinned : CachePriority.bulk);
    if (!ok) return false;
    _coverage[key] = CoverageRegion(
      key, frameKey, lineage, rect, List.unmodifiable(strokes), //
      gate: gate, refs: refs, under: under,
    );
    final versions = <_Entry>[];
    _Entry? lower;
    for (final m in _coverage.values.toList()) {
      if (m.frameKey != frameKey || m.lineage != lineage) continue;
      final e = _map[(CacheKind.coverage, m.key)]!;
      if (m.rect == rect) {
        versions.add(e);
      } else if (rect.contains(m.rect)) {
        final keep = m.under && !under && e.lastUse > (lower?.lastUse ?? -1);
        if (!keep) {
          _remove(e);
          continue;
        }
        if (lower != null) _remove(lower);
        lower = e;
      }
    }
    // 同一个矩形的版本：最近用过的在前，超出的去掉（刚放进来的这一个排在最前，总是留着）
    versions.sort((a, b) => b.lastUse.compareTo(a.lastUse));
    final cap = budgetBytes ~/ coverageVersionShare;
    var recent = 0, anchors = 0, bytes = 0;
    for (final e in versions) {
      final n = _coverage[e.key]!.strokes.length;
      final isAnchor = n > 0 && n % coverageAnchorStep == 0;
      var keep = isAnchor ? anchors < coverageAnchors : recent < coverageRecent;
      if (keep && bytes > 0 && bytes + e.bytes > cap) keep = false;
      if (!keep) {
        _remove(e);
        continue;
      }
      bytes += e.bytes;
      isAnchor ? anchors++ : recent++;
    }
    if (active || _holds.isNotEmpty) _capPinned();
    return true;
  }

  /// 同一个矩形的各个版本加起来最多占预算的几分之一（192 MB 时 48 MB，384 MB 时 96 MB）。
  /// 撤销一笔要找到这个组件上一个版本的覆盖率，否则从头重画；2400 万像素、文档带旋转时整图预览的一张是 24.5 MB：
  /// 384 MB 的预算留得下三个版本，192 MB 只留得下最新的一个（两张 49 MB，比 48 MB 多一点）。原来是 1/8，
  /// 384 MB 时也只留得下一个
  static const int coverageVersionShare = 4;

  /// 一块 [rect] 的覆盖率和垫在它下面的一块 [under]（[CoverageRegion.under]）留不留得下：合起来不超过各个版本的上限
  bool keepsUnder(TileRect rect, TileRect under) =>
      4 * (rect.area + under.area) <= budgetBytes ~/ coverageVersionShare;

  /// 各个画笔组件上一次见到的笔画数（[putCoverage] 的 `total`），和正在画的组件：真的在画的那一个，或者选中的
  /// 局部调整的全部画笔组件（[markPainting]）
  final _lineageTotals = <int, int>{};
  Set<int> _activeLineages = const {};

  /// 正在画的组件的块最多占预算的几分之一按 [CachePriority.pinned] 留着（最近用过的优先；超出的按普通条目）。
  /// 它在各层、各处都可以有块（整图预览一张、放大后每平移到一处一块），不设上限会把别的都挤掉
  static const int coveragePinShare = 4;

  /// 把组件 [lineages] 记成「正在画的」：用户选中了它们所在的局部调整，接下来的笔画多半落在它们上面。它们的块
  /// 最后淘汰，别的组件的降到 [CachePriority.bulk]。之后真的在另一个组件上画时，[putCoverage] 照常按笔画数的
  /// 变化改过去。**一个局部调整的几个画笔组件要一起给**：原来一次记一个、后记的顶掉先记的，选中的局部调整有
  /// 几个画笔组件时只钉得住最后一个（阶段 6 审查的收尾，第 10 项 c）
  void markPainting(Iterable<int> lineages) {
    final next = lineages.toSet();
    if (next.length != _activeLineages.length || !next.containsAll(_activeLineages)) _setActiveLineages(next);
  }

  void _setActiveLineages(Set<int> lineages) {
    _activeLineages = lineages;
    for (final m in _coverage.values) {
      if (!lineages.contains(m.lineage)) _map[(CacheKind.coverage, m.key)]?.priority = CachePriority.bulk;
    }
    _capPinned();
  }

  void _capPinned() {
    final held = _heldKeys();
    final mine = <_Entry>[];
    for (final m in _coverage.values) {
      final e = _map[(CacheKind.coverage, m.key)]!;
      if (_activeLineages.contains(m.lineage) || held.contains(m.key)) {
        mine.add(e);
      } else if (e.priority == CachePriority.pinned) {
        // 不是正在画的组件的，也没有被留着，却还钉着：它是被 [holdCoverage] 钉住的，这期间正在画的组件换成了别的
        // （撤销 / 重做落在另一个组件上），现在 hold 撤掉了。它不再归哪条规矩管：按不在画的组件的块算
        e.priority = CachePriority.bulk;
      }
    }
    mine.sort((a, b) => b.lastUse.compareTo(a.lastUse));
    final cap = budgetBytes ~/ coveragePinShare;
    var bytes = 0;
    for (final e in mine) {
      // 画笔工具指着的组件在视口要用的范围上的最新一版：不算进上限（[holdCoverage]）
      if (held.contains(e.key)) {
        e.priority = CachePriority.pinned;
        continue;
      }
      bytes += e.bytes;
      e.priority = bytes <= cap ? CachePriority.pinned : CachePriority.normal;
    }
  }

  // ── 画笔工具指着的组件：视口要用的那一块的最新一版（阶段 7b 第四段，办法 1）──

  /// 留着的范围：槽（视口的效果、蒙版提示各一个）→ 覆盖率层、规范层像素网格上的矩形、组件
  final _holds = <Object, ({int frameKey, TileRect rect, Set<int> lineages})>{};

  /// 每个槽、每个组件现在留着的那一块（键）：范围变了、包住新范围的那一块还没备出来时接着留它（[_heldKeys]）
  final _holdLast = <(Object, int), int>{};

  /// 组件 [lineages]（画笔工具指着的局部调整的画笔组件）在覆盖率层 [frameKey] 上**包住 [rect]**（当前视口要用的
  /// 范围：可见区域，适应窗口时整幅）的块里最近用过的那一版按 [CachePriority.pinned] 留着，**不算进
  /// [coveragePinShare] 的上限**。一个槽、一个组件只留这一块：旧版本、只是与范围相交的块、范围外的块照原来的规矩
  /// （正在画的组件的块，最近用过的优先，合起来不超过四分之一）。
  ///
  /// 范围变了（平移了一步）而包住新范围的那一块还没有备出来时，原来留着的那一块只要还与新范围相交就接着留：刚平移完
  /// 就落笔的那一笔、备新范围的那一块，都从它接着画。新的一块进了缓存就换成新的。
  ///
  /// 原来留的是「与范围相交的每个矩形各自最新的一版」，没有上限：放大后小步平移、每到一处画几笔，每处的块都不同、
  /// 都与现在的范围相交，全部不占线地钉着（一块 10–20 MB）。
  ///
  /// 为什么（7b 第三段的结论）：N = 500 时落笔那一刻手上没有这一块已提交的覆盖率，就要在落笔之后光栅化上百笔（手机上
  /// 几百毫秒，切成多小的块都一样）。手机 384 MB 的预算下 24 MP 整幅的覆盖率约 96 MB，正好碰到四分之一的线，与别的
  /// 钉住的块一起就降成普通条目、被淘汰。让位的是其余所有条目（钉住的条目最后淘汰，见 [_evictFirst]）。单个条目仍不能
  /// 超过 [maxEntryFraction]：更大的（192 MB 档 61 MP 的整幅）根本存不进来，留不住。
  ///
  /// [slot] 再给一次就换掉原来的范围；[releaseCoverageHold] 撤掉
  void holdCoverage(Object slot, {required int frameKey, required TileRect rect, required Iterable<int> lineages}) {
    final set = lineages.toSet();
    _holds[slot] = (frameKey: frameKey, rect: rect, lineages: set);
    _holdLast.removeWhere((k, _) => k.$1 == slot && !set.contains(k.$2));
    _capPinned();
  }

  /// 撤掉 [slot] 的（null = 全部）[holdCoverage]
  void releaseCoverageHold([Object? slot]) {
    if (_holds.isEmpty) return;
    if (slot == null) {
      _holds.clear();
      _holdLast.clear();
    } else if (_holds.remove(slot) == null) {
      return;
    } else {
      _holdLast.removeWhere((k, _) => k.$1 == slot);
    }
    _capPinned();
  }

  /// 测试：[holdCoverage] 现在留着的条目的键
  @visibleForTesting
  Set<int> get debugHeldCoverage => _heldKeys();

  /// [holdCoverage] 现在留着的条目一共多少字节（性能脚本报）
  int get heldCoverageBytes {
    var n = 0;
    for (final k in _heldKeys()) {
      n += _map[(CacheKind.coverage, k)]?.bytes ?? 0;
    }
    return n;
  }

  /// 现在留着的条目：每个槽、每个组件至多一块，见 [holdCoverage]
  Set<int> _heldKeys() {
    if (_holds.isEmpty) return const {};
    final out = <int>{};
    for (final h in _holds.entries) {
      final hold = h.value;
      for (final lineage in hold.lineages) {
        _Entry? best;
        for (final m in _coverage.values) {
          if (m.frameKey != hold.frameKey || m.lineage != lineage || !m.rect.contains(hold.rect)) continue;
          final e = _map[(CacheKind.coverage, m.key)];
          if (e != null && (best == null || e.lastUse > best.lastUse)) best = e;
        }
        final slot = (h.key, lineage);
        if (best != null) {
          _holdLast[slot] = best.key;
          out.add(best.key);
          continue;
        }
        // 包住现在的范围的还没有：原来留着的那一块还在、还与范围相交就接着留
        final last = _holdLast[slot];
        final m = last == null ? null : _coverage[last];
        if (m != null &&
            m.frameKey == hold.frameKey &&
            m.rect.overlaps(hold.rect) &&
            _map.containsKey((CacheKind.coverage, m.key))) {
          out.add(m.key);
        } else {
          _holdLast.remove(slot);
        }
      }
    }
    return out;
  }

  // ── 画笔工具指着时：实时会话各个目标的检查点留着 ──

  /// 留着的条目：槽（视口的效果、蒙版提示各一个）→ 键。记的是键，不是条目：之后才放进来的也算
  final _heldEntries = <Object, Set<(CacheKind, int)>>{};

  /// [keys]（实时会话各个目标的检查点：`warp` 之后的图、别的组件在输出空间的覆盖率）按 [CachePriority.pinned]
  /// 留着，最后淘汰；现在不在缓存里的，放进来时就是这一级。[slot] 再给一次就换掉原来的一组（不再在里面的回到
  /// 普通条目，照常按远近、新旧淘汰）；[releaseEntryHold] 撤掉。
  ///
  /// 为什么：这些条目只在画下一批 tile 时才算「刚用过」，缓存挤的时候排在最久没用的一头；会话重开（每一笔之后、
  /// 视口停稳之后）又只从缓存取，取不到就要在落笔后现算——平板 1800×2880、384 MB：16 个可见 tile 里 8–15 个被淘汰，
  /// 现算 0.5–1.1 s，这期间画面上只有笔迹。**让位的是其余所有条目**（照 [_evictFirst] 的顺序，这一级排在最后）：
  /// 量到的是被 tile 盖住的基层的整层中间结果（整层的修饰结果、源图的层）。会话开着的时候它自己还拿着这些图，
  /// 淘汰缓存里的条目并不省显存。内存硬下限照旧：清空时一起清掉
  void holdEntries(Object slot, Iterable<(CacheKind, int)> keys) {
    final next = keys.toSet();
    final old = _heldEntries[slot];
    if (next.isEmpty) {
      _heldEntries.remove(slot);
    } else {
      _heldEntries[slot] = next;
    }
    for (final k in next) {
      _map[k]?.priority = CachePriority.pinned;
    }
    if (old != null) _unhold(old.difference(next));
  }

  /// 撤掉 [slot] 的（null = 全部）[holdEntries]
  void releaseEntryHold([Object? slot]) {
    if (_heldEntries.isEmpty) return;
    final gone = <(CacheKind, int)>{};
    if (slot == null) {
      for (final s in _heldEntries.values) {
        gone.addAll(s);
      }
      _heldEntries.clear();
    } else {
      gone.addAll(_heldEntries.remove(slot) ?? const {});
    }
    _unhold(gone);
  }

  bool _entryHeld((CacheKind, int) k) => _heldEntries.values.any((s) => s.contains(k));

  /// [keys] 不再由某个槽留着：没有别的槽留着的回到普通条目
  void _unhold(Set<(CacheKind, int)> keys) {
    for (final k in keys) {
      final e = _map[k];
      if (e != null && e.priority == CachePriority.pinned && !_entryHeld(k)) e.priority = CachePriority.normal;
    }
  }

  /// [holdEntries] 留着的条目现在在缓存里的有多少字节（性能脚本报）、键（测试）
  int get heldEntryBytes {
    var n = 0;
    final seen = <(CacheKind, int)>{};
    for (final s in _heldEntries.values) {
      for (final k in s) {
        if (seen.add(k)) n += _map[k]?.bytes ?? 0;
      }
    }
    return n;
  }

  @visibleForTesting
  Set<(CacheKind, int)> get debugHeldEntries => {for (final s in _heldEntries.values) ...s};

  // ── 逐像素的层（降噪后的底图、源图的层、快照的画面）：按区域存，按「包住」查 ──

  static bool _byRegion(CacheKind kind) =>
      kind == CacheKind.denoised || kind == CacheKind.sourceLevel || kind == CacheKind.snapshot;

  /// 内容键为 [layerKey] 的层（整层是一个确定的函数，例如某份源图在某一层上降噪的结果）里包住 [need] 的一块：
  /// 图（调用方释放）和它在层里的矩形。没有时为 null。[keep]、[guest] 同 [get]。
  /// [forSnapshot]：取用它的是恢复历史画面的快照子图；为 false（当前文档取用）时这一块不再算快照子图的（[putRegion]）
  ({ui.Image image, TileRect rect, int key})? findRegion(
    CacheKind kind,
    int layerKey,
    TileRect need, {
    CachePriority? keep,
    bool guest = false,
    bool forSnapshot = false,
  }) {
    final best = _regionOf(kind, layerKey, need);
    if (best == null) {
      misses[kind] = missesOf(kind) + 1;
      return null;
    }
    final image = get(kind, best.key, keep: keep, guest: guest)!;
    if (!forSnapshot) best.forSnapshot = false;
    if (kind == CacheKind.sourceLevel) _capSourceRegions();
    return (image: image, rect: best.rect, key: best.key);
  }

  /// [findRegion] 会取的那一块的键，不取图、不记为用过；没有时为 null
  int? regionKeyOf(CacheKind kind, int layerKey, TileRect need) => _regionOf(kind, layerKey, need)?.key;

  _RegionMeta? _regionOf(CacheKind kind, int layerKey, TileRect need) {
    assert(_byRegion(kind));
    _RegionMeta? best;
    for (final m in _regions.values) {
      if (m.kind != kind || m.layerKey != layerKey || !m.rect.contains(need)) continue;
      if (best == null || m.rect.area < best.rect.area) best = m;
    }
    return best;
  }

  /// 层 [layerKey] 有没有任何一块在缓存里
  bool hasRegionOf(CacheKind kind, int layerKey) =>
      _regions.values.any((m) => m.kind == kind && m.layerKey == layerKey);

  /// 存层 [layerKey] 的一块（[image] 归缓存）。被它包住的旧块随之去掉。[at] 同 [put]。
  ///
  /// [forSnapshot]：放它的是恢复历史画面的快照子图。这样的源图区域（[CacheKind.sourceLevel]；别的种类不记）
  /// 一律 [CachePriority.bulk]、不占 [sourceRegionShare] 那一份（[_capSourceRegions]），直到当前文档取用它
  /// （[findRegion]）；它代替了当前文档的块（同一个键，或者包住了当前文档的旧块）时算当前文档的
  bool putRegion(
    CacheKind kind,
    int key,
    int layerKey,
    TileRect rect,
    ui.Image image, {
    CachePriority priority = CachePriority.normal,
    ui.Rect? at,
    bool guest = false,
    bool forSnapshot = false,
  }) {
    assert(_byRegion(kind));
    final old = _regions[key];
    final ok = put(kind, key, image, priority: priority, at: at, guest: guest);
    if (!ok) return false;
    var mark = forSnapshot && kind == CacheKind.sourceLevel && (old == null || old.kind != kind || old.forSnapshot);
    for (final m in _regions.values.toList()) {
      if (m.key != key && m.kind == kind && m.layerKey == layerKey && rect.contains(m.rect)) {
        if (!m.forSnapshot) mark = false;
        final e = _map[(kind, m.key)];
        if (e != null) _remove(e);
      }
    }
    _regions[key] = _RegionMeta(kind, key, layerKey, rect, forSnapshot: mark);
    if (kind == CacheKind.sourceLevel) _capSourceRegions();
    return true;
  }

  /// 源图的区域（[CacheKind.sourceLevel] 里按区域存的：从内存里的像素上传的块）最多占预算的几分之一按普通条目
  /// 留着；最近用过的优先（最近的一块总是留着），其余的降到 [CachePriority.bulk] 最先淘汰。
  ///
  /// 重新上传一块很便宜（手机上一个视口的区域几十毫秒），占的地方却大（一个视口 10–20 MB），而且视口移走之后
  /// 那一块只有回去改修饰、几何时才用得上。不这样的话平移几次它们就占到预算的三分之一到一半（手机 192 MB 时
  /// 72 MB、384 MB 时 110–180 MB），整图预览用的 `warp` 结果和整层的修饰结果被挤掉——预览被 tile 挡着时
  /// 没有人取用它们——放大后画一笔，预览那一遍要把 100 笔修饰重算（松手 → 预览 0.25 → 1 秒）
  static const int sourceRegionShare = 8;

  void _capSourceRegions() {
    final mine = <_Entry>[];
    for (final m in _regions.values) {
      if (m.kind != CacheKind.sourceLevel) continue;
      final e = _map[(m.kind, m.key)]!;
      // 快照子图放的、当前文档没有用过的：不占这一份
      if (m.forSnapshot) {
        e.priority = CachePriority.bulk;
      } else {
        mine.add(e);
      }
    }
    mine.sort((a, b) => b.lastUse.compareTo(a.lastUse));
    final cap = budgetBytes ~/ sourceRegionShare;
    var bytes = 0;
    for (final e in mine) {
      bytes += e.bytes;
      e.priority = bytes <= cap || identical(e, mine.first) ? CachePriority.normal : CachePriority.bulk;
    }
  }

  // ── 内存硬下限 ──

  int? _lastAvailable;

  /// 上一次读可用内存的时刻（单调时钟，[monotonicNow]；还没有读过时为 null）。不按系统时间记：系统时间往回调
  /// 之后「离上一次读还不到 [memoryCheckInterval]」会一直成立，直到系统时间追上原来的时刻——这段时间里一直用
  /// 旧的读数，内存掉到下限以下也不收紧、不清空（阶段 6 审查的收尾）
  Duration? _lastCheck;

  int? _availableNow() {
    if (stopBelowBytes == null && clearBelowBytes == null) return null;
    final now = monotonicNow();
    final last = _lastCheck;
    if (last == null || now - last >= memoryCheckInterval) {
      _lastCheck = now;
      _lastAvailable = _available();
    }
    return _lastAvailable;
  }

  /// 测试用：下一次 [put] 重新读可用内存
  @visibleForTesting
  void debugForgetMemoryReading() => _lastCheck = null;

  static int _sizeOf(ui.Image img) => img.width * img.height * 4;
}

final class _Entry {
  final CacheKind kind;
  final int key;
  final ui.Image image;
  final int bytes;
  CachePriority priority;
  final ui.Rect? at;
  int lastUse;

  /// 放进来的先后（同一次渲染里中间结果先于用它算出来的结果）
  final int seq;

  /// 它是从哪些条目算出来的（[TileCache.link]）
  List<(CacheKind, int)>? deps;

  _Entry(this.kind, this.key, this.image, this.bytes, this.priority, this.at, this.lastUse) : seq = lastUse;
}

final class _RegionMeta {
  final CacheKind kind;
  final int key;
  final int layerKey;
  final TileRect rect;

  /// 恢复历史画面的快照子图放的、当前文档还没有取用过（[TileCache.putRegion]）
  bool forSnapshot;

  _RegionMeta(this.kind, this.key, this.layerKey, this.rect, {this.forSnapshot = false});
}
