part of 'doc_executor.dart';

/// 把（到目前为止的）一笔放进文档：涂抹中每帧的画面按它算，松手时提交的也是它的结果（同一个函数，所以最后一帧
/// 就是提交后的文档）。要是纯函数：同样的文档、同样的笔画给出内容相同的文档
typedef LiveStrokeApply = EditDocument Function(EditDocument base, Stroke stroke);

/// 实时会话要往上画的一张图：输出层里的一个矩形（一个 tile，或者整层），和落笔时它上面显示的内容
@immutable
class LiveTarget {
  /// 输出层（会话的 LOD）里的像素矩形
  final TileRect rect;

  /// 这块矩形现在显示的图——落笔前那份文档在这里的内容；没有时为 null（还没有渲染出来：会话自己把它画出来）。
  /// 会话另留一份 clone，这一份仍归调用方
  final ui.Image? image;

  /// [image] 的内容键（调用方记着的）。给了就核对：与落笔前的文档在这块矩形上的键不同的图不能当底（它是更早的
  /// 文档的内容），按没有图处理。不给 = 调用方保证它就是这份文档的内容
  final int? key;

  const LiveTarget(this.rect, {this.image, this.key});
}

/// 一块补丁：输出层里 [rect] 那一块的新内容（[image] 就那么大）
class _LivePatch {
  final TileRect rect;
  final ui.Image image;
  const _LivePatch(this.rect, this.image);
}

/// 实时会话这一刻要画面显示的东西（图都是这个对象自己的句柄，用完 [dispose]）。
///
/// 画面上只有**整张的图**：内容变了的目标各一张（补丁已经并进去），画面用它代替原来那张。补丁不单独交给画面——
/// 一小块图单独画出来，缩放显示时与并进整张之后不是同样的像素（mipmap 的网格按各自那张图的原点对齐、边上的
/// 纹素钳边），涂抹中画面上会有一圈矩形的痕迹，松手并进去的那一刻画面还要再变一下
class LiveOverlay {
  /// 内容变了的目标：矩形 → 现在的整张图
  final Map<TileRect, ui.Image> images;

  const LiveOverlay(this.images);

  void dispose() {
    for (final img in images.values) {
      img.dispose();
    }
  }
}

/// [LiveSession.commit] 的结果
class LivePromotion {
  /// 提交后键变了的目标：矩形 → 提交后的图（归调用方）和它的内容键。图已经按这个键放进缓存了（有缓存时）
  final Map<TileRect, ({ui.Image image, int key})> finals;

  /// 这个组件提交后的覆盖率放进缓存时完成（下一笔在它上面接着画）；没有可放的时马上完成
  final Future<void> coverageStored;

  const LivePromotion(this.finals, this.coverageStored);

  void dispose() {
    for (final f in finals.values) {
      f.image.dispose();
    }
  }
}

/// 一个目标在会话里的状态
class _LiveTarget {
  final TileRect rect;

  /// [rect] 外扩锐化的 halo（裁到层内）：检查点盖住的范围
  final TileRect rectH;

  /// 落笔前的文档在这块矩形上的内容键
  final int baseKey;

  _LiveTarget(this.rect, this.rectH, this.baseKey);

  /// 底图：落笔前的内容并上已经定进去的补丁（独立的图）。null = 还没有（要整块画一次）
  ui.Image? underlay;

  /// 现在显示的整张图：[underlay] 盖上还攒着的补丁。null = 就是 [underlay]
  ui.Image? shown;

  /// 这个目标现在的内容不再是调用方给的那一张
  bool changed = false;

  /// [underlay] / [covUnder] 是会话自己整块画出来的（这个目标落笔时没有图），还带着那一次渲染的绘制记录：放进缓存
  /// 之前要另存成独立的图（`rasterizePass` 第 3 条：Skia 上不另存的话它一直留着那条链上的中间纹理）
  bool underlayRaw = false;
  bool covRaw = false;

  ui.Image? get current => shown ?? underlay;

  /// 定下来的格子（比一个 tile 大的目标才有，见 [LiveSession._settle]）：[rect] 按 [LiveSession.kCellEdge] 分成的格子里
  /// 已经另存过的那些，各是这一格现在的内容（独立的图），盖在 [underlay] 上。[covCells]：同样，[rectH] 的格子、
  /// 盖在 [covUnder] 上
  final cells = <TileRect, ui.Image>{};
  final covCells = <TileRect, ui.Image>{};

  /// 检查点：`warp` 之后的图、别的带纹理的组件在输出空间的覆盖率（都盖住 [rectH]）。没有某个组件的 = 那个局部调整
  /// 在这块矩形上处处为 0
  ui.Image? warped;
  final covO = <CoverageWarpNode, ui.Image>{};

  /// 检查点备好了
  bool pinned = false;

  /// 这一笔所在的组件在输出空间的覆盖率（盖住 [rectH]）：落笔前的并上已经并进去的补丁。null 且 [covKnown] =
  /// 落笔前处处为 0（还没有建图）；![covKnown] = 不知道落笔前的（不晋升）
  ui.Image? covUnder;
  bool covKnown = false;

  void dispose() {
    underlay?.dispose();
    shown?.dispose();
    warped?.dispose();
    covUnder?.dispose();
    for (final img in [...covO.values, ...cells.values, ...covCells.values]) {
      img.dispose();
    }
    covO.clear();
    cells.clear();
    covCells.clear();
  }
}

/// 实时会话（阶段 7b，§3.1.7「交互预览 = 最终渲染器」，依据 `docs/plan/spikes/S11.md`）：一笔画笔笔画在涂抹中
/// 逐帧变长，每一帧只重算它改变的那一小块，画面上叠着的就是最终结果；松手时把这些小块并进它们盖住的图，按提交后
/// 的文档的键放进缓存——提交后的渲染全部命中，画面不动。
///
/// **每一帧**（[update]）：
/// 1. 规范空间的脏矩形 = 这一笔上一帧还没定下来的那些点在上一帧和这一帧里的外包之并（[LiveStrokeTracker]）；
/// 2. 它在输出层里的保守外包（凡是读到脏矩形的输出像素都在里面，再外扩锐化的 halo）= 这一帧的**补丁**的矩形；
/// 3. 补丁要读的那一块覆盖率 = 已提交的覆盖率 + 到目前为止的整笔（`StrokeRasterizer.rasterize` 的 `base` +
///    `region`，与覆盖率缓存「接着画」同一个入口），warp 到输出空间；
/// 4. 在补丁的矩形上跑输出空间的节点（调色、各个局部调整、锐化——执行器画 tile 的同一段代码），输入是落笔前备好
///    的检查点里裁出来的那一块（`warp` 之后的图、别的组件在输出空间的覆盖率）和第 3 步的结果。
/// 5. 把补丁并进它盖住的目标（逐字节拷贝），交给画面的是并好的整张图（[LiveOverlay]）。
/// 补丁之外的像素与上一帧逐位相同（第 2 步的外包是保守的），所以每一帧的目标 ≡ 把「文档 + 这一笔的前缀」从头
/// 渲染，逐位。这些 pass 都不等提交（`rasterizePass` 的 `deferred`）：栅格线程把它们排在显示这一帧的前面做完。
///
/// 并的办法：每个目标留一张独立的底图，每帧 = 底图盖上攒着的补丁（[kSettleAfter] 块以内）；攒够了把这一张另存成
/// 新的底图、补丁清空。不在上一帧的结果上接着盖：Skia 上那样每帧的图都带着上一帧的，链越来越长。
///
/// **落笔前备好**（[DocRenderExecutor.beginLive]，可以提前做：选中画笔时）：渲染图、键、各个目标的检查点、这个
/// 组件已提交的覆盖率。图是「落笔前的文档放进一笔探测用的笔画」的图：这一笔落进哪个组件、图的结构会不会因为它
/// 而变（空的画笔组件第一次有了笔画、预设画笔新建了一个局部调整），在这里就知道了。结构会变时调色的抖动等跟着
/// 变，目标上原来的内容整个作废，第一帧把各个目标整块重画；之后照常只画补丁。
///
/// 这一笔不影响这个截断点时（效果是中性的局部调整不在渲染图里）会话是空的：[update] 什么都不出，[commit] 没有
/// 可晋升的。
///
/// 一个会话一个截断点、一个 LOD（视口的效果是一个，蒙版提示是另一个）；视口变了由调用方 [cancel] 之后另开一个。
/// [update] 之间不要重叠（上一次返回之后再调下一次）
final class LiveSession {
  LiveSession._(
    this._ex,
    this._req,
    this._apply,
    this._base,
    this._live,
    this._liveNode,
    this._baseComp,
    this._rebase,
    this._targets,
    this._baseCov,
  ) : _tracker = LiveStrokeTracker(_live.run.canonFrame) {
    DocRenderExecutor.debugLiveSessions++;
  }

  final DocRenderExecutor _ex;

  /// 落笔前的文档的请求
  final DocRenderRequest _req;
  final LiveStrokeApply _apply;

  /// 落笔前的文档：备检查点、取已提交的覆盖率（照常等、照常进缓存）
  final _Prepared _base;

  /// 放进探测笔画之后的文档：每帧执行它的节点（pass 不等提交，什么都不进缓存）
  final _Prepared _live;

  /// 这一笔所在的组件的 `CoverageWarp` 节点；null = 这一笔不影响这个截断点
  final CoverageWarpNode? _liveNode;

  /// 落笔前的文档里收这一笔的组件（新建的组件为 null）
  final BrushComponent? _baseComp;

  /// 放进这一笔之后渲染图的结构变了：目标上原来的内容不能当底
  final bool _rebase;
  final List<_LiveTarget> _targets;

  /// 这个组件已提交的覆盖率：规范层像素网格上 `rect` 那一块（盖住各个目标要读的区域）。null = 没有已提交的笔画，
  /// 或者整块的还在后台画（[_fullCov]）
  ({ui.Image image, TileRect rect})? _baseCov;

  /// 落笔前缓存里没有整块的已提交覆盖率（手机 N = 500 时缓存一直是满的，不在画的组件的覆盖率最先被挤掉）：会话在
  /// 后台用落笔前的文档的执行状态画整块（照常进缓存，[_startFullCoverage]），不挡着备会话、不挡第一帧。画好之前每帧
  /// 在补丁要读的那一小块上现画（[_liveCoverage]）；画好了下一帧换过去（[_fullReady]），两种画法逐位相同
  Future<void>? _fullCov;
  ({ui.Image image, TileRect rect})? _fullReady;

  /// 后台画整块的已提交覆盖率的那一段；null = 不用画（缓存里有、没有已提交的笔画）。调用方可以把调度的那一档留到
  /// 它结束
  Future<void>? get coverageReady => _fullCov;

  final LiveStrokeTracker _tracker;

  /// 还没有定进底图的补丁，和这些帧里这个组件在输出空间的覆盖率（各盖住补丁外扩 halo 的矩形）
  final _patches = <_LivePatch>[];
  final _covPatches = <_LivePatch>[];

  bool _closed = false;
  Future<void> _tail = Future.value();

  /// 最近一次 [update] 的那一笔
  Stroke? _last;

  /// 攒到这么多块补丁就把各个目标现在的图定成新的底图、补丁清空：每帧并一次要把攒着的补丁各画一遍（一块一次
  /// draw），不定的话一笔画几秒就是几百次。定一次在 Skia 上是一次读回（每个碰到的目标一张）
  static const int kSettleAfter = 24;

  /// 测试用：代替 [kSettleAfter]
  @visibleForTesting
  static int? debugSettleAfter;

  /// 比一个 tile 大的目标（整层的基层、蒙版提示的整图）按这么大的格子定，见 [_settle]
  static const int kCellEdge = 512;

  /// 测试用：代替 [kCellEdge]
  @visibleForTesting
  static int? debugCellEdge;

  static int get _cellEdge => debugCellEdge ?? kCellEdge;

  /// [r] 这么大的目标按格子定：一个 tile（连同锐化的 halo）不算
  static bool _byCells(TileRect r) => r.area > (_cellEdge * 5 ~/ 4) * (_cellEdge * 5 ~/ 4);

  /// [r] 按 [kCellEdge] 分成的格子（从它的左上角排起）
  static Iterable<TileRect> _cellsOf(TileRect r) sync* {
    final e = _cellEdge;
    for (var y = r.top; y < r.bottom; y += e) {
      for (var x = r.left; x < r.right; x += e) {
        yield TileRect(x, y, math.min(x + e, r.right), math.min(y + e, r.bottom));
      }
    }
  }

  /// 这一笔影响这个截断点（否则 [update] / [commit] 什么都不做）
  bool get affects => _liveNode != null || _rebase;

  /// 放进这一笔之后渲染图的结构会变（第一帧整块重画各个目标）
  bool get rebases => _rebase;

  /// 各个目标落笔前的内容键（矩形 → 键）
  Map<TileRect, int> get baseKeys => {for (final t in _targets) t.rect: t.baseKey};

  /// 测试 / 性能脚本：出了几帧、一共几块补丁、整块重画了几个目标、把底图定了几次、退回「整个目标」的帧数、
  /// 补丁的像素数之和
  int debugFrames = 0;
  int debugPatches = 0;
  int debugFullTargets = 0;
  int debugSettles = 0;
  int debugFallbacks = 0;
  int debugPatchPixels = 0;

  /// 按格子另存了几格；松手时把几个目标整张另存了一次
  int debugCellSettles = 0;
  int debugWholeDetaches = 0;

  /// 在补丁要读的那一小块上现画已提交覆盖率的次数；后台画好的整块换过来的次数（0 或 1）
  int debugPartialCoverage = 0;
  int debugCoverageSwaps = 0;

  /// 最近一帧的补丁矩形（测试用）
  List<TileRect> debugLastRects = const [];

  _Run get _run => _live.run;
  TileRect get _layer => _run._outputLayer;
  NodeId? get _maskTap => _live.tap.kind == DocTapKind.mask ? _live.tap.local : null;

  // ── 落笔前 ──

  /// [LiveSession] 的检查点：目标 [t] 外扩 halo 的矩形上 `warp` 之后的图、别的组件在输出空间的覆盖率。先从缓存取；
  /// 缺的在落笔前的文档的执行状态上现算（照常等、照常放进缓存）
  static Future<void> _pin(_Prepared base, _Prepared live, CoverageWarpNode? liveNode, _LiveTarget t) async {
    final run = base.run, lrun = live.run;
    final layer = lrun._outputLayer;
    final maskTap = live.tap.kind == DocTapKind.mask ? live.tap.local : null;
    final nodes = live.nodes;
    final maskHasRange = maskTap != null && nodes.any((n) => n is RangeMaskNode && n.local == maskTap);
    final needWarped =
        nodes.any((n) => n is GeometryWarpNode) && (maskTap == null || maskHasRange);
    // 要哪些组件的覆盖率：蒙版显示时只有那一个局部调整的；出效果时去掉处处为 0 的局部调整的。这一笔所在的组件
    // 每帧现算，不在这里
    final wanted = <CoverageWarpNode>[
      for (final n in nodes)
        if (n is CoverageWarpNode &&
            !identical(n, liveNode) &&
            (maskTap == null
                ? (n.local == liveNode?.local || !lrun.maskIsZeroOn(n.local, t.rectH))
                : n.local == maskTap))
          n,
    ];
    // 键按落笔前的文档算：这些东西与这一笔无关，两份文档的键相同
    if (run.checkpoints) {
      if (needWarped) t.warped ??= run.fetch(CacheKind.warped, run.keys.warpedKey(t.rectH));
      for (final n in wanted) {
        final hit = t.covO[n] ?? run.fetch(CacheKind.mask, run.keys.covOKey(n.component, t.rectH));
        if (hit != null) t.covO[n] = hit;
      }
    }
    final missing = [for (final n in wanted) if (!t.covO.containsKey(n)) n];
    if ((needWarped && t.warped == null) || missing.isNotEmpty) {
      final whole = t.rectH == layer;
      final rr = _RectRun(run, t.rectH, whole: whole, needDeveloped: false);
      try {
        if (needWarped && t.warped == null) {
          await run.prepareCanonRegion(base.nodes, [t.rect], layer);
          final warp = base.nodes.whereType<GeometryWarpNode>().first;
          await run.step();
          await rr.exec(warp);
          final img = await detachImage(rr.image!);
          rr.image = null;
          if (run.checkpoints) run.store(CacheKind.warped, run.keys.warpedKey(t.rectH), img.clone(), at: t.rectH);
          t.warped = img;
        }
        for (final n in missing) {
          await run.step();
          await rr.exec(n);
          final img = await detachImage(rr.takeCoverage(n)!);
          if (run.checkpoints) {
            run.store(CacheKind.mask, run.keys.covOKey(n.component, t.rectH), img.clone(), at: t.rectH);
          }
          t.covO[n] = img;
        }
      } finally {
        rr.dispose();
      }
    }
    t.pinned = true;
  }

  // ── 每一帧 ──

  /// 这一笔现在是 [stroke]（上一次的那一笔接着往后加了点）。返回画面要显示的东西（归调用方，用完 `dispose`）；
  /// 与上一次相比没有变化、或者这一笔不影响这个截断点时为 null。会话已经结束（[cancel] / [commit]）时也是 null
  Future<LiveOverlay?> update(Stroke stroke) {
    final done = _tail.then((_) => _update(stroke));
    _tail = done.then<void>((_) {}, onError: (Object _) {});
    return done;
  }

  Future<LiveOverlay?> _update(Stroke stroke) async {
    if (_closed || !affects) return null;
    _last = stroke;
    final run = _run;
    final fresh = [for (final t in _targets) if (t.underlay == null) t];
    // 这一帧规范层上要重画的那一块（整像素，规范层的像素网格）
    final dirty = _liveNode == null ? null : _tracker.advance(stroke);
    if (fresh.isEmpty && dirty == null) return null;
    debugFrames++;
    final rects = <TileRect>[];
    // ① 还没有底图的目标：整块画一次（它就是这个目标现在的内容）
    for (final t in fresh) {
      if (_closed) return null;
      if (!t.pinned) await _pin(_base, _live, _liveNode, t);
      final r = await _renderRect(t.rect, stroke);
      t.underlay = r.image;
      t.underlayRaw = true;
      t.changed = true;
      if (r.covO != null) {
        t.covUnder?.dispose();
        t.covUnder = r.covO;
        t.covKnown = true;
        t.covRaw = true;
      }
      debugFullTargets++;
      rects.add(t.rect);
    }
    // ② 别的目标：脏矩形在输出层里的外包上出补丁，并进它盖住的目标
    final added = <_LivePatch>[];
    if (dirty != null) {
      final ready = [for (final t in _targets) if (!fresh.contains(t)) t];
      final out = ready.isEmpty ? null : _outRectOf(dirty);
      List<TileRect> pieces;
      if (ready.isEmpty) {
        pieces = const [];
      } else if (out == null) {
        // 算不出保守的外包（有点没有原像）：这一帧把各个目标整块重画
        debugFallbacks++;
        pieces = [for (final t in ready) t.rect];
      } else {
        pieces = _piecesFor(out.value, ready);
      }
      for (final p in pieces) {
        if (_closed) return null;
        final r = await _renderRect(p, stroke);
        final patch = _LivePatch(p, r.image);
        _patches.add(patch);
        added.add(patch);
        if (r.covO != null) _covPatches.add(_LivePatch(run.withHalo(_live.nodes, p, _layer), r.covO!));
        debugPatches++;
        debugPatchPixels += p.area;
        rects.add(p);
      }
    }
    // 这一帧的补丁碰到的目标：底图盖上攒着的补丁（这一帧整块画过的不用：它的底图已经是这一帧的内容）
    for (final t in _targets) {
      if (t.underlay == null || fresh.contains(t) || !added.any((p) => p.rect.overlaps(t.rect))) continue;
      final next = await _merge(t.rect, t.underlay, _patches, cells: t.cells);
      t.shown?.dispose();
      t.shown = next;
      t.changed = true;
    }
    debugLastRects = rects;
    if (_patches.length >= (debugSettleAfter ?? kSettleAfter)) await _settle();
    if (_closed) return null;
    return _overlay();
  }

  LiveOverlay _overlay() => LiveOverlay({
    for (final t in _targets)
      if (t.changed && t.current != null) t.rect: t.current!.clone(),
  });

  /// 规范层像素网格上的矩形 [dirty] 被输出层的哪些像素读到：保守的外包（输出层的像素矩形，已经外扩锐化的 halo、
  /// 裁到层内；可以是空的）。算不出来（它的边上有点映不到输出空间）时返回 null。
  ///
  /// 为什么是保守的：输出像素 p 读的是「p 的足迹里各个取样点映到规范层的位置」周围的双线性邻居；没有原像的像素
  /// 覆盖率是 0、不读。输出 → 规范的映射在有原像的范围里是一一的（镜头只在单调区里求逆），它的逆就是
  /// `GeometryChain.toOutput`。所以读到 [dirty] 的像素，取样点都落在「[dirty] 外扩 3 个纹素」之内（双线性的邻居
  /// 1 个，再照执行器算输入区域时留的余量 2 个——那是这个系统里「一个像素可能读到哪里」的口径），它们在这块矩形的
  /// 像里；一个矩形的像的外包由它的边界的像决定。边界上每条边取 13 个点，取样点之间的弯曲按相邻三点的二阶差分
  /// 外扩（与 `WarpGeometry.sampledBounds` 同一个办法；仿射映射时是 0），再留 1 个输出像素（像素的足迹）。
  /// debug 下用执行器算输入区域的那一套（[TileKeyer.coverageInput]，与 shader 同一份算法）反过来核对：外包外面
  /// 紧贴着的一圈像素读的区域都碰不到 [dirty]
  ({TileRect value})? _outRectOf(ui.Rect dirty) {
    final run = _run;
    final frame = run.canonFrame;
    final s = run.lodScale;
    const n = 12;
    final r = dirty.inflate(3);
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    var d2 = 0.0;
    final xs = Float64List(n + 1), ys = Float64List(n + 1);
    for (var edge = 0; edge < 4; edge++) {
      for (var i = 0; i <= n; i++) {
        final t = i / n;
        final (fx, fy) = switch (edge) {
          0 => (t, 0.0),
          1 => (t, 1.0),
          2 => (0.0, t),
          _ => (1.0, t),
        };
        final c = frame.fromPixel(Vec2(r.left + r.width * fx, r.top + r.height * fy));
        final o = run.chain.toOutput(c);
        if (o == null || !o.isFinite) return null;
        xs[i] = o.x / s;
        ys[i] = o.y / s;
        minX = math.min(minX, xs[i]);
        minY = math.min(minY, ys[i]);
        maxX = math.max(maxX, xs[i]);
        maxY = math.max(maxY, ys[i]);
      }
      for (var i = 1; i < n; i++) {
        d2 = math.max(d2, (xs[i - 1] - 2 * xs[i] + xs[i + 1]).abs());
        d2 = math.max(d2, (ys[i - 1] - 2 * ys[i] + ys[i + 1]).abs());
      }
    }
    final slack = 2 * d2 + 1 + 1e-3;
    final core = TileRect.enclosing(
      ui.Rect.fromLTRB(minX - slack, minY - slack, maxX + slack, maxY + slack),
    );
    assert(_debugReadsNothingOutside(core, dirty), '实时补丁的外包 $core 不保守：外面有像素读到脏矩形 $dirty');
    // 锐化把变化再带出去一个 halo
    return (value: core.inflate(run.haloOf(_live.nodes)).intersect(_layer));
  }

  /// [core] 外面紧贴着的一圈像素（各 6 px 宽）读的覆盖率区域都碰不到 [dirty]
  bool _debugReadsNothingOutside(TileRect core, ui.Rect dirty) {
    final run = _run;
    const w = 6;
    final d = TileRect.enclosing(dirty).shift(-run._covBounds.left, -run._covBounds.top);
    final ring = [
      TileRect(core.left - w, core.top - w, core.right + w, core.top),
      TileRect(core.left - w, core.bottom, core.right + w, core.bottom + w),
      TileRect(core.left - w, core.top, core.left, core.bottom),
      TileRect(core.right, core.top, core.right + w, core.bottom),
    ];
    var ok = true;
    for (final strip in ring) {
      final r = strip.intersect(_layer);
      if (r.isEmpty || r == _layer) continue;
      final cin = run.keys.coverageInput(r);
      run.keys.forgetRect(r);
      // 算不出输入区域（有像素没有原像）：没法核对，不算失败
      if (cin != null && cin.overlaps(d)) ok = false;
    }
    return ok;
  }

  /// 输出层的矩形 [out] 分成几块来画。它外扩 halo 之后整个落在备好检查点的范围里时是一块（跨着几个目标也是：
  /// 检查点从几个目标的拼）；否则每个目标里的那一部分各一块
  List<TileRect> _piecesFor(TileRect out, List<_LiveTarget> ready) {
    TileRect? box;
    for (final t in ready) {
      box = box == null ? t.rect : box.expandToInclude(t.rect);
    }
    final p = out.intersect(box!);
    if (p.isEmpty) return const [];
    var rest = [_run.withHalo(_live.nodes, p, _layer)];
    for (final t in ready) {
      rest = [for (final r in rest) ..._Run._subtract(r, t.rectH)];
      if (rest.isEmpty) break;
    }
    if (rest.isEmpty) return [p];
    return [
      for (final t in ready)
        if (!p.intersect(t.rect).isEmpty) p.intersect(t.rect),
    ];
  }

  /// 检查点里 [r] 那一块：从盖住它的各个目标的图里拼（[of] 取每个目标的那一张；没有图的目标那一部分是透明的 =
  /// 覆盖率 0）。正好是某个目标的整张时不拼
  Future<ui.Image> _crop(TileRect r, ui.Image? Function(_LiveTarget t) of) {
    final parts = <(ui.Image, TileRect)>[];
    for (final t in _targets) {
      final img = of(t);
      if (img == null || !t.pinned || !t.rectH.overlaps(r)) continue;
      if (t.rectH == r) return Future.value(img.clone());
      parts.add((img, t.rectH));
    }
    return assembleRegion(r, parts, deferred: true);
  }

  /// 「落笔前的文档 + [stroke]」在输出层的矩形 [p] 上的结果（[p] 外扩 halo 之后要落在备好检查点的范围里），
  /// 以及这一笔所在的组件在输出空间的覆盖率（盖住 [p] 外扩 halo 的矩形；这一笔不影响截断点时为 null）。
  /// 图归调用方。pass 都不等提交
  Future<({ui.Image image, ui.Image? covO})> _renderRect(TileRect p, Stroke stroke) async {
    final run = _run;
    final nodes = _live.nodes, tap = _live.tap;
    final layer = _layer;
    final r = run.withHalo(nodes, p, layer);
    final maskTap = _maskTap;
    final maskHasRange = maskTap != null && nodes.any((n) => n is RangeMaskNode && n.local == maskTap);
    final liveNode = _liveNode;
    ui.Image? liveCovO;
    final rr = _RectRun(
      run,
      r,
      outRect: p,
      whole: r == layer,
      needDeveloped: nodes.any((n) => n is RangeMaskNode),
      maskTap: maskTap,
    );
    try {
      if (liveNode != null) liveCovO = await _liveCoverage(r, stroke);
      // 输入：`warp` 之后的图。蒙版显示又没有明亮度范围时不读它的内容，只要它的尺寸
      if (maskTap == null || maskHasRange) {
        rr.image = await _crop(r, (t) => t.warped);
      } else {
        rr.image = liveCovO!.clone();
      }
      final start = nodes.indexWhere((n) => n is GeometryWarpNode) + 1;
      assert(start > 0);
      for (var i = start; i < nodes.length; i++) {
        final n = nodes[i];
        if (maskTap != null && !run._neededForMask(n, maskTap, maskHasRange)) continue;
        final local = _Run._localOf(n);
        // 别的局部调整在这个矩形上处处为 0：它的节点都不用执行（这一笔所在的那个一定要执行）
        if (local != null && maskTap == null && local != liveNode?.local && run.maskIsZeroOn(local, r)) continue;
        if (n is CoverageWarpNode) {
          rr.putCoverage(n, identical(n, liveNode) ? liveCovO!.clone() : await _crop(r, (t) => t.covO[n]));
          continue;
        }
        await rr.exec(n);
      }
      final out = rr.take(tap);
      assert(out.width == p.width && out.height == p.height);
      final cov = liveCovO;
      liveCovO = null;
      return (image: out, covO: cov);
    } finally {
      liveCovO?.dispose();
      rr.dispose();
      // 这个矩形只用这一次：按矩形记着的东西不留
      run.keys.forgetRect(r);
      run._zeroMemo.removeWhere((k, _) => k.$2 == r);
    }
  }

  /// 这一笔所在的组件在输出层的矩形 [r] 上的覆盖率：[r] 要读的那一块规范层上「已提交的覆盖率 + [stroke]」，
  /// warp 到输出空间
  Future<ui.Image> _liveCoverage(TileRect r, Stroke stroke) async {
    final run = _run;
    final cb = run._covBounds;
    final cin = run.keys.coverageInput(r);
    // 规范层像素网格上要画的那一块（null = 整幅）
    final abs = (cin ?? TileRect(0, 0, cb.width, cb.height)).shift(cb.left, cb.top);
    // 后台画好的整块：从这一帧起换过去
    final ready = _fullReady;
    if (ready != null) {
      _fullReady = null;
      _baseCov?.image.dispose();
      _baseCov = ready;
      debugCoverageSwaps++;
    }
    var base = _baseCov;
    var strokes = [stroke];
    final comp = _baseComp;
    if (comp != null && comp.strokes.isNotEmpty && (base == null || !base.rect.contains(abs))) {
      // 整块的还没有画好（或者笔画到了它的边上，极少）：这一块上把碰到它的已提交笔画和这一笔一起从头画。与「在
      // 整块上接着画这一笔」逐位相同：光栅化器按文档顺序合成，外包碰不到这一块的笔画在这里的贡献恰好是 0
      // （[_Run._coverageOn] 按区域拼缓存的同一个道理）。不等、不进缓存
      strokes = [..._base.run._strokesIn(comp, abs), stroke];
      base = null;
      debugPartialCoverage++;
    }
    final cov = await _ex._raster.rasterize(
      run.canonFrame,
      strokes,
      base: base?.image,
      baseOrigin: base == null ? null : ui.Offset(base.rect.left.toDouble(), base.rect.top.toDouble()),
      region: abs.toRect(),
      deferred: true,
    );
    try {
      return await runGeometryWarp(
        shaders: run.shaders,
        chain: run.chain,
        outputLod: run.k,
        input: cov,
        inputLayer: run._covFrame,
        inputRect: cin,
        outputRect: r,
        mode: WarpMode.coverage,
        supersample: run.supersample,
        debugOutOfBounds: DocRenderExecutor.debugWarpOutOfBounds,
        deferred: true,
      );
    } finally {
      cov.dispose();
    }
  }

  /// 缓存里正好有组件 [c] 在 [need]（规范层像素网格上）上的已提交覆盖率时取出来（一块包住 [need]、它画过的碰到
  /// [need] 的笔画正好是现在碰到 [need] 的那些）：只查表，不光栅化。与 [_Run._coverageFromCache]「一块就够」的
  /// 那条路同样的判断；拼不出整块时为 null（由 [_startFullCoverage] 在后台画）
  static ({ui.Image image, TileRect rect})? _cachedCoverage(_Run run, BrushComponent c, TileRect need) {
    final cache = run.cache;
    if (cache == null || !run.checkpoints) return null;
    final q = run._strokeQueryRect(need);
    bool touches(Stroke s) {
      final b = s.bounds;
      return b != null && b.left <= q.right && b.right >= q.left && b.top <= q.bottom && b.bottom >= q.top;
    }

    final now = [for (final s in run._strokesIn(c, need)) if (touches(s)) s];
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(run.canonFrame)]);
    for (final e in cache.coverageRegions(frameKey, DocRenderExecutor.coverageLineage(c))) {
      if (!e.rect.contains(need)) continue;
      final had = [for (final s in e.strokes) if (touches(s)) s];
      if (had.length != now.length) continue;
      var same = true;
      for (var i = 0; i < had.length && same; i++) {
        same = identical(had[i], now[i]) || had[i].fp == now[i].fp;
      }
      if (!same) continue;
      final img = cache.get(CacheKind.coverage, e.key);
      if (img != null) return (image: img, rect: e.rect);
    }
    return null;
  }

  /// 在后台画这个组件在 [region] 上的整块已提交覆盖率（落笔前的文档的执行状态：照常等、照常进缓存、检查点上照常
  /// 让路和取消），画好了交给下一帧（[_fullReady]）
  void _startFullCoverage(TileRect region) {
    final comp = _baseComp!;
    final brun = _base.run;
    _fullCov = () async {
      try {
        await brun.step();
        final r = await brun._coverageOn(comp, region);
        if (_closed) {
          r.image.dispose();
        } else {
          _fullReady = r;
        }
      } on DocRenderCancelled {
        // 会话不要了
      } catch (e) {
        // 只是换一种画法：画不出来就一直按小块现画
        debugPrint('[LiveSession] committed coverage not prepared: $e');
      }
    }();
  }

  // ── 并进目标 ──

  static final _copy = ui.Paint()
    ..blendMode = ui.BlendMode.src
    ..filterQuality = ui.FilterQuality.none;

  /// [under]（盖住 [underRect]，默认就是 [rect]；null = 透明）上先盖上 [cells]（定下来的格子）、再按先后盖上
  /// [patches]，都只取与 [rect] 相交的部分：逐字节拷贝
  static Future<ui.Image> _merge(
    TileRect rect,
    ui.Image? under,
    List<_LivePatch> patches, {
    TileRect? underRect,
    Map<TileRect, ui.Image> cells = const {},
  }) => drawToImage(
    rect.width,
    rect.height,
    deferred: true,
    (c) {
      if (under != null) {
        final at = underRect ?? rect;
        c.drawImage(under, ui.Offset((at.left - rect.left).toDouble(), (at.top - rect.top).toDouble()), _copy);
      }
      for (final e in cells.entries) {
        final x = e.key.intersect(rect);
        if (x.isEmpty) continue;
        c.drawImageRect(
          e.value,
          x.shift(-e.key.left, -e.key.top).toRect(),
          x.shift(-rect.left, -rect.top).toRect(),
          _copy,
        );
      }
      for (final p in patches) {
        final x = p.rect.intersect(rect);
        if (x.isEmpty) continue;
        c.drawImageRect(
          p.image,
          x.shift(-p.rect.left, -p.rect.top).toRect(),
          x.shift(-rect.left, -rect.top).toRect(),
          _copy,
        );
      }
    },
  );

  /// 把攒着的补丁定下来、清空（连同这个组件在输出空间的覆盖率）。定 = 另存成独立的图（Skia 上它带着底图和各块补丁
  /// 的绘制记录，另存是一次读回，约 6.7 ms / MP；Impeller 上不用）。
  ///
  /// 目标不比一个 tile 大多少时：把它现在的整张图另存成新的底图。**更大的目标（整层的基层、蒙版提示的整图）只另存
  /// 这一批补丁碰到的格子**（[kCellEdge] 见方）：整层每次都读回的话，每攒一批就卡住两三帧（Windows 上适应窗口时量到的：
  /// 基层 + 覆盖率 + 蒙版的两张，一次 20–35 ms）。它的整张图每帧由「底图 + 定下来的格子 + 攒着的补丁」拼出来，松手时
  /// 才整张另存一次（[_wholeTargets]）
  Future<void> _settle() async {
    if (_patches.isEmpty && _covPatches.isEmpty) return;
    debugSettles++;
    final patches = List.of(_patches), cov = List.of(_covPatches);
    for (final t in _targets) {
      if (_byCells(t.rect)) {
        var touched = false;
        for (final cell in _cellsOf(t.rect)) {
          if (!patches.any((p) => p.rect.overlaps(cell))) continue;
          final old = t.cells[cell];
          final next = await detachImage(
            await _merge(cell, old ?? t.underlay, patches, underRect: old == null ? t.rect : cell),
          );
          old?.dispose();
          t.cells[cell] = next;
          debugCellSettles++;
          touched = true;
        }
        if (touched) {
          // 现在的整张图 = 底图 + 格子（与刚才「底图 + 格子 + 补丁」是同样的像素）
          final next = await _merge(t.rect, t.underlay, const [], cells: t.cells);
          t.shown?.dispose();
          t.shown = next;
        }
      } else {
        final shown = t.shown;
        if (shown != null) {
          t.shown = null;
          final next = await detachImage(shown);
          t.underlay?.dispose();
          t.underlay = next;
          t.underlayRaw = false;
        }
      }
      if (!t.covKnown) continue;
      if (_byCells(t.rectH)) {
        for (final cell in _cellsOf(t.rectH)) {
          if (!cov.any((p) => p.rect.overlaps(cell))) continue;
          final old = t.covCells[cell];
          final next = await detachImage(
            await _merge(cell, old ?? t.covUnder, cov, underRect: old == null ? t.rectH : cell),
          );
          old?.dispose();
          t.covCells[cell] = next;
        }
      } else if (cov.any((p) => p.rect.overlaps(t.rectH))) {
        final next = await detachImage(await _merge(t.rectH, t.covUnder, cov));
        t.covUnder?.dispose();
        t.covUnder = next;
        t.covRaw = false;
      }
    }
    // 另存（Skia 上是一次读回）之后才释放：补丁的栅化失败在那里报出来
    for (final p in [...patches, ...cov]) {
      p.image.dispose();
    }
    _patches.removeRange(0, patches.length);
    _covPatches.removeRange(0, cov.length);
  }

  /// 松手：每个目标一张独立的整图（和这个组件在输出空间的覆盖率）——放进缓存的图都得是独立的，从实时会话进缓存的
  /// 图都经过另存。带着格子的目标把「底图 + 格子」另存成一张（整层的目标在这里才读回一次）；会话自己整块画出来、
  /// 之后没有再并过补丁的目标，它的图还带着那一次渲染的绘制记录，也另存
  Future<void> _wholeTargets() async {
    for (final t in _targets) {
      final under = t.underlay;
      if (under != null && t.cells.isNotEmpty) {
        final merged = t.shown ?? await _merge(t.rect, under, const [], cells: t.cells);
        t.shown = null;
        final whole = await detachImage(merged);
        t.underlay = whole;
        under.dispose();
        for (final c in t.cells.values) {
          c.dispose();
        }
        t.cells.clear();
        t.underlayRaw = false;
        debugWholeDetaches++;
      } else if (under != null && t.underlayRaw) {
        t.underlay = null;
        t.underlay = await detachImage(under);
        t.underlayRaw = false;
      }
      final cov = t.covUnder;
      if (t.covCells.isNotEmpty) {
        final whole = await detachImage(await _merge(t.rectH, cov, const [], cells: t.covCells));
        t.covUnder = whole;
        cov?.dispose();
        for (final c in t.covCells.values) {
          c.dispose();
        }
        t.covCells.clear();
        t.covRaw = false;
      } else if (cov != null && t.covRaw) {
        t.covUnder = null;
        t.covUnder = await detachImage(cov);
        t.covRaw = false;
      }
    }
  }

  // ── 结束 ──

  /// 松手：这一笔定了，是 [stroke]（与最近一次 [update] 的点相同；不同、或者还没有 [update] 过时这里先补一帧）。
  /// 把补丁并进目标，按**提交后的文档**（`apply(落笔前的文档, stroke)`）的键放进缓存：各个目标的最终结果、这个
  /// 组件在输出空间的覆盖率、它在规范层的覆盖率。之后渲染提交后的文档，这些目标直接命中。
  ///
  /// 目标上没有被任何补丁盖到、键却变了的（这一笔的外包碰到了它读的区域，像素其实没变）：原来的图按新的键放进去。
  /// 会话随之结束。返回键变了的目标提交后的图和键（图归调用方）
  Future<LivePromotion> commit(Stroke stroke) {
    final done = _tail.then((_) => _commit(stroke));
    _tail = done.then<void>((_) {}, onError: (Object _) {});
    return done;
  }

  Future<LivePromotion> _commit(Stroke stroke) async {
    if (_closed) return LivePromotion(const {}, Future.value());
    try {
      if (!affects) return LivePromotion(const {}, Future.value());
      final last = _last;
      if (last == null || !identical(last, stroke)) {
        (await _update(stroke))?.dispose();
      }
      // 调用方不要了（换了图、预览区销毁了）：不往缓存里放
      bool gone() => _closed || (_req.isCancelled?.call() ?? false);
      if (gone()) return LivePromotion(const {}, Future.value());
      await _settle();
      await _wholeTargets();
      if (gone()) return LivePromotion(const {}, Future.value());
      // 提交后的文档的键：不碰 GPU（调色用的纹理的装载序号与落笔前相同，这一笔不改调色）
      final committed = _apply(_req.document, stroke);
      final spec = _req.purpose.spec;
      final creq = DocRenderRequest(
        document: committed,
        purpose: _req.purpose,
        source: _req.source,
        outputLod: _req.outputLod,
        maskLocal: _req.maskLocal,
        canonicalFrame: _req.canonicalFrame,
        isCancelled: _req.isCancelled,
      );
      final doc = await _ex.resolvePendingSpotHeals(spec.document(committed), _req.source);
      if (gone()) return LivePromotion(const {}, Future.value());
      final pc = _ex._plan(creq, doc, cache: _ex.cache);
      final finals = <TileRect, ({ui.Image image, int key})>{};
      BrushComponent? comp;
      TileRect? region;
      try {
        final assets = _run._devAssets;
        pc.run._devAssets = _DevelopAssets(
          null,
          0,
          null,
          0,
          null,
          lutSerialA: assets?.lutSerialA ?? 0,
          lutSerialB: assets?.lutSerialB ?? 0,
        );
        final crun = pc.run;
        final kind = pc.tap.kind == DocTapKind.mask ? CacheKind.mask : CacheKind.finalTile;
        final node = _liveNode == null
            ? null
            : pc.nodes
                  .whereType<CoverageWarpNode>()
                  .where((n) => n.local == _liveNode.local && n.component.id == _liveNode.component.id)
                  .firstOrNull;
        comp = node?.component as BrushComponent?;
        for (final t in _targets) {
          final under = t.underlay;
          if (under == null) continue;
          final key = crun.keys.finalKey(pc.tap, t.rectH, t.rect);
          if (key != t.baseKey || t.changed) {
            finals[t.rect] = (image: under.clone(), key: key);
            if (crun.checkpoints) {
              crun.store(kind, key, under.clone(), at: t.rect);
              crun.linkOutput(kind, key, pc.nodes, pc.tap, t.rect, _layer);
            }
          }
          // 这个组件在输出空间的覆盖率：提交后的图里用得上它的目标（蒙版显示；出效果时这个局部调整在这里不为 0）
          if (node != null &&
              t.covKnown &&
              crun.checkpoints &&
              (pc.tap.kind == DocTapKind.mask || !crun.maskIsZeroOn(node.local, t.rectH))) {
            var cov = t.covUnder;
            // 落笔前处处为 0、这一笔也没有碰到：一张透明的
            cov ??= t.covUnder = await detachImage(await _merge(t.rectH, null, const []));
            crun.store(CacheKind.mask, crun.keys.covOKey(node.component, t.rectH), cov.clone(), at: t.rectH);
          }
        }
        // 规范层上要留的那一块覆盖率：落笔前备的那一块
        if (comp != null && crun.checkpoints) {
          final cb = crun._covBounds;
          region = _baseCov?.rect ?? _coverageRegion(crun, _targets) ?? cb;
        }
      } catch (_) {
        pc.run.disposeAll();
        for (final f in finals.values) {
          f.image.dispose();
        }
        rethrow;
      }
      // 规范层的覆盖率：在落笔前那一块上补画这一笔、放进缓存（照常等；不挡着画面换上去）
      final c = comp, rg = region;
      final full = _fullCov;
      if (c == null || rg == null) pc.run.disposeAll();
      final stored = c == null || rg == null
          ? Future<void>.value()
          : () async {
              try {
                // 后台的整块还在画：等它（它进了缓存，下面只在它上面补画这一笔）
                if (full != null) await full;
                _ex.cache?.markPainting([DocRenderExecutor.coverageLineage(c)]);
                (await pc.run._coverageOn(c, rg)).image.dispose();
              } on DocRenderCancelled {
                // 调用方不要了
              } catch (e) {
                // 只是预先放好：失败了下一笔照常现画
                debugPrint('[LiveSession] coverage not promoted: $e');
              } finally {
                pc.run.disposeAll();
              }
            }();
      return LivePromotion(finals, stored);
    } finally {
      _close();
    }
  }

  /// 各个目标合起来要读的那一块覆盖率（规范层像素网格上的矩形）；有目标算不出输入区域、或者合起来太大时为 null
  /// （= 整幅）
  static TileRect? _coverageRegion(_Run run, List<_LiveTarget> targets) {
    final cb = run._covBounds;
    TileRect? region;
    for (final t in targets) {
      final r = t.rectH == run._outputLayer ? null : run.keys.coverageInput(t.rectH);
      if (r == null) return null;
      region = region == null ? r : region.expandToInclude(r);
    }
    if (region == null ||
        region.area > kWarpInputMaxPixels ||
        region.width > kWarpInputMaxEdge ||
        region.height > kWarpInputMaxEdge) {
      return null;
    }
    return region.shift(cb.left, cb.top);
  }

  /// 放弃（待定的一笔被放弃、指针取消、视口变了要另开一个）：补丁都丢掉，缓存里什么都没有放。可以重复调用
  void cancel() => _close();

  void _close() {
    if (_closed) return;
    _closed = true;
    DocRenderExecutor.debugLiveSessions--;
    for (final p in [..._patches, ..._covPatches]) {
      p.image.dispose();
    }
    _patches.clear();
    _covPatches.clear();
    for (final t in _targets) {
      t.dispose();
    }
    _baseCov?.image.dispose();
    _baseCov = null;
    _live.run.disposeAll();
    final full = _fullCov;
    if (full == null) {
      _base.run.disposeAll();
    } else {
      // 后台的整块还在用落笔前的执行状态：等它结束（取消了的话在下一个检查点上停）再释放
      full.whenComplete(() {
        _fullReady?.image.dispose();
        _fullReady = null;
        _base.run.disposeAll();
      });
    }
  }
}

/// 两张渲染图（落笔前的、放进一笔之后的）除了这一笔所在的组件的笔画之外是不是相同：节点一一对应，不同的只许是
/// 局部调整 [local] 的组件 [comp] 的覆盖率节点和这个局部调整的蒙版组合（组件的个数、运算、不透明度仍要相同）
bool _liveSameStructure(_Prepared a, _Prepared b, NodeId? local, NodeId? comp) {
  if (a.nodes.length != b.nodes.length) return false;
  if (a.run.developDithers != b.run.developDithers) return false;
  final aa = a.run.applyNodes, ba = b.run.applyNodes;
  if (aa.length != ba.length) return false;
  for (var i = 0; i < aa.length; i++) {
    if (aa[i].id != ba[i].id) return false;
  }
  bool sameShape(MaskComponent x, MaskComponent y) => x.id == y.id && x.op == y.op && x.opacity == y.opacity;
  for (var i = 0; i < a.nodes.length; i++) {
    final x = a.nodes[i], y = b.nodes[i];
    if (x.kind != y.kind || x.id != y.id) return false;
    if (x.fp == y.fp) continue;
    if (x is CoverageRasterNode && y is CoverageRasterNode) {
      if (x.local != local || x.component.id != comp || !sameShape(x.component, y.component)) return false;
    } else if (x is CoverageWarpNode && y is CoverageWarpNode) {
      if (x.local != local || x.component.id != comp || !sameShape(x.component, y.component)) return false;
    } else if (x is MaskComposeNode && y is MaskComposeNode) {
      if (x.local.id != local || x.local.amount != y.local.amount || x.local.invert != y.local.invert) return false;
      if (x.components.length != y.components.length) return false;
      for (var k = 0; k < x.components.length; k++) {
        final cx = x.components[k], cy = y.components[k];
        if (!sameShape(cx, cy)) return false;
        if (cx.id != comp && cx.fp != cy.fp) return false;
      }
    } else {
      return false;
    }
  }
  return true;
}
