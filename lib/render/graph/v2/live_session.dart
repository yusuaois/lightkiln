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

/// 已提交的覆盖率的一块（[LiveSession._baseCov]）。`tail`：已提交、这张图里还没有的末尾几笔（松手之后还在存回去的），
/// 每帧在图上先接着画它们
typedef _CovBase = ({ui.Image image, TileRect rect, TileRect valid, List<Stroke> tail});

/// 正在画的一块已提交覆盖率：哪个规范层（frame 的键）、哪个组件（`coverageLineage`）、哪一块；画完（或者没画成）时
/// `done` 完成
typedef _DrawingBlock = ({int frame, int lineage, TileRect block, Future<void> done});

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

  /// 真实结果这一帧出不来（落笔要用的东西还没备好，见 [LiveSession.prepare]）：画面显示这一笔的笔迹
  final bool pending;

  const LiveOverlay(this.images, {this.pending = false});

  /// [pending] 的那一个（没有图）
  static const notReady = LiveOverlay({}, pending: true);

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

  /// false = 会话的结果没有按提交后的文档的键交出来（请求的属性、快照的 LUT 与开会话时对不上，[LiveSession.commit]）：
  /// [finals] 是空的，而提交后的内容与落笔前不同——调用方手里这一笔的最后一帧要留到正常的渲染出来。
  /// true 而 [finals] 是空的：这一笔没有改变任何目标的内容
  final bool promoted;

  const LivePromotion(this.finals, this.coverageStored, {this.promoted = true});

  void dispose() {
    for (final f in finals.values) {
      f.image.dispose();
    }
  }
}

/// 一批还没有查过栅格化失败的图（[LiveSession._stage]）
class _Unverified {
  /// 留下来的图：会话的目标拿着；之后被换下来的在更晚的一批的 [inputs] 里（各批按先后查，查这一批时它们都还活着）
  final List<ui.Image> kept;

  /// 画进 [kept]、已经没有人拿着的图（补丁、换下来的底图 / 格子）：查过之后释放
  final List<ui.Image> inputs;

  /// 这一批不等着做的那一次核对（`verifyDeferredPasses`；[LiveSession._verifyLater]）。当场查的那条路上没有
  Future<Object?>? check;

  _Unverified(this.kept, this.inputs);
}

/// 规范层里一块合成好的图（实时会话给修饰笔画备的检查点，`_Run.canonImageCached` / `canonImage`）：层里 [rect]
/// 那一块上「底图 + 选中的单元」，或者就是底图的一块。[key]：它在缓存里的条目（不知道、不在缓存里时为 null）
class _CanonImage {
  final ui.Image image;
  final TileRect rect;
  final (CacheKind, int)? key;
  const _CanonImage(this.image, this.rect, this.key);

  _CanonImage clone() => _CanonImage(image.clone(), rect, key);
}

/// 修复类的一笔（到目前为止的整笔）最近一次算出来的结果（`_Run.liveHealPatch`）：它的整个覆盖率矩形 [rect]
/// （规范层的像素）上「这一笔之前的内容 + 这一笔」，和求出来的两张膜（目标的、源的；没有求过时是空的）
class _HealPatch {
  /// 算它时的那一笔
  final Stroke stroke;
  final TileRect rect;
  final ui.Image image;
  final List<ui.Image> membranes;

  /// [image] 就是冷渲染里这一笔的单元的补丁（`RetouchUnit.key` 的内容），[membranes] 就是它的膜：可以按提交后的键
  /// 放进缓存。false：层不透明度 < 1（[image] 是混合之后的内容）、现拼过段输入
  final bool asUnit;

  const _HealPatch(this.stroke, this.rect, this.image, this.membranes, {required this.asUnit});

  _HealPatch clone() => _HealPatch(stroke, rect, image.clone(), [for (final m in membranes) m.clone()], asUnit: asUnit);

  void dispose() {
    image.dispose();
    for (final m in membranes) {
      m.dispose();
    }
  }
}

/// 实时会话里一笔**修饰笔画**（仿制、历史画笔、修复）用的东西（阶段 7c）：它落在哪一层、与这一层已有的笔画是什么
/// 关系，和规范空间的检查点。
///
/// 这一笔总是追加在最后一个渲染的修饰层的末尾（`EditDocument.appendRetouchStroke`），所以落笔前的计划里的单元都排在
/// 它前面，只有这一层末尾的混合补丁（层不透明度 < 1）排在它后面。
///
/// **检查点**（只从缓存取，缺的由 `LiveSession.prepareAhead` 现算；都是规范层里合成好的一块图）：
/// - [before]：各个目标合起来读的那一块（[region]）上这一笔之前的内容——底图 + 除了这一层的混合补丁之外的全部单元；
/// - [src]：仿制读的那一侧（[region] 按偏移平移的那一块）上同样的内容。离得近时并在 [region] 里、就是 [before]
///   （[srcRegion] 为 null）；
/// - [snap]：历史画笔的快照在 [region] 上的内容。
/// 下游不要 `warp` 之后的检查点（每帧从规范层这一小块 warp 起），只要别的局部调整在输出空间的覆盖率（照 7b）
class _LiveRetouch {
  _LiveRetouch._(
    this.base,
    this.live,
    this.rt,
    this.layerId,
    this.opacity,
    this.plan,
    this.region,
    this.srcRegion,
    this.snapshotId,
    this.snapDoc,
    this.snapPlan,
    this.lastSegTargets,
    this.lastSegRects,
    this.lastStage,
    this.hasLayerUnits,
    this.hasMixUnits,
  );

  /// 规范层的那一块在各个目标读的范围外面各多留这么多像素：补丁的矩形读的区域是按它自己算的（`TileKeyer.canonInput`，
  /// 带余量、向外取整），可以比「目标读的区域」多出一两个像素
  static const int kMargin = 8;

  final _Prepared base;
  final _Prepared live;
  final RetouchToolRuntime rt;

  /// 这一笔所在的修饰层、它的不透明度
  final NodeId layerId;
  final double opacity;

  /// 落笔前的文档的计划（没有修饰段时是空的）
  final RetouchPlan plan;

  /// 备好的那一块、源那一侧另备的一块。修复的一笔走出去时会扩（[cover]）；[region0] 是开会话时的那一块
  TileRect region;
  TileRect? srcRegion;
  late TileRect region0;
  TileRect? srcRegion0;

  /// 修复类：到目前为止的整笔最近一次算出来的补丁和膜（`LiveSession` 每次更新换一次；归这里）
  _HealPatch? heal;

  /// 仿制、历史画笔：这一笔已经定下来的那些块折好的结果（归这里）。修复的膜是整笔求的，每次更新整笔重算，不用它
  StrokeFold? fold;

  /// [cover] 把备好的范围扩到包住这一笔时，在它要的范围外面各多留这么多像素（之后的几次更新不用再扩）
  static const int kGrow = 128;

  /// 历史画笔：快照的 id、它的子文档（规范空间的节点）和计划
  final NodeId? snapshotId;
  final ({EditDocument doc, List<DocNode> prefix})? snapDoc;
  final RetouchPlan? snapPlan;

  /// 这一层最后一段里已有笔画的目标（C 像素，`retouchTargetBounds`：依赖分段的那条判断用）、它们的单元在规范层上
  /// 的像素矩形、这一段的段号
  final List<ui.Rect> lastSegTargets;
  final List<TileRect> lastSegRects;
  final int? lastStage;

  /// 这一层在落笔前的计划里有没有笔画单元、有没有混合补丁
  final bool hasLayerUnits;
  final bool hasMixUnits;

  _CanonImage? before, src, snap;

  bool _notMix(RetouchUnit u) => !(u.isMix && u.layer == layerId);

  /// 这一笔之前的内容：这一层末尾的混合补丁不算（没有时就是全部单元，键也就是「全部单元」的那个）
  bool Function(RetouchUnit u)? get beforeFilter => hasMixUnits ? _notMix : null;

  /// 与这一层的上一段同段时的段输入：再去掉上一段的笔画单元
  bool srcJoin(RetouchUnit u) => _notMix(u) && !(u.layer == layerId && !u.isMix && u.stage == lastStage);

  /// 层输入：更早的层的单元
  bool otherLayers(RetouchUnit u) => u.layer != layerId;

  bool get pinned => before != null && (srcRegion == null || src != null) && (snapDoc == null || snap != null);

  /// 检查点在缓存里的条目（画笔工具指着时由调用方让缓存留着）
  List<(CacheKind, int)> get keys => [?before?.key, ?src?.key, ?snap?.key];

  static _LiveRetouch create(
    _Prepared base,
    _Prepared live,
    RetouchLayer layer,
    RetouchStroke probe,
    RetouchToolRuntime rt,
    List<_LiveTarget> targets, {
    double reach = 0,
  }) {
    final brun = base.run, lrun = live.run;
    final frame = brun.canonFrame;
    final whole = brun._canonLayer;
    // [reach]（C 像素，`DocRenderExecutor.beginLive` 的 `retouchReach`）：这一笔的覆盖率矩形伸到它的点外面的宽度
    final reachPx = reach <= 0
        ? 0
        : (reach * math.max(frame.width / frame.extent.width, frame.height / frame.extent.height)).ceil();
    // 各个目标合起来读的那一块（与按 tile 渲染算规范层区域同一个办法；算不出来、太大时是整层——整层放不进一张纹理
    // 时仍是那一块）
    TileRect? x;
    for (final t in targets) {
      final r = lrun.keys.canonInput(t.rectH);
      if (r == null) {
        x = whole;
        break;
      }
      x = x == null ? r : x.expandToInclude(r);
    }
    if (x == null || (_Run._canonTooLarge(x) && brun._canonFits(whole))) x = whole;
    x = x.inflate(kMargin + reachPx).intersect(whole);
    final (region, srcRegion) = _regionsFor(rt, probe, x, frame);
    final plan = brun.plan ?? brun._planFor(brun.doc, brun._prefixNodes);
    final strokeUnits = [for (final u in plan.units) if (u.layer == layer.id && !u.isMix) u];
    final lastStage = strokeUnits.isEmpty ? null : strokeUnits.last.stage;
    RetouchSegmentNode? lastSeg;
    for (final n in base.nodes) {
      if (n is RetouchSegmentNode && n.layer.id == layer.id) lastSeg = n;
    }
    final snapId = switch (probe.data) {
      HistoryToolData(:final snapshotId?) => snapshotId,
      _ => null,
    };
    final snapDoc = snapId == null ? null : lrun._snapshotDoc(lrun.doc, snapId);
    return _LiveRetouch._(
      base,
      live,
      rt,
      layer.id,
      layer.opacity,
      plan,
      region,
      srcRegion,
      snapId,
      snapDoc,
      snapDoc == null ? null : brun._planFor(snapDoc.doc, snapDoc.prefix),
      [if (lastSeg != null) for (final st in lastSeg.strokes) retouchTargetBounds(st)],
      [for (final u in strokeUnits) if (u.stage == lastStage) u.rect],
      lastStage,
      strokeUnits.isNotEmpty,
      plan.units.any((u) => u.isMix && u.layer == layer.id),
    )
      ..region0 = region
      ..srcRegion0 = srcRegion;
  }

  /// 要备的那一块 [x] 和这一笔读的那一侧：离得近就并成一块（多出来不到一半），否则另备一块。修复读的是「目标和
  /// 平移到源的同一形状」的外包（`HealToolRuntime.readPixels`），所以另备的那一块包着 [x]
  static (TileRect, TileRect?) _regionsFor(RetouchToolRuntime rt, RetouchStroke s, TileRect x, RasterFrame frame) {
    final read = rt.readPixels(s, x, frame);
    if (read == null || x.contains(read)) return (x, null);
    final both = x.expandToInclude(read);
    return both.area <= x.area + x.area ~/ 2 ? (both, null) : (x, read);
  }

  /// 修复：备好的范围包不包得住这一笔 [rs] 的整个覆盖率矩形 [cov] 和它读的那一块
  bool covers(TileRect cov, RetouchStroke rs) {
    final b = before;
    if (b == null || !b.rect.contains(cov)) return false;
    final read = rt.readPixels(rs, cov, base.run.canonFrame);
    return read == null || (src ?? b).rect.contains(read);
  }

  /// 修复：备好的范围包不住这一笔的覆盖率矩形 [cov] 或它读的那一块时（笔尖走到了目标的边上、落笔前估的笔的大小
  /// 偏小）把它扩到包得住（外加 [kGrow]，裁到层内），检查点照常现算、照常进缓存。返回扩了没有
  Future<bool> cover(TileRect cov, RetouchStroke rs) async {
    if (covers(cov, rs)) return false;
    final brun = base.run;
    final x = region.expandToInclude(cov.inflate(kGrow)).intersect(brun._canonLayer);
    final (r, s) = _regionsFor(rt, rs, x, brun.canonFrame);
    region = r;
    srcRegion = s;
    before?.image.dispose();
    src?.image.dispose();
    before = src = null;
    await pinCompute();
    return true;
  }

  /// 检查点从缓存取（不碰 GPU）；返回是不是都在手上了
  bool pinCached() {
    final brun = base.run;
    final denoise = brun._denoiseNode;
    before ??= brun.canonImageCached(plan, denoise, region, beforeFilter);
    final sr = srcRegion;
    if (sr != null) src ??= brun.canonImageCached(plan, denoise, sr, beforeFilter);
    final sd = snapDoc;
    if (sd != null) {
      snap ??= brun.canonImageCached(snapPlan!, sd.prefix.whereType<DocDenoiseNode>().firstOrNull, region, null);
    }
    return pinned;
  }

  /// 缺的检查点现算（照常等、照常进缓存）。返回最后算出来的一张（没有现算时为 null）
  Future<ui.Image?> pinCompute() async {
    if (pinCached()) return null;
    final brun = base.run, lrun = live.run;
    ui.Image? last;
    try {
      if (before == null) {
        await brun.step();
        last = (before = await brun.canonImage(
          brun.doc,
          brun._prefixNodes,
          plan,
          region,
          beforeFilter,
          wholeLayer: brun.wholeCanon,
        )).image;
      }
      final sr = srcRegion;
      if (sr != null && src == null) {
        await brun.step();
        last = (src = await brun.canonImage(brun.doc, brun._prefixNodes, plan, sr, beforeFilter)).image;
      }
      final sd = snapDoc;
      if (sd != null && snap == null) {
        await brun.step();
        final id = snapshotId!;
        last = (snap = await brun.canonImage(
          sd.doc,
          sd.prefix,
          snapPlan!,
          region,
          null,
          wholeLayer: () async => (await lrun._snapshot(id))!.clone(),
        )).image;
      }
    } finally {
      brun.dropWholeLayerLeftovers();
      lrun.dropWholeLayerLeftovers();
    }
    return last;
  }

  /// 检查点另拷一份（松手之后在后台把规范空间那一侧存回去时用：会话自己的那一份随会话释放）
  _LiveRetouch detached() => _LiveRetouch._(
      base,
      live,
      rt,
      layerId,
      opacity,
      plan,
      region,
      srcRegion,
      snapshotId,
      snapDoc,
      snapPlan,
      lastSegTargets,
      lastSegRects,
      lastStage,
      hasLayerUnits,
      hasMixUnits,
    )
    ..region0 = region0
    ..srcRegion0 = srcRegion0
    ..before = before?.clone()
    ..src = src?.clone()
    ..snap = snap?.clone()
    ..heal = heal?.clone();

  void dispose() {
    fold?.dispose();
    before?.image.dispose();
    src?.image.dispose();
    snap?.image.dispose();
    heal?.dispose();
    before = src = snap = null;
    heal = null;
  }
}

/// 涂抹中的一笔修饰写到了带颜色门的画笔笔画（自动蒙版）附近：那些笔画读的像素、参照色跟着变，落笔前备好的覆盖率不再
/// 对。[LiveSession.update] 抛出它，这一笔余下的部分不出实时结果，松手之后照常渲染
class LiveGateTouched implements Exception {
  const LiveGateTouched();
  @override
  String toString() => 'LiveGateTouched';
}

/// 实时会话里画进**带颜色门的画笔组件**（自动蒙版）的一笔用的东西。
///
/// 检查点有两样（只从缓存取，缺的由 `LiveSession.prepareAhead` 现算）；画笔的一笔不改规范层，整笔都用它们：
/// - [guide]：导向图，规范层在 [region] 上的内容，宽照片的收成 8 位。每帧整张绑给光栅化器，不裁；
/// - 参照色取的那一层的 RGBA8（[_Run._refLevelBytes]，记在 [run] 上）。
/// 每帧给这一笔新加的点取参照色（[refsOf]）
class _LiveGate {
  _LiveGate(this.run, this.tolerance, this.cover) : region = _regionOf(run, cover);

  /// 落笔前的文档的执行状态
  final _Run run;
  final double tolerance;

  /// 每帧画的、从已提交的覆盖率里备的块都落在这里面（规范层的像素网格，可以伸到层外）
  TileRect cover;

  /// 画 [cover] 要读规范层的哪一块，向外对齐到 [kAlign]：效果和蒙版提示的两个会话多半是同一块
  TileRect region;

  static const int kAlign = 256;

  static TileRect _regionOf(_Run run, TileRect cover) {
    int down(int v) => (v / kAlign).floor() * kAlign;
    int up(int v) => (v / kAlign).ceil() * kAlign;
    return TileKeyer.gateGuideOn(
      TileRect(down(cover.left), down(cover.top), up(cover.right), up(cover.bottom)),
      run.canonFrame.width,
      run.canonFrame.height,
    );
  }

  _CanonImage? guide;

  bool get pinned => guide != null && run._refBytes != null;

  late final RetouchPlan _plan = run.plan ?? run._planFor(run.doc, run._prefixNodes);

  Future<void> _keep(_CanonImage g) async {
    guide = run.wide ? _CanonImage(await run._to8Bit(g.image), g.rect, g.key) : g;
  }

  /// 从缓存取；返回是不是都在手上了
  Future<bool> pinCached() async {
    run._cachedRefLevelBytes;
    if (guide == null) {
      final g = run.canonImageCached(_plan, run._denoiseNode, region, null);
      if (g != null) await _keep(g);
    }
    return pinned;
  }

  /// 缺的现算（照常等、照常进缓存）。返回现算出来的导向图（没有现算时为 null）
  Future<ui.Image?> pinCompute() async {
    if (await pinCached()) return null;
    await run._refLevelBytes();
    if (guide != null) return null;
    await run.step();
    try {
      await _keep(
        await run.canonImage(run.doc, run._prefixNodes, _plan, region, null, wholeLayer: run.wholeCanon),
      );
    } finally {
      run.dropWholeLayerLeftovers();
    }
    return guide!.image;
  }

  /// 要画的比 [cover] 大：扩到包住 [rect]，导向图重新备
  Future<void> extend(TileRect rect) async {
    cover = cover.expandToInclude(rect);
    region = _regionOf(run, cover);
    guide?.image.dispose();
    guide = null;
    await pinCompute();
  }

  StrokePoints? _points;
  Uint8List _refs = Uint8List(0);

  /// 这一笔到目前为止的点是 [points]：各个点的参照色。开头与上一次位置相同的那些点沿用，只取后面的
  Uint8List refsOf(StrokePoints points) {
    final had = _points;
    if (identical(points, had)) return _refs;
    var same = 0;
    if (had != null) {
      final a = had.xy, b = points.xy;
      final n = math.min(had.length, points.length);
      while (same < n && a[2 * same] == b[2 * same] && a[2 * same + 1] == b[2 * same + 1]) {
        same++;
      }
    }
    _points = points;
    run.ex.debugRefPoints += points.length - same;
    return _refs = strokeRefColors(
      points,
      run._refFrame,
      run._refBytes!,
      head: Uint8List.sublistView(_refs, 0, same * 3),
    );
  }

  /// 画 [tail]（已提交的末尾几笔）和涂抹中的一笔 [live]（参照色是 [refs]）用的门
  Future<StrokeGate> gateFor(List<Stroke> tail, Stroke? live, Uint8List? refs) async {
    final committed = tail.isEmpty ? const <Stroke, Uint8List>{} : await run._refsOf(tail);
    final g = guide!;
    return StrokeGate(
      guide: g.image,
      guideRect: g.rect.toRect(),
      layerRect: run._canonLayer.toRect(),
      tolerance: tolerance,
      refsOf: (s) => identical(s, live) ? refs! : committed[s]!,
    );
  }

  /// 导向图借给 [to]：它画带门的覆盖率时不现拼
  void lendGuide(_Run to) {
    final g = guide;
    if (g != null) to.keepGateGuide(g.image.clone(), g.rect);
  }

  /// 松手：导向图和这一笔 [committed] 的参照色交给提交后的文档的执行状态 [to]，它补画这一笔时不现拼、不读回
  void handTo(_Run to, Stroke committed) {
    lendGuide(to);
    if (run._refBytes == null || to._refLevelKey != run._refLevelKey) return;
    _StrokeRefs.put(committed, to.keys.refKey(committed), refsOf(committed.points));
  }

  void dispose() {
    guide?.image.dispose();
    guide = null;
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

  /// 检查点：恢复历史画面要的快照的画面（按局部调整的 id）——缓存里包住要的范围的那一条，连同它在输出层里的
  /// 矩形。这一笔画进去的那个局部调整的盖住 [rectH]；别的只盖住蒙版可能不为 0 的范围，处处为 0 的没有。
  /// [snapKeys]：它们在缓存里的键
  final snaps = <NodeId, ({ui.Image image, TileRect rect})>{};
  final snapKeys = <NodeId, int>{};

  /// 最近一次 [LiveSession._pin] 现算出来的快照的画面（[snaps] 里的一张）
  ui.Image? snapComputed;

  /// 检查点备好了
  bool pinned = false;

  /// 检查点在缓存里的键（[LiveSession._pin] 记的；没有缓存时是空的）
  List<(CacheKind, int)> keys = const [];

  /// 这一笔所在的组件在输出空间的覆盖率（盖住 [rectH]）：落笔前的并上已经并进去的补丁。null 且 [covKnown] =
  /// 落笔前处处为 0（还没有建图）；![covKnown] = 不知道落笔前的（不晋升）
  ui.Image? covUnder;
  bool covKnown = false;

  /// 可以重复调用（会话结束时放一次，结束时还在备的检查点备完之后再放一次）
  void dispose() {
    underlay?.dispose();
    shown?.dispose();
    warped?.dispose();
    covUnder?.dispose();
    underlay = shown = warped = covUnder = null;
    for (final img in [...covO.values, ...cells.values, ...covCells.values, for (final s in snaps.values) s.image]) {
      img.dispose();
    }
    snaps.clear();
    snapComputed = null;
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
    this._covRegion,
    this._props,
    this._retouch,
    this._gate,
    this._probed,
  ) : _tracker = LiveStrokeTracker(_live.run.canonFrame) {
    DocRenderExecutor.debugLiveSessions++;
    if (_live.run._snapshotIds.isNotEmpty) _live.run.liveSnapshot = _snapshotFor;
    final have = _baseCov;
    if (have != null) _usedCov.add(have.valid);
  }

  final DocRenderExecutor _ex;

  /// 落笔前的文档的请求
  final DocRenderRequest _req;
  final LiveStrokeApply _apply;

  /// 落笔前的文档：备检查点、取已提交的覆盖率（照常等、照常进缓存）
  final _Prepared _base;

  /// 放进探测笔画之后的文档：每帧执行它的节点（pass 不等提交，什么都不进缓存）
  final _Prepared _live;

  /// 这一笔所在的组件的 `CoverageWarp` 节点；null = 这一笔不是局部调整的画笔笔画，或者不影响这个截断点
  final CoverageWarpNode? _liveNode;

  /// 这一笔是修饰笔画（仿制、历史画笔，阶段 7c）时它用的东西；null = 不是，或者不影响这个截断点（那一层关着、
  /// 蒙版显示又不读图像……）。与 [_liveNode] 至多有一个
  final _LiveRetouch? _retouch;

  /// 这一笔所在的组件带颜色门（自动蒙版）时它用的东西；null = 不带
  final _LiveGate? _gate;

  /// 落笔前的文档放进探测笔画之后的那一份（[_live] 渲染的就是它）
  final EditDocument _probed;

  /// 落笔前的文档里收这一笔的组件（新建的组件为 null）
  final BrushComponent? _baseComp;

  /// 放进这一笔之后渲染图的结构变了：目标上原来的内容不能当底
  final bool _rebase;
  final List<_LiveTarget> _targets;

  /// 这个组件已提交的覆盖率，每帧在它上面接着画这一笔：规范层像素网格上 `rect` 那一块的图，在 `valid` 之内是
  /// 已提交的笔画的结果（`valid` ⊆ `rect`；缓存里取出来的图可以比核对过的范围大）。null = 没有已提交的笔画，或者
  /// 还没有取（[_committedCoverageFor]）。
  ///
  /// 来源（7b 后半段 a 的后续）：落笔前缓存里有整块的（空闲时的备料 `prewarmCoverage` 画的，或者上一笔晋升时存回去
  /// 的）就用整块；没有时在**笔尖周围一块有界的区域**上把碰到它的已提交笔画画一次（[_tipBlock]，照常进缓存），
  /// 笔画走出这一块时再备下一块。涂抹期间不在后台画整幅
  _CovBase? _baseCov;

  /// 各个目标合起来要读的那一块（规范层像素网格；整幅时是 `_covBounds`）：整块的已提交覆盖率指的是它
  final TileRect? _covRegion;

  /// 开会话时请求里影响像素的属性（[_Run.pixelProps]，落笔前的文档的那个执行状态的）：会话的检查点、每帧的补丁都是
  /// 按它算的。**晋升用的请求属性 = 开会话时的；对不上就不晋升**（[_commit]）
  final ({int sourceKey, bool fullSource, int denoiseMode, bool transient, int k, int salt}) _props;

  /// 测试：松手时请求的属性与开会话时的对不上、没有晋升的次数（所有会话合计）
  @visibleForTesting
  static int debugUnpromoted = 0;

  /// 这一笔用过的已提交覆盖率的范围（各块的 `valid`）：松手时在这些范围上补画这一笔、按提交后的笔画存回去
  final _usedCov = <TileRect>[];

  final LiveStrokeTracker _tracker;

  /// 这一笔（局部画笔）已经定下来的那些块折好的结果（[_liveCoverage]）。只有这一笔自己，和已提交的覆盖率无关：
  /// [_baseCov] 换了一块时不用动它
  StrokeFold? _fold;

  /// 测试：折好的部分现在留着几张图
  @visibleForTesting
  int get debugFoldImages => (_fold ?? _retouch?.fold)?.debugImages ?? 0;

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

  /// 性能脚本（7b 第六段 b 的分项测量）：按格子定的目标（整层的基层、蒙版提示的整图）涂抹中不拼整图、不交给画面，
  /// 量「每帧拼整图 + 换整图上屏」合起来的代价。**开着时涂抹中的画面不对**（松手照常），只给测量用
  static bool debugNoAssemble = false;

  /// 性能脚本：涂抹中每帧拼整图（按格子定的目标）的次数和像素数（所有会话合计）
  static int debugAssembles = 0;
  static int debugAssemblePixels = 0;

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
  bool get affects => _liveNode != null || _rebase || _retouch != null;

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

  /// 颜色门的导向图备好的范围不够大、扩开重备了几次
  int debugGuideExtends = 0;

  /// 按格子另存了几格；松手时把几个目标整张另存了一次
  int debugCellSettles = 0;
  int debugWholeDetaches = 0;

  /// 已提交的覆盖率：在笔尖周围备了几块、各用了多少毫秒（那一帧多出来的时间）；从缓存里取到现成的几次（落笔前的
  /// 那一次不算）
  int debugTipBlocks = 0;
  final debugTipBlockMs = <double>[];
  int debugCoverageHits = 0;

  /// 笔尖周围那一块在脏区域外面各留这么多（规范层像素），再向外对齐到 [kTipAlign]
  static const int kTipMargin = 384;
  static const int kTipAlign = 128;

  /// 测试 / 性能脚本：代替 [kTipMargin]、[kTipAlign]
  static int? debugTipMargin;
  static int? debugTipAlign;

  /// 最近一帧的补丁矩形（测试用）
  List<TileRect> debugLastRects = const [];

  _Run get _run => _live.run;
  TileRect get _layer => _run._outputLayer;
  NodeId? get _maskTap => _live.tap.kind == DocTapKind.mask ? _live.tap.local : null;

  // ── 落笔前 ──

  /// 检查点里要不要 `warp` 之后的图：蒙版显示又没有明亮度范围时不读它
  static bool _needsWarped(_Prepared live) {
    final maskTap = live.tap.kind == DocTapKind.mask ? live.tap.local : null;
    final nodes = live.nodes;
    final maskHasRange = maskTap != null && nodes.any((n) => n is RangeMaskNode && n.local == maskTap);
    return nodes.any((n) => n is GeometryWarpNode) && (maskTap == null || maskHasRange);
  }

  /// 目标 [t] 的检查点里要哪些组件的覆盖率：蒙版显示时只有那一个局部调整的；出效果时去掉处处为 0 的局部调整的。
  /// 这一笔所在的组件每帧现算，不在里面
  static List<CoverageWarpNode> _wantedCoverage(_Prepared live, CoverageWarpNode? liveNode, _LiveTarget t) {
    final maskTap = live.tap.kind == DocTapKind.mask ? live.tap.local : null;
    return [
      for (final n in live.nodes)
        if (n is CoverageWarpNode &&
            !identical(n, liveNode) &&
            (maskTap == null
                ? (n.local == liveNode?.local || !live.run.maskIsZeroOn(n.local, t.rectH))
                : n.local == maskTap))
          n,
    ];
  }

  /// 目标 [t] 的检查点里要哪些快照的画面：（恢复历史画面的局部调整、快照、要盖住的范围）。这一笔画进去的那个
  /// 局部调整要整个 [_LiveTarget.rectH]（这一笔画到哪里都要读）；别的只要蒙版可能不为 0 的范围，处处为 0 的不要。
  /// 蒙版显示不读快照的画面
  static List<({NodeId local, NodeId snapshot, TileRect need})> _wantedSnapshots(
    _Prepared live,
    CoverageWarpNode? liveNode,
    _LiveTarget t,
  ) {
    final run = live.run;
    if (run._snapshotIds.isEmpty) return const [];
    return [
      for (final n in live.nodes)
        if (n is HistoryApplyNode)
          if (n.local.id == liveNode?.local)
            (local: n.local.id, snapshot: n.snapshotId, need: t.rectH)
          else if (!run.maskIsZeroOn(n.local.id, t.rectH))
            if (run._historyBounds(n.local.id, t.rectH) case final need?)
              (local: n.local.id, snapshot: n.snapshotId, need: need),
    ];
  }

  /// [LiveSession] 的检查点：目标 [t] 外扩 halo 的矩形上 `warp` 之后的图、别的组件在输出空间的覆盖率，恢复历史画面
  /// 要的快照的画面（[_wantedSnapshots]）。先从缓存取；缺的现算（照常等、照常放进缓存）：前两样在落笔前的文档的
  /// 执行状态上，快照的画面在 [snapRun] 上（放进探测笔画之后的文档：这一笔新建的恢复历史画面、新写进去的快照都
  /// 在里面）
  ///
  /// [cacheOnly]：只从缓存取；缺的不现算，目标留着没备好（开会话时：平移之后 tile 都还没画出来，现算就是一整批
  /// tile 的活，会话开出来之前一帧都出不了。缺的由后台的备料现算，这期间画面显示笔迹，7b 第四段）
  ///
  /// [canonReady]：规范层里这个目标要读的那一块已经由调用方备好了（几个目标合起来的一块，[_pinMissing]）
  ///
  /// 返回 true = 现算了东西（[base] 的执行状态里留下了这一次用过的图，见 [_dropPrepLeftovers]）
  static Future<bool> _pin(
    _Prepared base,
    _Prepared live,
    CoverageWarpNode? liveNode,
    _LiveTarget t, {
    bool cacheOnly = false,
    bool canonReady = false,
    bool liveWarp = false,
    _Run? snapRun,
  }) async {
    final run = base.run;
    final lrun = live.run;
    final layer = lrun._outputLayer;
    // [liveWarp]：这一笔是修饰笔画——`warp` 之后的图每帧从规范层现算，检查点里不要它
    final needWarped = !liveWarp && _needsWarped(live);
    final wanted = _wantedCoverage(live, liveNode, t);
    final snaps = _wantedSnapshots(live, liveNode, t);
    t.snapComputed = null;
    // 键按落笔前的文档算：这些东西与这一笔无关，两份文档的键相同。快照的画面：现算时存的那一条的键，加上取到的
    // 那一条的（包住要的范围的一条可以更大）
    void setKeys() {
      if (!run.checkpoints) return;
      t.keys = [
        if (needWarped) (CacheKind.warped, run.keys.warpedKey(t.rectH)),
        for (final n in wanted) (CacheKind.mask, run.keys.covOKey(n.component, t.rectH)),
        for (final s in snaps)
          (CacheKind.snapshot, _Run.snapshotRegionKey(lrun.keys.snapshotLayerKey(s.snapshot), s.need)),
        for (final k in t.snapKeys.values) (CacheKind.snapshot, k),
      ];
    }

    setKeys();
    if (run.checkpoints) {
      if (needWarped) t.warped ??= run.fetch(CacheKind.warped, run.keys.warpedKey(t.rectH));
      for (final n in wanted) {
        final hit = t.covO[n] ?? run.fetch(CacheKind.mask, run.keys.covOKey(n.component, t.rectH));
        if (hit != null) t.covO[n] = hit;
      }
      for (final s in snaps) {
        if (t.snaps.containsKey(s.local)) continue;
        final hit = lrun.cachedSnapshotRegion(s.snapshot, s.need);
        if (hit == null) continue;
        t.snaps[s.local] = (image: hit.image, rect: hit.rect);
        t.snapKeys[s.local] = hit.key;
      }
      setKeys();
    }
    final missing = [for (final n in wanted) if (!t.covO.containsKey(n)) n];
    final missingSnaps = [for (final s in snaps) if (!t.snaps.containsKey(s.local)) s];
    if (cacheOnly && ((needWarped && t.warped == null) || missing.isNotEmpty || missingSnaps.isNotEmpty)) return false;
    var computed = false;
    if ((needWarped && t.warped == null) || missing.isNotEmpty) {
      computed = true;
      final whole = t.rectH == layer;
      final rr = _RectRun(run, t.rectH, whole: whole, needDeveloped: false);
      try {
        if (needWarped && t.warped == null) {
          if (!canonReady) await run.prepareCanonRegion(base.nodes, [t.rect], layer);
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
    // 快照的画面排在后面：子图在比 [t.rectH] 小的矩形上算时，键相同的 `warp` 结果、组件覆盖率从上面备好的那两样裁
    for (final s in missingSnaps) {
      await run.step();
      final got = await snapRun!.computeSnapshotRegion(s.snapshot, s.need, host: t.rectH);
      t.snaps[s.local] = (image: got.image, rect: got.rect);
      final key = got.key;
      if (key != null) t.snapKeys[s.local] = key;
      t.snapComputed = got.image;
      computed = true;
    }
    if (missingSnaps.isNotEmpty) setKeys();
    t.pinned = true;
    return computed;
  }

  /// 现算快照的画面用的执行状态：放进探测笔画之后的文档，照常等、照常往缓存里放（每帧用的那一个不等提交、
  /// 不存）。要现算时才建，留到会话结束
  Future<_Run> _snapshotRun() => _snapPrep ??= () async {
    try {
      final p = await _ex._prepare(
        DocRenderRequest(
          document: _probed,
          purpose: _req.purpose,
          source: _live.run.source,
          outputLod: _req.outputLod,
          maskLocal: _req.maskLocal,
          canonicalFrame: _req.canonicalFrame,
          debugOutputLod: _req.debugOutputLod,
          isCancelled: _req.isCancelled,
          transient: _req.transient,
          pause: _req.pause,
        ),
        cache: _ex.cache,
      );
      if (_released) {
        p.run.disposeAll();
        throw const DocRenderCancelled();
      }
      p.run.heldBySession();
      _snapshotLutsChanged = p.run._subsKey != _run._subsKey;
      return _snapRun = p.run;
    } catch (_) {
      _snapPrep = null;
      rethrow;
    }
  }();

  Future<_Run>? _snapPrep;
  _Run? _snapRun;

  /// 会话开出来之后快照的调色用的 LUT 重新装载过：现算的快照的画面用的是新的内容，晋升的键却按每帧用的执行状态的
  /// 装载序号算（[_Run.adoptLutSerials]），两边对不上——这一笔不晋升
  bool _snapshotLutsChanged = false;

  /// 每帧执行恢复历史画面的节点时要的快照的画面：从各个目标拿着的检查点里取 [need] 那一块（[_Run.liveSnapshot]）。
  /// 没有检查点盖住的地方是透明的：那里蒙版处处为 0，不读它
  Future<ui.Image> _snapshotFor(HistoryApplyNode n, TileRect need) {
    final parts = <(ui.Image, TileRect)>[];
    for (final t in _targets) {
      final s = t.snaps[n.local.id];
      if (s == null || !t.pinned || !s.rect.overlaps(need)) continue;
      if (s.rect == need) return Future.value(s.image.clone());
      if (s.rect.contains(need)) {
        parts
          ..clear()
          ..add((s.image, s.rect));
        break;
      }
      parts.add((s.image, s.rect));
    }
    return assembleRegion(need, parts, deferred: true);
  }

  /// 各个目标的检查点都备完之后：落笔前的文档的那个执行状态里只属于这一次备料的图放掉——现算 `warp` 时的规范层
  /// 区域、别的组件在规范层的覆盖率（[_Run._covMemo]）、快照的区域。它们算出来的检查点已经在各个目标上、在缓存里
  /// 了；这个执行状态留到会话结束，留在它里面的图不算在缓存的预算里（一个目标一份，手机上可见 9 个 tile、平板 16 个）。
  /// 整批备完才放，不是一个目标放一次：读整幅覆盖率的几个目标合用备忘里的那一份
  void _dropPrepLeftovers() {
    _base.run.endBatch();
    _snapRun?.endBatch();
  }

  /// 检查点还没备好的目标一起备（落笔前的备料、落笔后的备料、等着出一帧的 [_update] 共用）。先各自从缓存取；还缺
  /// 的合成一批算：规范层里它们合起来要读的那一块只拼一次，每个局部调整的画笔覆盖率在它们合起来要读的区域上只
  /// 光栅化一次（`_Run.groupCoverage`）。一个目标一块地备，一笔要在它碰到的每个目标的区域里各画一次——平板上
  /// 16 个目标缺 8 个时落笔后现算 1.1 s，画的笔数是合起来画的三四倍。结果与一个一个备逐位相同：覆盖率的每一块
  /// 只由与它相交的笔画决定，`warp` 按层的像素取样（按 tile 渲染靠的就是这两条）。
  ///
  /// 返回最后算出来的一张检查点（会话拿着的那一份；没有现算时为 null）
  Future<ui.Image?> _pinMissing() async {
    final lr = _retouch;
    final liveWarp = lr != null;
    final missing = <_LiveTarget>[];
    for (final t in _targets) {
      if (t.pinned) continue;
      await _pin(_base, _live, _liveNode, t, cacheOnly: true, liveWarp: liveWarp);
      if (!t.pinned) missing.add(t);
    }
    ui.Image? last;
    if (missing.isNotEmpty && !_closed) {
      final run = _base.run;
      _Run? snapRun;
      if (missing.any((t) => _wantedSnapshots(_live, _liveNode, t).any((s) => !t.snaps.containsKey(s.local)))) {
        snapRun = await _snapshotRun();
      }
      var canonReady = false;
      if (missing.length > 1 && run.checkpoints) {
        final byLocal = <NodeId, List<TileRect>>{};
        for (final t in missing) {
          for (final n in _wantedCoverage(_live, _liveNode, t)) {
            if (n.component is BrushComponent && !t.covO.containsKey(n)) (byLocal[n.local] ??= []).add(t.rectH);
          }
        }
        byLocal.forEach(run.groupCoverage);
        final warp = !liveWarp && _needsWarped(_live)
            ? [for (final t in missing) if (t.warped == null) t.rect]
            : const <TileRect>[];
        // 合起来的那一块要分批备（整层放不进一张纹理）时不合：各备各的
        if (warp.length > 1 && run.canonBatches(_base.nodes, warp, (r) => r, _layer).length == 1) {
          await run.step();
          await run.prepareCanonRegion(_base.nodes, warp, _layer);
          canonReady = true;
        }
      }
      try {
        for (final t in missing) {
          if (_closed) break;
          if (await _pin(_base, _live, _liveNode, t, canonReady: canonReady, liveWarp: liveWarp, snapRun: snapRun)) {
            last = t.snapComputed ?? t.warped ?? t.covO.values.lastOrNull ?? last;
          }
        }
      } finally {
        _dropPrepLeftovers();
      }
    }
    // 修饰笔画：规范空间的检查点。上一笔松手之后存回去的那一张（[_storeCanon]）多半就是要的：先等它
    if (lr != null && !lr.pinned && !_closed) {
      final pending = _storing[_ex];
      if (pending != null) await pending;
      if (!_closed) last = await lr.pinCompute() ?? last;
    }
    final gate = _gate;
    if (gate != null && !gate.pinned && !_closed) last = await gate.pinCompute() ?? last;
    return last;
  }

  /// 各个目标的检查点在缓存里的键（没有缓存、这一笔不影响这个截断点时是空的）：画笔工具指着时调用方让缓存留着
  /// 它们（`TileCache.holdEntries`）——会话重开时只从缓存取
  List<(CacheKind, int)> get checkpointKeys => [
    for (final t in _targets) ...t.keys,
    ...?_retouch?.keys,
    ?_gate?.guide?.key,
  ];

  /// 落笔的第一帧要用的检查点还有没备上的（各个目标的；修饰笔画、带颜色门的画笔另有规范空间的）：[prepareAhead]
  /// 有活要做
  bool get needsPrepare => affects && _unpinned;

  bool get _unpinned =>
      _targets.any((t) => !t.pinned) || !(_retouch?.pinned ?? true) || !(_gate?.pinned ?? true);

  /// 测试 / 性能脚本：检查点还没备好的目标有几个、一共几个目标
  int get debugUnpinnedTargets => affects ? _targets.where((t) => !t.pinned).length : 0;

  /// 测试 / 性能脚本：这一笔是修饰笔画时，规范空间的检查点备好了没有（不是修饰笔画时为 null）；那几张图一共多少
  /// 像素、各自在规范层里的矩形
  bool? get debugCanonPinned => _retouch?.pinned;
  List<TileRect> get debugCanonRects => [
    for (final c in [_retouch?.before, _retouch?.src, _retouch?.snap])
      if (c != null) c.rect,
  ];
  int get debugTargets => _targets.length;

  /// 测试 / 性能脚本：修饰笔画的规范空间检查点要备的范围（各个目标读的那一块，和这一笔读的那一侧另备的一块）
  List<TileRect> get debugCanonPlanned => [?_retouch?.region, ?_retouch?.srcRegion];

  // ── 每一帧 ──

  /// 这一笔现在是 [stroke]（上一次的那一笔接着往后加了点）。返回画面要显示的东西（归调用方，用完 `dispose`）；
  /// 与上一次相比没有变化、或者这一笔不影响这个截断点时为 null。会话已经结束（[cancel] / [commit]）时也是 null
  Future<LiveOverlay?> update(Stroke stroke) {
    final done = _tail.then(
      (_) => _whileOpen(() async {
        try {
          return await _update(stroke);
        } on DocRenderCancelled {
          // 途中被放弃（[cancel]）：不是错误，这一帧不出东西
          if (_closed) return null;
          rethrow;
        } on ui.PictureRasterizationException catch (e) {
          _failure ??= e;
          rethrow;
        }
      }),
    );
    _tail = done.then<void>((_) {}, onError: (Object _) {});
    return done;
  }

  // ── 进行中的调用与放弃 ──

  /// 正在进行的调用（[update] / [commit] / [prepare] 的函数体）有几个还没有返回
  int _inFlight = 0;

  /// [body] 是会话的一次调用：它返回之前会话的东西（执行状态、各个目标、补丁、手头的覆盖率）都留着。[cancel] 是
  /// 同步的，这时 [body] 可以正停在某个 await 上，醒来之后还要用执行状态、往目标上放刚算出来的图——当场放掉的话，
  /// 那些图没有人释放，[_settle] 还会用到已经释放的图。所以 [_close] 只置标志，这里等最后一个调用返回才 [_release]
  Future<T> _whileOpen<T>(Future<T> Function() body) async {
    _inFlight++;
    try {
      return await body();
    } finally {
      _inFlight--;
      if (_closed && _inFlight == 0) _release();
    }
  }

  Future<LiveOverlay?> _update(Stroke stroke, {bool force = false}) async {
    if (_closed || !affects) return null;
    final failure = _failure;
    if (failure != null) throw failure;
    _last = stroke;
    // 笔迹兜底（7b 第四段）：还没出过真实结果，而落笔要用的东西（已提交的覆盖率、各个目标的检查点）没有备好：
    // 不等，交出「没备好」，由画面显示笔迹，调用方在那一帧之后叫 [prepare]。备好之后的那一帧把到目前为止的整笔画一遍。
    // 出过一次真实结果之后走到这里的都等到出来为止：不想等的调用方先问 [readyForNext]
    if (!_realShown && !force && !debugWaitForCoverage && !readyFor(stroke)) {
      _resync = true;
      debugPendingFrames++;
      if (!_prepareClock.isRunning && debugPrepareMs == null) _prepareClock.start();
      return LiveOverlay.notReady;
    }
    final run = _run;
    // 走到这里还有目标没备好检查点（松手时补帧、测试里等着出一帧）：这里备。落笔前的备料正在做的话先等它——两边
    // 用的是同一个执行状态
    while (_preparing != null) {
      await _preparing;
      if (_closed) return null;
    }
    // 正在画的那一个目标的底图：同一个执行状态，等它画完（见到 [_last] 就不再往下画）
    if (_drawingUnderlay case final drawing?) {
      await drawing;
      if (_closed) return null;
    }
    if (_unpinned) {
      // 也登记成正在备的：这期间来的 [prepare]、[prepareAhead] 等同一次。错从这里出去，等着的不带错
      final pinned = Completer<void>();
      _preparing = pinned.future;
      try {
        await _pinMissing();
      } finally {
        _preparing = null;
        pinned.complete();
      }
      if (_closed) return null;
    }
    if (_touchesGated(stroke)) {
      debugGateTouches++;
      throw const LiveGateTouched();
    }
    final fresh = [for (final t in _targets) if (t.underlay == null) t];
    // 这一帧规范层上要重画的那一块（整像素，规范层的像素网格）
    final ui.Rect? dirty;
    if (lags) {
      // 修复：到目前为止的整笔重算一次（膜跟着整条边界变），要重画的是它的整个覆盖率矩形——上一次的在它里面
      dirty = await _healAdvance(_retouch!, stroke);
      if (_closed) return null;
    } else {
      dirty = _withMixGrowth(
        _liveNode == null && _retouch == null ? null : _tracker.advance(stroke, all: _resync),
        stroke,
      );
    }
    _resync = false;
    _realShown = true;
    if (fresh.isEmpty && dirty == null) return null;
    debugFrames++;
    final hook = debugBeforeRender;
    if (hook != null) await hook();
    final rects = <TileRect>[];
    // ① 还没有底图的目标：整块画一次（它就是这个目标现在的内容）
    for (final t in fresh) {
      if (_closed) return null;
      await _drawUnderlay(t, stroke);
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
      if (_byCells(t.rect)) {
        if (debugNoAssemble) continue;
        debugAssembles++;
        debugAssemblePixels += t.rect.area;
      }
      final next = await _merge(t.rect, t.underlay, _patches, cells: t.cells);
      t.shown?.dispose();
      t.shown = next;
      t.changed = true;
    }
    debugLastRects = rects;
    if (_patches.length >= (debugSettleAfter ?? kSettleAfter)) await _settle();
    if (_closed) return null;
    _stageFrameInputs();
    _prepareFailed = false;
    return _overlay();
  }

  /// 文档里带颜色门的画笔组件，这一笔是修饰笔画时才要
  late final List<BrushComponent> _gatedBrushes = [
    if (_retouch != null)
      for (final n in _base.nodes)
        if (n is CoverageRasterNode && n.gate != null) n.component,
  ];

  /// [_touchesGated] 外扩几个参照层的纹素：那一层上一个修饰单元的矩形比笔画的外包大一两个像素的取整和抗锯齿边
  static const int kGateReach = 4;

  /// 测试：代替上面那个数（很小的负数 = 怎么画都算碰不到）
  @visibleForTesting
  static int? debugGateReach;

  /// 进程里抛过几次 [LiveGateTouched]
  @visibleForTesting
  static int debugGateTouches = 0;

  /// 修饰笔画 [stroke]（到目前为止的整笔）写到的地方碰不碰得到带颜色门的画笔笔画。碰不到的，它们读的规范层像素、各点
  /// 落到的参照层纹素都没有被写到，落笔前备好的覆盖率照样对。按外包判，只会多判成碰到
  bool _touchesGated(Stroke stroke) {
    if (_gatedBrushes.isEmpty) return false;
    final run = _base.run;
    final layer = run._canonLayer;
    final cov = retouchCoverageRect(stroke, run.canonFrame, halo: _retouch!.rt.coverageHalo(stroke));
    if (cov == null) return false;
    final r = cov.inflate((debugGateReach ?? kGateReach) * math.max(1, layer.width / run._refFrame.width).ceil());
    if (r.isEmpty) return false;
    // 层外的点、像素取边上的纹素：写到边上的，层外那一侧的也算碰到
    const far = 1 << 20;
    final reach = TileRect(
      r.left <= 0 ? -far : r.left,
      r.top <= 0 ? -far : r.top,
      r.right >= layer.right ? far : r.right,
      r.bottom >= layer.bottom ? far : r.bottom,
    );
    return _gatedBrushes.any((c) => run._strokesIn(c, reach).isNotEmpty);
  }

  /// 目标 [t] 整块画一次，当它的底图（[stroke] 为 null：还没有落笔，画的是空的一笔）
  Future<void> _drawUnderlay(_LiveTarget t, Stroke? stroke) async {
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
  }

  /// 这一笔是修复（膜是整笔求的）：结果不逐帧——[update] 每次把**到目前为止的整笔**重算一遍（两张膜、补丁，几十个
  /// pass，照常等），调用方上一次返回之后才叫下一次、给它最新的点（`ViewportRenderNotifier._liveFrame` 本来就是
  /// 这样），画面上是最近一次算完的结果，它之后新加的那一段由调用方画成笔迹。每一次交出来的 ≡「文档 + 那一次的
  /// 前缀」的冷渲染；追上最后一个点的那一次 ≡ 提交后的文档
  bool get lags => _retouch?.rt.hasMembranes ?? false;

  /// 性能脚本（7c 第二个会话开头的测量）：修复的膜和补丁的 pass 也不等提交——「每一帧都算」的那种节奏。**只给
  /// 测量用**：这些 pass 不在查栅格化失败的范围里
  static bool debugHealDeferred = false;

  /// 测试 / 性能脚本：修复的整笔重算了几次，其中几次把备好的范围现扩了
  int debugHealUpdates = 0;
  int debugHealExtends = 0;

  /// 修复：按 [stroke]（到目前为止的整笔）重算补丁，放在 [_LiveRetouch.heal] 里（这一次更新里各块的规范层内容从它
  /// 拼，`_Run.liveHealRegion`）。返回输出要跟着重画的那一块（规范层的像素：这一笔的整个覆盖率矩形；与上一次是
  /// 同一笔、或者这一笔与规范层不相交时为 null）。备好的范围包不住它时先扩（[_LiveRetouch.cover]，照常等）
  Future<ui.Rect?> _healAdvance(_LiveRetouch lr, Stroke stroke) async {
    final have = lr.heal;
    // 同一笔只会变长：点数相同就是同一笔
    if (have != null && have.stroke.points.length == stroke.points.length && !_resync) return null;
    final run = _run;
    final rs = _retouchStroke(stroke);
    final cov = retouchCoverageRect(stroke, run.canonFrame, halo: lr.rt.coverageHalo(stroke));
    if (cov == null) return null;
    if (await lr.cover(cov, rs)) debugHealExtends++;
    if (_closed) return null;
    final next = await run.liveHealPatch(lr, rs, deferred: debugHealDeferred);
    if (_closed) {
      next?.dispose();
      return null;
    }
    debugHealUpdates++;
    lr.heal = next;
    // 换下来的那一张：这一帧之前的 pass 可能还引用着它（不等的那些）——绘制记录自己留着纹理，这里可以放
    have?.dispose();
    return next?.rect.toRect();
  }

  /// 修饰层的不透明度 < 1 时这一帧的脏矩形还要加上「这一笔的覆盖率矩形新圈进来的那一圈」。
  ///
  /// 层的混合作用在这一笔的**整个覆盖率矩形**上（`RetouchPlan` 的混合单元：层里每个单元的矩形一块），不只是覆盖率
  /// 不为 0 的地方；而 mix(x, x) 在 Impeller 上不一定取整回 x（`_Run._retouch` 里说的同一件事）。覆盖率矩形随笔画
  /// 变大，新圈进来的那些像素覆盖率是 0、不在 [LiveStrokeTracker] 的脏矩形里，冷渲染里却被混合过一次：不重画的话
  /// 手机上差 1 级（主机、Windows 的 GPU 上取整回得去，测不到：设备套件的 `live` 组查到的）。新圈进来的是一圈 L 形，
  /// 这里取它的外包——沿对角线画时就是整个覆盖率矩形，慢，但没有界面能把修饰层调成半透明
  ui.Rect? _withMixGrowth(ui.Rect? dirty, Stroke stroke) {
    final lr = _retouch;
    if (lr == null || lr.opacity >= 1) return dirty;
    final cov = retouchCoverageRect(stroke, _run.canonFrame, halo: lr.rt.coverageHalo(stroke));
    final prev = _mixRect;
    if (cov == null || cov == prev) return dirty;
    _mixRect = cov;
    var out = dirty;
    for (final strip in prev == null ? [cov] : _Run._subtract(cov, prev)) {
      final r = strip.toRect();
      out = out == null ? r : out.expandToInclude(r);
    }
    return out;
  }

  /// [_withMixGrowth]：这个会话已经按它画过的覆盖率矩形（规范层的像素；还没有出过帧时为 null）
  TileRect? _mixRect;

  LiveOverlay _overlay() => LiveOverlay({
    for (final t in _targets)
      if (t.changed && t.current != null) t.rect: t.current!.clone(),
  });

  // ── 笔迹兜底（7b 第四段）──

  /// 已经出过真实结果：之后的帧都按真实结果出（出不来的东西在 [_update] 里等）
  bool _realShown = false;

  /// 出过笔迹：下一次出真实结果时把到目前为止的整笔画一遍
  bool _resync = false;

  /// 正在备的那一次（[prepare]、[prepareAhead]、[prepareNext]，或者 [_update] 里现备检查点的那一段）：两次备料不同时做，它们用的是
  /// 同一个执行状态
  Future<void>? _preparing;

  /// 测试：没备好时不出「没备好」，照 7b 第三段的做法在 [update] 里等（缺的已提交覆盖率在笔尖周围备块）。核对每一帧
  /// 真实结果的测试用：它们要的是每一帧都有真实结果
  static bool debugWaitForCoverage = false;

  /// 测试：后台的备料开始之前先等它（让「没备好」的帧可控地多几帧）
  @visibleForTesting
  static Future<void> Function()? debugBeforePrepare;

  /// 测试：[prepareNext] 开始之前先等它（按会话挡：效果的、蒙版提示的分得开）
  @visibleForTesting
  static Future<void> Function(LiveSession)? debugBeforePrepareNext;

  /// 测试：现备一块已提交覆盖率时，登记成正在画的之后、画之前先等它（让「正在画」可控地长）
  @visibleForTesting
  static Future<void> Function(LiveSession)? debugWhileDrawing;

  /// 测试：松手之后把覆盖率存回去之前先等它（让存回去的那一段可控地长）
  @visibleForTesting
  static Future<void> Function()? debugBeforeStore;

  /// 测试：一帧开始渲染之前调它（抛出 = 这一帧在会话里出错）
  @visibleForTesting
  static Future<void> Function()? debugBeforeRender;

  /// 测试 / 性能脚本：出了几帧「没备好」（画面显示笔迹的帧）；从第一帧没备好到备好用了多少毫秒
  int debugPendingFrames = 0;
  double? debugPrepareMs;
  final _prepareClock = Stopwatch();

  /// 测试：后台在备的那些做完（没有在备时马上完成）
  @visibleForTesting
  Future<void> get debugPrepared => _preparing ?? Future.value();

  /// 这一笔已经出过真实结果
  bool get realShown => _realShown;

  /// 这一帧的真实结果能不能不等任何东西就算出来：各个目标都有检查点，已提交的覆盖率在手上（或者在缓存里，这里就
  /// 取过来），上一笔存回去的覆盖率已经存完
  bool readyFor(Stroke stroke) {
    // 结束了的会话不再从缓存里取东西（取出来的克隆没有人释放）
    if (_closed) return false;
    // 这一笔不影响这个截断点：[update] 什么都不出，没有要等的东西（它的目标不备检查点）
    if (!affects) return true;
    // 备料还在做：它做完会换掉手头的覆盖率，这一帧不能用
    if (_preparing != null || _unpinned) return false;
    final comp = _baseComp;
    if (_liveNode == null || comp == null || comp.strokes.isEmpty) return true;
    final need = _prepareRegion(stroke);
    return need == null || _takeCoverage(comp, need);
  }

  /// 手头的已提交覆盖率包住 [need]；不包住而缓存里有时，这里就取过来。只查表，不光栅化
  bool _takeCoverage(BrushComponent comp, TileRect need) {
    final have = _baseCov;
    if (have != null && have.valid.contains(need)) return true;
    final got = _cachedCoverage(_base.run, comp, need, behind: _behindNow);
    if (got == null) return false;
    have?.image.dispose();
    _baseCov = got;
    _usedCov
      ..removeWhere((u) => got.valid.contains(u))
      ..add(got.valid);
    return true;
  }

  /// 出过真实结果之后（[realShown]）：下一次 [update] 是 [stroke] 的话，不用等备料就算得出来。不成立时调用方不调
  /// [update]：画面上的结果留着，之后新加的那一段画成笔迹，在后台把那一块备好（[prepareNext]）再接着更新。
  ///
  /// 只看这一帧新增的那一段要读的，不是整笔的（[readyFor]）：长的一笔整笔的外包可以是整幅
  bool readyForNext(Stroke stroke) {
    if (_closed) return false;
    if (!affects) return true;
    final comp = _baseComp;
    if (_liveNode == null || comp == null || comp.strokes.isEmpty || debugWaitForCoverage) return true;
    // 备料出过错：让 [update] 现备一次，还出错就从它那里出去
    if (_prepareFailed && _preparing == null) return true;
    // 备料做完会换掉手头的覆盖率，[update] 也会等它
    if (_preparing != null) return false;
    // 整块的在手上（落笔时备好的笔都是）：不用算这一帧读哪里
    if (_baseCov?.valid.contains(_covRegion ?? _base.run._covBounds) ?? false) return true;
    final need = _nextRegion(stroke);
    return need == null || _takeCoverage(comp, need);
  }

  /// 下一次 [update] 是 [stroke] 的话要读的那一块已提交覆盖率；null = 不读
  TileRect? _nextRegion(Stroke stroke) {
    final dirty = _tracker.peek(stroke);
    return dirty == null ? null : _regionReadBy(dirty);
  }

  /// 备好之后要在手上的那一块已提交覆盖率（规范层像素网格）：这一笔到目前为止要读的那一块（备的时候外加
  /// [kTipMargin]，[_committedCoverageFor]）。不备各个目标合起来的整块：手机 N = 500 上备整块要 2.9 s，比一笔长，
  /// 连着画时真实结果一笔都出不来（7b 第四段）。null = 这一笔不读
  ///
  /// 只算落在目标里的那一部分——每帧画的就是它（[_piecesFor]），读的是它外扩 halo 之后的矩形。按整笔的外包算的话，
  /// 落在目标边上、笔尖伸到目标外面的一笔要的区域比各个目标合起来读的那一块（[_covRegion]，空闲时备好的就是它）
  /// 还大：会话明明备好了，第一帧却按没备好出笔迹
  TileRect? _prepareRegion(Stroke stroke) {
    final b = LiveStrokeTracker(_run.canonFrame).advance(stroke);
    return b == null ? null : _regionReadBy(b);
  }

  /// 规范层上重画了 [dirty] 的一帧要读的那一块已提交覆盖率（规范层像素网格）；null = 碰不到任何目标
  TileRect? _regionReadBy(ui.Rect dirty) {
    final run = _run;
    final cb = run._covBounds;
    final out = _outRectOf(dirty);
    // 算不出保守的外包：那一帧把各个目标整块重画，读的是它们合起来的那一块
    if (out == null) return _covRegion ?? cb;
    TileRect? box;
    for (final t in _targets) {
      box = box == null ? t.rect : box.expandToInclude(t.rect);
    }
    final p = box == null ? out.value : out.value.intersect(box);
    if (p.isEmpty) return null;
    final r = run.withHalo(_live.nodes, p, _layer);
    final cin = run.keys.coverageInput(r);
    // 这个矩形只问这一次：按矩形记着的东西不留（每帧的矩形都不同）
    if (!_targets.any((t) => t.rectH == r)) run.keys.forgetRect(r);
    return cin == null ? cb : cin.shift(cb.left, cb.top);
  }

  /// 在后台把这一笔落笔要用的东西备好（[update] 交出「没备好」之后由调用方叫；已经在备时什么都不做）。
  /// **调用方在画面显示了第一帧笔迹之后才叫**（7b 第四段）：备料是几百笔的光栅化、可见 tile 的检查点，先进 GPU 的
  /// 队列的话，那一帧要排在它们后面。返回备完的 future
  Future<void> prepare(Stroke stroke) {
    if (_closed || _realShown) return Future.value();
    return _startPrepare(stroke);
  }

  /// **落笔之前**在后台把还缺的检查点备好（[DocRenderExecutor.beginLive] 只从缓存取：缓存挤的时候被淘汰了；平移到
  /// 预加载过的 tile 上，那一圈只存了最终结果）。会话开出来之后、空闲时由调用方叫；都在手上、已经在备时什么都不做。
  /// 备的时候 [readyToStart] 不成立；这期间落笔，那一笔先出笔迹，备完接着用（[prepare] 交出的就是这一次）。
  /// 请求的 `pause` / `isCancelled` 照常起作用。现算了东西时等 GPU 把它们做完才算备完：Impeller 上 pass 返回时
  /// 只是提交了，不等的话「备好」成立的那一刻它们还排在 GPU 上，落笔的第一帧排在后面
  Future<void> prepareAhead() {
    if (_closed || _realShown || !needsPrepare) return Future.value();
    return _startPrepare(null);
  }

  /// 换底的一笔（[rebases]：新建一个局部调整、画进空的组件）还没落笔、检查点都在手上，而有目标还没有底图：
  /// [prepareUnderlays] 有活要做。组件里已经有笔画的不算——画它的底图要读已提交的覆盖率，那一块由 [prepare] 备
  bool get lacksUnderlays =>
      !_closed &&
      _last == null &&
      _rebase &&
      _liveNode != null &&
      (_baseComp?.strokes.isEmpty ?? true) &&
      !_unpinned &&
      _targets.any((t) => t.underlay == null);

  /// 正在画的那一个目标的底图（[prepareUnderlays]）；[_update] 与它用同一个执行状态，先等它
  Future<void>? _drawingUnderlay;

  /// **落笔之前**把各个目标的底图画好：放进**空的一笔**之后的文档，与落笔第一帧给这一笔没碰到的目标画的是同一样
  /// 东西。不登记成 [_preparing]、[readyToStart] 不看它：没备完时落笔，第一帧照样是真实结果，缺的那几个在第一帧里画。
  ///
  /// 一次只画一个目标：等它在 GPU 上做完、在检查点上让过路，再画下一个；落笔了（[_last]）、[stop] 成立就不再往下画
  Future<void> prepareUnderlays({bool Function()? stop}) => _whileOpen(() async {
    bool go() => lacksUnderlays && _drawingUnderlay == null && !(stop?.call() ?? false);
    try {
      for (final t in _targets) {
        if (t.underlay != null) continue;
        if (go()) await _base.run.step();
        if (!go()) return;
        final drawn = Completer<void>();
        _drawingUnderlay = drawn.future;
        try {
          await _drawUnderlay(t, null);
          _stageFrameInputs();
        } finally {
          _drawingUnderlay = null;
          drawn.complete();
        }
        await GpuPacer.whenDone(t.underlay!);
        // Skia 上那里不等：等着的输入先走，落笔了马上停得下来
        await Future<void>.delayed(Duration.zero);
      }
    } on DocRenderCancelled {
      // 会话结束了
    } catch (e) {
      // 没画成的由第一帧画
      if (!_closed) debugPrint('[LiveSession] underlay failed: $e');
    }
  });

  /// 出过真实结果之后，在后台备下一次 [update]（[stroke]）要读而不在手上的那一块（[readyForNext] 不成立时叫；已经在
  /// 备时返回那一次）。做完之后 [readyForNext] 对这个 [stroke] 成立，除非出了错（[prepareFailed]）。与 [prepare] 一样在
  /// 画面显示了笔迹的那一帧之后才叫；备的时候不要调 [update]（它会等）
  Future<void> prepareNext(Stroke stroke) {
    if (_closed || !_realShown) return Future.value();
    return _startPrepare(stroke, next: true);
  }

  Future<void> _startPrepare(Stroke? stroke, {bool next = false}) {
    final have = _preparing;
    if (have != null) return have;
    final mine = _whileOpen(() => _prepare(stroke, next: next));
    _preparing = mine;
    mine.whenComplete(() {
      if (identical(_preparing, mine)) _preparing = null;
    });
    return mine;
  }

  /// 正在备（[_preparing]）
  bool get preparing => _preparing != null;

  /// 最近一次备料出了错（不是被放弃）：调用方不要立刻再叫一次。之后有一次 [update] 出来了就清掉
  bool get prepareFailed => _prepareFailed;
  bool _prepareFailed = false;

  /// [stroke] 为 null：落笔之前的备料（[prepareAhead]），只备检查点。[next]：[prepareNext]，只备这一帧新增的那一段
  /// 要读的覆盖率
  Future<void> _prepare(Stroke? stroke, {bool next = false}) async {
    _prepareFailed = false;
    try {
      final gate = debugBeforePrepare;
      if (gate != null) await gate();
      if (next) await debugBeforePrepareNext?.call(this);
      if (_closed) return;
      final last = await _pinMissing();
      if (_closed) return;
      if (stroke == null) {
        if (last != null) await GpuPacer.whenDone(last);
        return;
      }
      final comp = _baseComp;
      if (_liveNode != null && comp != null && comp.strokes.isNotEmpty) {
        final pending = _storing[_ex];
        if (pending != null) await pending;
        if (_closed) return;
        final need = next ? _nextRegion(stroke) : _prepareRegion(stroke);
        if (need == null) return;
        final have = _baseCov;
        // 缓存里有的由 _committedCoverageFor 取过来（不在这里另取一份：取出的是克隆）
        if (!(have != null && have.valid.contains(need))) await _committedCoverageFor(need);
        if (_closed) return;
      }
      if (_prepareClock.isRunning) {
        _prepareClock.stop();
        debugPrepareMs = _prepareClock.elapsedMicroseconds / 1000;
      }
    } on DocRenderCancelled {
      // 会话结束了
    } catch (e) {
      _prepareFailed = true;
      if (!_closed) debugPrint('[LiveSession] prepare failed: $e');
    }
  }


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
  ///
  /// **修饰笔画**（读脏矩形的是图像的 warp，不是覆盖率的）多两样，都在取样位置换成纹素之前（`WarpGeometry.sampledTexels`
  /// 的顺序）：取样位置钳到源图之内——落在源图外面的像素读的是边上的纹素，所以碰到层的边的脏矩形先向外延伸到输出
  /// 画面的原像的范围；镜头的色差——R / B 通道读的是「光心 + (位置 − 光心)·k」，读到脏矩形的像素，位置落在脏矩形
  /// 绕光心缩放 1 / k 的那一块里，三块的外包并起来
  ({TileRect value})? _outRectOf(ui.Rect dirty) {
    final run = _run;
    final halo = run.haloOf(_live.nodes);
    if (_retouch == null) {
      final core = _mapToOutput(dirty.inflate(3));
      if (core == null) return null;
      assert(_debugReadsNothingOutside(core, dirty), '实时补丁的外包 $core 不保守：外面有像素读到脏矩形 $dirty');
      // 锐化把变化再带出去一个 halo
      return (value: core.inflate(halo).intersect(_layer));
    }
    final frame = run.canonFrame;
    final ext = run._covBounds;
    var r = dirty.inflate(3);
    r = ui.Rect.fromLTRB(
      r.left <= 0 ? math.min(r.left, ext.left - 2.0) : r.left,
      r.top <= 0 ? math.min(r.top, ext.top - 2.0) : r.top,
      r.right >= frame.width ? math.max(r.right, ext.right + 2.0) : r.right,
      r.bottom >= frame.height ? math.max(r.bottom, ext.bottom + 2.0) : r.bottom,
    );
    var core = _mapToOutput(r);
    if (core == null) return null;
    final lens = _live.nodes.whereType<GeometryWarpNode>().first.lens;
    if (lens.isCaActive) {
      final center = run.chain.warpGeometry(outputLod: run.k).lensCenter;
      final cx = frame.toPixelX(center.x), cy = frame.toPixelY(center.y);
      for (final k in [lens.caRed, lens.caBlue]) {
        if (k == 1) continue;
        if (!(k > 0)) return null;
        final x0 = cx + (r.left - cx) / k, x1 = cx + (r.right - cx) / k;
        final y0 = cy + (r.top - cy) / k, y1 = cy + (r.bottom - cy) / k;
        final c = _mapToOutput(ui.Rect.fromLTRB(x0, y0, x1, y1).inflate(1));
        if (c == null) return null;
        core = core!.expandToInclude(c);
      }
    }
    assert(_debugReadsNothingOutside(core!, dirty), '实时补丁的外包 $core 不保守：外面有像素读到脏矩形 $dirty');
    return (value: core!.inflate(halo).intersect(_layer));
  }

  /// 规范层像素网格上的矩形 [r] 的像在输出层里的外包（像素矩形，没有裁到层内）；它的边上有点映不到输出空间时
  /// 为 null。见 [_outRectOf]
  TileRect? _mapToOutput(ui.Rect r) {
    final run = _run;
    final frame = run.canonFrame;
    final s = run.lodScale;
    const n = 12;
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
    return TileRect.enclosing(ui.Rect.fromLTRB(minX - slack, minY - slack, maxX + slack, maxY + slack));
  }

  /// [core] 外面紧贴着的一圈像素（各 6 px 宽）读的区域（覆盖率的；修饰笔画：规范层的）都碰不到 [dirty]
  bool _debugReadsNothingOutside(TileRect core, ui.Rect dirty) {
    final run = _run;
    const w = 6;
    final image = _retouch != null;
    final d = image
        ? TileRect.enclosing(dirty)
        : TileRect.enclosing(dirty).shift(-run._covBounds.left, -run._covBounds.top);
    final ring = [
      TileRect(core.left - w, core.top - w, core.right + w, core.top),
      TileRect(core.left - w, core.bottom, core.right + w, core.bottom + w),
      TileRect(core.left - w, core.top, core.left, core.bottom),
      TileRect(core.right, core.top, core.right + w, core.bottom),
    ];
    // 输入区域是外包：一条长的、旋转过的窄带的外包比它实际读到的大得多（修饰笔画碰到层的边时脏矩形向外延伸，像是
    // 一长条）。外包碰到脏矩形的那一段对半再问，分到 6 px 见方还碰到才算读到
    bool reads(TileRect r) {
      final cin = image ? run.keys.canonInput(r) : run.keys.coverageInput(r);
      run.keys.forgetRect(r);
      // 算不出输入区域（有像素没有原像）：没法核对，不算失败
      if (cin == null || !cin.overlaps(d)) return false;
      if (r.width <= w && r.height <= w) return true;
      if (r.width >= r.height) {
        final m = r.left + r.width ~/ 2;
        return reads(TileRect(r.left, r.top, m, r.bottom)) || reads(TileRect(m, r.top, r.right, r.bottom));
      }
      final m = r.top + r.height ~/ 2;
      return reads(TileRect(r.left, r.top, r.right, m)) || reads(TileRect(r.left, m, r.right, r.bottom));
    }

    for (final strip in ring) {
      final r = strip.intersect(_layer);
      if (r.isEmpty || r == _layer) continue;
      if (reads(r)) return false;
    }
    return true;
  }

  /// 涂抹中的这一笔 [stroke] 放进文档之后的那一条修饰笔画（工具、取样偏移 / 快照是放法定的）
  RetouchStroke _retouchStroke(Stroke stroke) {
    final doc = _apply(_req.document, stroke);
    for (final l in doc.retouch.layers.reversed) {
      if (l.isPlaceholder) continue;
      for (final s in l.strokes.reversed) {
        if (s is RetouchStroke && s.id == stroke.id) return s;
      }
    }
    throw StateError('放进文档之后找不到这一笔修饰笔画 ${stroke.id.value}');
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
  /// [stroke] 为 null：空的一笔（[prepareUnderlays]；不会是修饰笔画）。
  /// 图归调用方。pass 都不等提交；途中做出来的每一张图都记一份在 [_frameInputs] 里（查过栅格化失败才释放）
  Future<({ui.Image image, ui.Image? covO})> _renderRect(TileRect p, Stroke? stroke) =>
      collectingDeferredPasses(
        !_checksKept || debugSkipFrameInputs ? null : _frameInputs,
        () => _renderRectIn(p, stroke),
      );

  Future<({ui.Image image, ui.Image? covO})> _renderRectIn(TileRect p, Stroke? stroke) async {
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
      final start = nodes.indexWhere((n) => n is GeometryWarpNode) + 1;
      assert(start > 0);
      final lr = _retouch;
      // 输入：`warp` 之后的图。蒙版显示又没有明亮度范围时不读它的内容，只要它的尺寸
      if (lr != null) {
        // 修饰笔画：规范层上这个矩形读的那一块里「落笔前的内容 + 这一笔」，从 `warp` 节点跑起
        final whole = run._canonLayer;
        final cin = run.keys.canonInput(r) ?? whole;
        run._setCanon(
          lr.rt.hasMembranes
              // 修复：这一次更新算好的整笔的补丁盖在落笔前的内容上（[_healAdvance]）
              ? await run.liveHealRegion(lr, cin, deferred: true)
              : await run.liveRetouchRegion(
                  lr,
                  cin,
                  _retouchStroke(stroke!),
                  deferred: true,
                  fold: lr.fold ??= StrokeFold(run.canonFrame, lr.region.toRect(), tracker: _tracker),
                ),
        );
        run._canonRect = cin == whole ? null : cin;
        try {
          await rr.exec(nodes[start - 1]);
        } finally {
          run._setCanon(null);
          run._canonRect = null;
        }
      } else if (maskTap == null || maskHasRange) {
        rr.image = await _crop(r, (t) => t.warped);
      } else {
        rr.image = liveCovO!.clone();
      }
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
      if (maskTap == null) await rr.narrow();
      final out = rr.take(tap);
      // 测试让这个 pass 真的栅格化失败时，得到的图的标称尺寸不是 pass 的尺寸（`debugFailDeferredPass`）
      assert((out.width == p.width && out.height == p.height) || debugFailingDeferredPasses);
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

  /// [_fold]、[_LiveGate] 的范围在各个目标读的那一块外面多留这么多像素：补丁读的区域按它自己算，可以多出一两个像素
  static int get _kReadMargin => debugReadMargin ?? 16;

  /// 测试：代替上面那个数（负的 = 备好的范围一定不够）
  @visibleForTesting
  static int? debugReadMargin;

  /// 这一笔所在的组件在输出层的矩形 [r] 上的覆盖率：[r] 要读的那一块规范层上「已提交的覆盖率 + [stroke]」，
  /// warp 到输出空间
  Future<ui.Image> _liveCoverage(TileRect r, Stroke? stroke) async {
    final run = _run;
    final cb = run._covBounds;
    final cin = run.keys.coverageInput(r);
    // 规范层像素网格上要画的那一块（null = 整幅）
    final abs = (cin ?? TileRect(0, 0, cb.width, cb.height)).shift(cb.left, cb.top);
    var base = _baseCov;
    final comp = _baseComp;
    if (comp != null && comp.strokes.isNotEmpty && (base == null || !base.valid.contains(abs))) {
      base = await _committedCoverageFor(abs);
    }
    final gate = _gate;
    if (gate != null && !gate.cover.contains(abs)) {
      debugGuideExtends++;
      await gate.extend(abs);
      // 折好的图只在原来的范围里是对的
      _fold?.dispose();
      _fold = null;
    }
    final fold = stroke == null
        ? null
        : _fold ??= StrokeFold(
            run.canonFrame,
            (gate?.cover ?? (_covRegion ?? cb).inflate(_kReadMargin)).toRect(),
            tracker: _tracker,
          );
    final tail = base?.tail ?? const <Stroke>[];
    final baseOrigin = base == null ? null : ui.Offset(base.rect.left.toDouble(), base.rect.top.toDouble());
    final ui.Image cov;
    if (gate == null) {
      cov = await _ex._raster.rasterize(
        run.canonFrame, [...tail, ?stroke], //
        fold: fold, base: base?.image, baseOrigin: baseOrigin, region: abs.toRect(), deferred: true,
      );
    } else {
      final refs = stroke == null ? null : gate.refsOf(stroke.points);
      cov = await _ex._raster.rasterizeGated(
        run.canonFrame, [...tail, ?stroke], await gate.gateFor(tail, stroke, refs), //
        fold: fold, base: base?.image, baseOrigin: baseOrigin, region: abs.toRect(), deferred: true,
      );
    }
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

  /// 缓存里组件 [c] 包住 [need]（规范层像素网格上）的已提交覆盖率：一块包住 [need]、它画过的笔画里碰到它整块的
  /// 那些正好是现在碰到它的那些（在它的**整个**矩形上核对：之后的帧只要落在它里面就接着用）；带颜色门的，容差、
  /// 导向图、各笔的参照色也要与画它的时候相同（[_Run._coverageFromCache] 同样的两条）。只查表，不光栅化；
  /// 有几块时取最大的。没有时为 null。
  ///
  /// [behind] > 0：没有画全的时，只差现在的末尾至多这么几笔的那一块也算（差的那几笔在 `tail` 里，差得少的优先）
  static _CovBase? _cachedCoverage(_Run run, BrushComponent c, TileRect need, {int behind = 0}) {
    final cache = run.cache;
    if (cache == null || !run.checkpoints) return null;
    final frameKey = contentKey(['covFrame', ...TileKeyer.frameKeyOf(run.canonFrame)]);
    final found = [
      for (final e in cache.coverageRegions(frameKey, DocRenderExecutor.coverageLineage(c)))
        if (e.rect.contains(need)) e,
    ]..sort((a, b) => b.rect.area.compareTo(a.rect.area));
    final gate = run.keys.gateOf(c);
    CoverageRegion? short;
    var shortTail = const <Stroke>[];
    for (final e in found) {
      if (gate != null && e.gate != run._gateKey(gate, e.rect)) continue;
      final q = run._strokeQueryRect(e.rect);
      bool touches(Stroke s) {
        final b = s.bounds;
        return b != null && b.left <= q.right && b.right >= q.left && b.top <= q.bottom && b.bottom >= q.top;
      }

      final now = [for (final s in run._strokesIn(c, e.rect)) if (touches(s)) s];
      final had = [for (var i = 0; i < e.strokes.length; i++) if (touches(e.strokes[i])) i];
      final missing = now.length - had.length;
      if (missing < 0 || missing > behind) continue;
      var same = true;
      for (var i = 0; i < had.length && same; i++) {
        final s = e.strokes[had[i]];
        same = identical(s, now[i]) || s.fp == now[i].fp;
        if (gate != null) same = same && e.refs?[had[i]] == run.keys.refKey(now[i]);
      }
      if (!same) continue;
      if (missing > 0) {
        if (short == null || missing < shortTail.length) {
          short = e;
          shortTail = now.sublist(had.length);
        }
        continue;
      }
      final img = cache.get(CacheKind.coverage, e.key);
      if (img != null) return (image: img, rect: e.rect, valid: e.rect, tail: const []);
    }
    if (short != null) {
      final img = cache.get(CacheKind.coverage, short.key);
      if (img != null) return (image: img, rect: short.rect, valid: short.rect, tail: shortTail);
    }
    return null;
  }

  /// 上一笔松手之后覆盖率还在存回去时，下一笔的会话手头的那一块可以差着几笔（[_CovBase] 的 `tail`）
  static const kMaxBehind = 1;

  /// 这一刻取已提交的覆盖率时可以差几笔：有覆盖率还在存回去时 [kMaxBehind]，否则只要画全的
  int get _behindNow => _storing[_ex] == null ? 0 : kMaxBehind;

  /// 松手时存回去的覆盖率还在画的（[commit] 的 `coverageStored`）：下一笔要现备一块之前先等它（多半就是要的那一块，
  /// 只差上一笔）。按执行器记
  static final _storing = Expando<Future<void>>('liveCoverageStoring');

  /// 正在光栅化的那些已提交覆盖率的块，按执行器记：两个会话（效果、蒙版提示）的规范层相同时要的是同一块，后一个等
  /// 前一个画完、从缓存里取，不同时各画一遍（[_committedCoverageFor]）
  static final _drawing = Expando<List<_DrawingBlock>>('liveCoverageDrawing');

  /// 测试：[ex] 上正在光栅化的已提交覆盖率有几块
  @visibleForTesting
  static int debugDrawingBlocks(DocRenderExecutor ex) => _drawing[ex]?.length ?? 0;

  /// 别的会话正在画、包住 [need] 的那一块（同一个规范层、同一个组件）；没有时为 null。没有缓存时等了也取不到，不等
  _DrawingBlock? _drawingElsewhere(BrushComponent c, TileRect need) {
    final run = _base.run;
    if (run.cache == null || !run.checkpoints) return null;
    final frame = contentKey(TileKeyer.frameKeyOf(run.canonFrame)), lineage = DocRenderExecutor.coverageLineage(c);
    return _drawing[_ex]
        ?.where((d) => d.frame == frame && d.lineage == lineage && d.block.contains(need))
        .firstOrNull;
  }

  /// 这一帧要读 [abs] 而手头的已提交覆盖率不包住它：先看缓存（空闲时的备料画好的整块、上一笔存回去的、这一笔之前
  /// 备的块），没有就在笔尖周围备一块（[_tipBlock]：碰到它的已提交笔画画一次，照常进缓存——它就是整块覆盖率在这一块
  /// 上的那一部分，逐位相同，见 [_Run._coverageOn]）。这一帧为此多等的时间记在 [debugTipBlockMs]
  Future<_CovBase> _committedCoverageFor(TileRect abs) async {
    final comp = _baseComp!;
    final brun = _base.run;
    final pending = _storing[_ex];
    if (pending != null) await pending;
    if (_closed) throw const DocRenderCancelled();
    var got = _cachedCoverage(brun, comp, abs);
    // 别的会话正在画的块包住它：等那一块。没画成的（那个会话结束了、出了错）缓存里没有，自己画
    while (got == null) {
      final other = _drawingElsewhere(comp, abs);
      if (other == null) break;
      await other.done;
      if (_closed) throw const DocRenderCancelled();
      got = _cachedCoverage(brun, comp, abs);
    }
    if (got != null) {
      debugCoverageHits++;
    } else {
      final block = _tipBlock(abs);
      final sw = Stopwatch()..start();
      final done = Completer<void>();
      final mine = (
        frame: contentKey(TileKeyer.frameKeyOf(brun.canonFrame)),
        lineage: DocRenderExecutor.coverageLineage(comp),
        block: block,
        done: done.future,
      );
      final drawing = _drawing[_ex] ??= [];
      drawing.add(mine);
      final ({ui.Image image, TileRect rect}) r;
      try {
        final hold = debugWhileDrawing;
        if (hold != null) {
          await hold(this);
          if (_closed) throw const DocRenderCancelled();
        }
        _gate?.lendGuide(brun);
        // 已提交的覆盖率照常渲染（光栅化器自己等、自己查它的中间图）：不记进这一帧的 [_frameInputs]
        r = await collectingDeferredPasses(null, () => brun._coverageOn(comp, block));
      } finally {
        drawing.remove(mine);
        done.complete();
      }
      // 这一块归会话了（也进了缓存）：这个执行状态的备忘里不另留一份——它留到会话结束，缓存按预算把这一块淘汰了，
      // 那一份纹理也还活着（一笔最多备十几块，一块 1 MP 上下）
      brun.forgetCoverage(comp, block);
      if (_closed) {
        r.image.dispose();
        throw const DocRenderCancelled();
      }
      got = (image: r.image, rect: r.rect, valid: block, tail: const []);
      debugTipBlocks++;
      debugTipBlockMs.add(sw.elapsedMicroseconds / 1000);
    }
    _baseCov?.image.dispose();
    _baseCov = got;
    if (!_usedCov.any((u) => u.contains(got!.valid))) {
      _usedCov
        ..removeWhere((u) => got!.valid.contains(u))
        ..add(got.valid);
    }
    return got;
  }

  /// 笔尖周围要备的那一块：[abs] 各边外扩 [kTipMargin]，向外对齐到 [kTipAlign]，裁到覆盖率层之内（规范层像素网格）；
  /// 带颜色门的再裁到导向图备好的范围，不现拼规范层
  TileRect _tipBlock(TileRect abs) {
    final cb = _base.run._covBounds;
    final m = debugTipMargin ?? kTipMargin;
    final a = debugTipAlign ?? kTipAlign;
    int down(int v) => (v / a).floor() * a;
    int up(int v) => (v / a).ceil() * a;
    final cover = _gate?.cover.expandToInclude(abs) ?? cb;
    return TileRect(
      down(abs.left - m), down(abs.top - m), up(abs.right + m), up(abs.bottom + m), //
    ).intersect(cb).intersect(cover);
  }

  /// **备好了：这时落笔，第一次 [update] 就是真实结果**（不是「没备好」）——[readyFor] 对落在目标上的任何一笔都
  /// 成立。要的是：各个目标的检查点都取到了（[DocRenderExecutor.beginLive] 只从缓存取，缓存挤的时候会缺），没有在
  /// 备料，上一笔的覆盖率存完了，各个目标合起来要读的那一块已提交覆盖率在手上（[coverageAtHand]）。
  ///
  /// 原来只看最后一条（阶段 7b）：缓存挤的时候检查点被淘汰了，「备好」照样成立，第一帧却出不来（平板上量到的：
  /// 16 个目标里 8–15 个缺检查点，落笔后现算 0.5–1.1 s）
  bool get readyToStart {
    if (_closed) return false;
    if (!affects) return true;
    if (_preparing != null || _unpinned) return false;
    final comp = _baseComp;
    if (_liveNode == null || comp == null || comp.strokes.isEmpty) return true;
    return coverageAtHand;
  }

  /// 会话现在手头的已提交覆盖率够落笔用（没有已提交的笔画；或者各个目标合起来要读的那一整块在手上 / 在缓存里——
  /// 在缓存里的这里就取过来）。上一笔的覆盖率还在存回去时，只差那一笔的那一块也够用；它存完之后、会话没有在出帧时
  /// 换成缓存里画全的那一块
  bool get coverageAtHand {
    final comp = _baseComp;
    if (_closed || _liveNode == null || comp == null || comp.strokes.isEmpty) return true;
    final region = _covRegion ?? _base.run._covBounds;
    final behind = _behindNow;
    final have = _baseCov;
    final held = have != null && have.valid.contains(region);
    if (held && (have.tail.isEmpty || behind > 0 || _inFlight > 0)) return true;
    final got = _cachedCoverage(_base.run, comp, region, behind: behind);
    if (got == null) return held;
    have?.image.dispose();
    _baseCov = got;
    _usedCov
      ..removeWhere((u) => got.valid.contains(u))
      ..add(got.valid);
    return true;
  }

  /// 测试：落笔前的文档的那个执行状态里现在留着几张只属于某一次备料的图（现算检查点时的规范层区域、算过的覆盖率、
  /// 快照的区域）。备完之后应当是 0，见 [_dropPrepLeftovers]
  @visibleForTesting
  int get debugRunLeftovers {
    final run = _base.run;
    return run._covMemo.length + run._regionKeep.length + (run._canon == null ? 0 : 1);
  }

  /// 测试：这一笔用过的已提交覆盖率的范围
  @visibleForTesting
  List<TileRect> get debugUsedCoverage => List.unmodifiable(_usedCov);

  /// 测试：会话用的两个执行状态（落笔前的文档的、放进这一笔之后的）按矩形记着的东西一共多少项：键的计算器（连同
  /// 各个快照的）和「蒙版处处为 0」的备忘
  @visibleForTesting
  int get debugKeyerRectMemo {
    final seen = Set<TileKeyer>.identity();
    void walk(TileKeyer k) {
      if (seen.add(k)) k.snapshotKeyers.values.forEach(walk);
    }

    walk(_base.run.keys);
    walk(_run.keys);
    return seen.fold(_base.run._zeroMemo.length + _run._zeroMemo.length, (n, k) => n + k.debugRectEntries);
  }

  /// 测试：现在手头的那一块已提交覆盖率（[_baseCov]）在它核对过的范围上，与把这个组件已提交的笔画在整个覆盖率层上
  /// 从头画（不经过缓存）的那一份裁出来的有几个字节不同；手头没有时为 null
  @visibleForTesting
  Future<({TileRect valid, int differing})?> debugCompareWithFull() async {
    final have = _baseCov, comp = _baseComp;
    if (have == null || comp == null) return null;
    final run = _base.run;
    final cb = run._covBounds;
    final tolerance = run.keys.gateOf(comp);
    Future<ui.Image> draw(List<Stroke> strokes, TileRect rect, ui.Image? base) => tolerance == null
        ? _ex._raster.rasterize(run.canonFrame, strokes, base: base, region: rect.toRect())
        : run._drawGated(strokes, rect, tolerance, base);
    final full = await draw(comp.strokes, cb, null);
    // 还差着的末尾几笔：像每帧那样接着画上去再比
    final whole = have.tail.isEmpty ? have.image.clone() : await draw(have.tail, have.rect, have.image);
    try {
      final a = (await whole.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      final b = (await full.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      final v = have.valid;
      var n = 0;
      for (var y = v.top; y < v.bottom; y++) {
        for (var x = v.left; x < v.right; x++) {
          final ia = ((y - have.rect.top) * have.rect.width + (x - have.rect.left)) * 4;
          final ib = ((y - cb.top) * cb.width + (x - cb.left)) * 4;
          for (var k = 0; k < 4; k++) {
            if (a[ia + k] != b[ib + k]) n++;
          }
        }
      }
      return (valid: v, differing: n);
    } finally {
      full.dispose();
      whole.dispose();
    }
  }

  /// 测试：手头的那一块已提交覆盖率还差着几笔（上一笔的覆盖率还在存回去时取的）；手头没有时为 0
  @visibleForTesting
  int get debugBaseBehind => _baseCov?.tail.length ?? 0;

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
  ///
  /// 留下来的图和画进它们的补丁要查过栅格化失败才算数（[_stage]：**不等**，排一个标记、标记完成时查，补丁那时才
  /// 释放）。[stage] 为 false（松手）：这里不记、补丁留着，由 [_commit] 在放缓存之前与各个目标的整图一起查
  Future<void> _settle({bool stage = true}) async {
    if (_patches.isEmpty && _covPatches.isEmpty) return;
    debugSettles++;
    final patches = List.of(_patches), cov = List.of(_covPatches);
    final kept = <ui.Image>[];
    for (final t in _targets) {
      // 途中被放弃：不接着另存（Skia 上每一次都是读回）。手上的东西都还在会话里，[_release] 一起放
      if (_closed) return;
      if (_byCells(t.rect)) {
        var touched = false;
        for (final cell in _cellsOf(t.rect)) {
          if (_closed) return;
          if (!patches.any((p) => p.rect.overlaps(cell))) continue;
          final old = t.cells[cell];
          final next = await detachImage(
            await _merge(cell, old ?? t.underlay, patches, underRect: old == null ? t.rect : cell),
          );
          if (old != null) _retired.add(old);
          t.cells[cell] = next;
          kept.add(next);
          debugCellSettles++;
          touched = true;
        }
        if (touched && !debugNoAssemble) {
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
          final old = t.underlay;
          if (old != null) _retired.add(old);
          t.underlay = next;
          t.underlayRaw = false;
          kept.add(next);
        }
      }
      if (!t.covKnown) continue;
      if (_closed) return;
      if (_byCells(t.rectH)) {
        for (final cell in _cellsOf(t.rectH)) {
          if (_closed) return;
          if (!cov.any((p) => p.rect.overlaps(cell))) continue;
          final old = t.covCells[cell];
          final next = await detachImage(
            await _merge(cell, old ?? t.covUnder, cov, underRect: old == null ? t.rectH : cell),
          );
          if (old != null) _retired.add(old);
          t.covCells[cell] = next;
          kept.add(next);
        }
      } else if (cov.any((p) => p.rect.overlaps(t.rectH))) {
        final next = await detachImage(await _merge(t.rectH, t.covUnder, cov));
        final old = t.covUnder;
        if (old != null) _retired.add(old);
        t.covUnder = next;
        t.covRaw = false;
        kept.add(next);
      }
    }
    if (_closed || !stage) return;
    // 这一批的补丁、换下来的图：查过才释放（一张失败的补丁并进底图时，底图自己并不失败）。画出这些补丁的中间图
    // （[_frameInputs]）跟着这一批查；没有图定下来的这一次不带它们（Skia 上这时没有等过，查不出来），留到下一批
    final inputs = [for (final p in patches) p.image, for (final p in cov) p.image, ..._retired];
    _retired.clear();
    if (kept.isNotEmpty) {
      inputs.addAll(_frameInputs);
      _frameInputs.clear();
      _frameInputsCounted = 0;
      _frameInputBytes = 0;
    }
    _patches.removeRange(0, patches.length);
    _covPatches.removeRange(0, cov.length);
    _stage(kept, inputs);
  }

  /// 画进留下来的图、已经没有人拿着的图（换下来的底图、拼成整张之后的格子）：查过栅格化失败之后才释放
  /// （[_stage] / [_verifyAll]）
  final _retired = <ui.Image>[];

  /// 画补丁（和整块重画的目标）时做出来的每一个不等的 pass 的结果，各一份（`collectingDeferredPasses`，[_renderRect]）：
  /// 补丁自己、它读的覆盖率、拼出来的输入、调色和各个局部调整的中间图、光栅化器的中间图。它们的主人用完就释放了；
  /// 这里留到查过栅格化失败为止——中间图失败时，用它画出来的补丁自己并不失败（Windows GPU 上核对过：不留的话那张
  /// 补丁照常并进底图、晋升进缓存）。跟着定底图的那一批查（[_settle]），松手时查剩下的（[_verifyAll]）
  final _frameInputs = <ui.Image>[];

  /// [_frameInputs] 里前 [_frameInputsCounted] 张一共多少字节（8 位 RGBA 的标称值）
  int _frameInputBytes = 0;
  int _frameInputsCounted = 0;

  /// [_frameInputs] 攒到这么多字节就不等定底图、自己排一个标记去查（[_stageFrameInputs]）
  static const int kFrameInputBudget = 16 << 20;

  /// 这一帧的 pass 都交出去之后：[_frameInputs] 攒得多了（整块重画的目标、很大的笔尖）就排一个标记，标记完成时查、
  /// 放掉，不留到下一次定底图。只在留下来的图没有另存过的那条路上（Impeller：图不带着它的输入，留着就是多占显存）；
  /// Skia 上补丁的绘制记录本来就拿着这些图，到补丁释放为止，留着不多占
  void _stageFrameInputs() {
    for (; _frameInputsCounted < _frameInputs.length; _frameInputsCounted++) {
      final img = _frameInputs[_frameInputsCounted];
      _frameInputBytes += img.width * img.height * 4;
    }
    if (!deferredResultsNeedMark || _frameInputBytes < kFrameInputBudget) return;
    final batch = _Unverified(const [], List.of(_frameInputs));
    _frameInputs.clear();
    _frameInputsCounted = 0;
    _frameInputBytes = 0;
    _unverified.add(batch);
    debugKeptMarks++;
    _verifyLater(batch);
  }

  /// 记下来、还没有查过的各批（[_stage]；只在留下来的图没有另存过的那条路上有，Impeller）
  final _unverified = <_Unverified>[];

  /// 留下来的图栅格化失败过（[_checkBatch] / [_verifyLater] / [_verifyAll] 查出来的，或者并图时引擎报出来的；
  /// `isRasterizationFailure`）：会话手里的底图不可信了，之后的 [update] / [commit] 都抛它
  Object? _failure;

  /// 留下来的图没有另存过的那条路上（Impeller）查不查栅格化失败。**默认不查**（2026-12-01 定的）：那里引擎不报失败，
  /// 要读回一张探针图才查得出来（`verifyDeferredPasses`），松手时等它让「画面上的文档包含这一笔」晚两帧上下——手机上
  /// 1:1 连着画的笔松手 → 上屏 p50 26–37 → 58–70 ms，单笔的松手 → 最终画面晚 20–50 ms（涂抹中没有代价）。不查时那里
  /// 失败的图会留下来、按内容键进缓存（已知的限制；要查又不晚，办法是先换上屏、核对完再进缓存）。Skia 上留下来的图
  /// 另存时等过，总是查，不看这个开关。查失败的用例（设备套件的 `live` 组）自己打开；性能脚本用 `"s7KeptCheck"` 打开
  static bool checkKeptOnImpeller = false;

  /// 这一次查不查留下来的图（[_stage] / [_verifyAll]，连同画补丁时留不留中间图）
  static bool get _checksKept => !debugSkipKeptCheck && (!deferredResultsNeedMark || checkKeptOnImpeller);

  /// 性能脚本：哪一条路上都不查留下来的图（量这项核对的代价：同一个包里开 / 关交替）。**开着时失败的图会留下来**，
  /// 只给测量用
  static bool debugSkipKeptCheck = false;

  /// 性能脚本：不留画补丁时的中间图（[_frameInputs]；量留着它们的代价）。**开着时中间图失败查不出来**，只给测量用
  static bool debugSkipFrameInputs = false;

  /// 性能脚本：松手时为了查留下来的图等了几次、一共多少毫秒；涂抹中排了几个标记（都是所有会话合计）
  static int debugKeptChecks = 0;
  static double debugKeptCheckMs = 0;
  static int debugKeptMarks = 0;

  /// 每帧的 pass 都是不等的（`rasterizePass` 的 `deferred`）：失败不会自己报出来，而一张失败的图画进下一张时下一张并不
  /// 失败。所以留下来的图（定下来的底图 / 格子，松手时各个目标的整图和覆盖率）连同画进它们的图要查过才算数、画进去的
  /// 图查过才释放。栅格化任务执行过才查得出来：Skia 上留下来的图另存时等过，当场查；Impeller 上另存原样返回，而且引擎
  /// 不在 `drawImage` 时报失败，要用 `verifyDeferredPasses`（等任务执行过、读回一张探针图）——**这条路上默认不查**
  /// （[checkKeptOnImpeller]），下面说的是打开之后的做法。每帧的补丁不在出它的那一帧查。
  ///
  /// 涂抹中定底图时：[kept] 和画进它们的 [inputs]（归这里了）记成一批，**不等**——核对完成时记下结果、放掉 [inputs]
  /// （[_verifyLater]），查出失败记在 [_failure] 里，下一次 [update] / [commit] 抛出来。等的话那一帧的结果赶不上它自己
  /// 那一帧。[kept] 是空的 = [inputs] 没有画进任何留下来的图，直接放掉
  void _stage(List<ui.Image> kept, List<ui.Image> inputs) {
    if (!_checksKept || kept.isEmpty) {
      for (final img in inputs) {
        img.dispose();
      }
      return;
    }
    final batch = _Unverified(kept, inputs);
    _unverified.add(batch);
    if (!deferredResultsNeedMark) {
      // 留下来的图另存时等过：排在它们前面的任务都执行过了
      _checkBatch(batch);
      final failure = _failure;
      if (failure != null) throw failure;
      return;
    }
    debugKeptMarks++;
    _verifyLater(batch);
  }

  /// [batch] 不等着查：核对完成时记下结果、把画进去的图放掉（[_checkBatch]）
  void _verifyLater(_Unverified batch) {
    final check = verifyDeferredPasses([...batch.inputs, ...batch.kept]);
    batch.check = check;
    check.then((e) {
      // 会话已经放掉了：这一批不在表里，结果不用记
      if (e != null && _unverified.contains(batch)) _failure ??= e;
      _checkBatch(batch, verified: true);
    });
  }

  /// [batch] 的栅格化任务都执行过了：查（[verified]：已经由 `verifyDeferredPasses` 查过，结果记在 [_failure] 里了），
  /// 画进去的图放掉。已经处理过、或者会话已经放掉时什么都不做
  void _checkBatch(_Unverified batch, {bool verified = false}) {
    if (!_unverified.remove(batch)) return;
    try {
      if (!verified) throwIfAnyRasterizationFailed(batch.inputs.followedBy(batch.kept));
    } catch (e) {
      _failure ??= e;
    } finally {
      for (final img in batch.inputs) {
        img.dispose();
      }
    }
  }

  /// 松手时还没有查过、也不在任何一批里的图：画补丁时的中间图、这一笔还攒着的补丁、[_retired]，连同 [kept]（各个
  /// 目标的整图和覆盖率）。记着的各批（[_unverified]）不在里面：每一批有它自己的那一次核对，核对完它的图就释放了——
  /// 再放进另一次核对里，那一次动手时图可能已经没有了
  List<ui.Image> _pendingImages(List<ui.Image> kept) => [
    ..._frameInputs,
    for (final p in _patches) p.image,
    for (final p in _covPatches) p.image,
    ..._retired,
    ...kept,
  ];

  /// 松手时要等的核对（留下来的图没有另存过的那条路上，Impeller）：记着的各批各自的那一次，加上对 [_pendingImages]
  /// 新排的一次。不等，交给 [_verifyAll] 等。当场查的那条路上（Skia）是空的
  List<Future<Object?>> _startReleaseChecks(List<ui.Image> kept) => [
    if (deferredResultsNeedMark && _checksKept) ...[
      for (final batch in _unverified) ?batch.check,
      verifyDeferredPasses(_pendingImages(kept)),
    ],
  ];

  /// 松手，进缓存、交给画面之前：还没有查过的图全部查一遍，有栅格化失败的就抛。[checks]：[_startReleaseChecks] 排上的
  /// 核对（[kept] 都在里面），这里等它们——**松手时的这一次等是这项核对唯一让调用方等的地方**；是空的（Skia：留下来的
  /// 图另存时等过）就当场查
  Future<void> _verifyAll(List<ui.Image> kept, List<Future<Object?>> checks) async {
    if (!_checksKept) return;
    if (checks.isEmpty) {
      for (final batch in List.of(_unverified)) {
        _checkBatch(batch);
      }
      final failure = _failure;
      if (failure != null) throw failure;
      throwIfAnyRasterizationFailed(_pendingImages(kept));
      return;
    }
    final sw = Stopwatch()..start();
    for (final check in checks) {
      final e = await check;
      if (e != null) _failure ??= e;
    }
    debugKeptChecks++;
    debugKeptCheckMs += sw.elapsedMicroseconds / 1000;
    // 记着的各批各自的核对都等过了（结果在上面记了）：画进去的图放掉
    for (final batch in List.of(_unverified)) {
      _checkBatch(batch, verified: true);
    }
    final failure = _failure;
    if (failure != null) throw failure;
  }

  /// 松手：每个目标一张独立的整图（和这个组件在输出空间的覆盖率）——放进缓存的图都得是独立的，从实时会话进缓存的
  /// 图都经过另存。带着格子的目标把「底图 + 格子」另存成一张（整层的目标在这里才读回一次）；会话自己整块画出来、
  /// 之后没有再并过补丁的目标，它的图还带着那一次渲染的绘制记录，也另存
  Future<void> _wholeTargets() async {
    for (final t in _targets) {
      if (_closed) return;
      final under = t.underlay;
      if (under != null && t.cells.isNotEmpty) {
        final merged = t.shown ?? await _merge(t.rect, under, const [], cells: t.cells);
        t.shown = null;
        final whole = await detachImage(merged);
        t.underlay = whole;
        _retired
          ..add(under)
          ..addAll(t.cells.values);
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
        if (cov != null) _retired.add(cov);
        _retired.addAll(t.covCells.values);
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
    final done = _tail.then(
      (_) => _whileOpen(() async {
        try {
          return await _commit(stroke);
        } on DocRenderCancelled {
          // 调用方不要了（[cancel]、请求的 isCancelled）：没有可晋升的
          return LivePromotion(const {}, Future.value());
        } on ui.PictureRasterizationException catch (e) {
          _failure ??= e;
          rethrow;
        }
      }),
    );
    _tail = done.then<void>((_) {}, onError: (Object _) {});
    return done;
  }

  Future<LivePromotion> _commit(Stroke stroke) async {
    if (_closed) return LivePromotion(const {}, Future.value());
    try {
      if (!affects) return LivePromotion(const {}, Future.value());
      final failure = _failure;
      if (failure != null) throw failure;
      final last = _last;
      if (last == null || !identical(last, stroke) || !_realShown) {
        // 还没出过真实结果（一直是笔迹）：这里一定要算出真实结果再晋升——先等后台的备料（它会换掉手头的覆盖率），
        // 缺的照 7b 第三段的做法现备
        final p = _preparing;
        if (p != null) await p;
        if (_closed) return LivePromotion(const {}, Future.value());
        (await _update(stroke, force: true))?.dispose();
      }
      // 调用方不要了（换了图、预览区销毁了）：不往缓存里放
      bool gone() => _closed || (_req.isCancelled?.call() ?? false);
      if (gone()) return LivePromotion(const {}, Future.value());
      await _settle(stage: false);
      await _wholeTargets();
      // 到这里为止要查的图都交给栅格线程了：核对先排上、不等，下面算提交后的键的时候栅格线程在执行它们
      final checks = _startReleaseChecks([for (final t in _targets) ...[?t.underlay, ?t.covUnder]]);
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
        debugOutputLod: _req.debugOutputLod,
        isCancelled: _req.isCancelled,
        transient: _req.transient,
      );
      // 还没有源点的污点修复不在渲染图里（提交后的渲染同样跳过它们）
      final doc = spec.document(committed);
      final pc = _ex._plan(creq, doc, cache: _ex.cache);
      // 这个执行状态只用来算提交后的键，像素是会话开着的时候算的。请求里影响像素的属性在这期间变了（全尺寸的像素
      // 挂到了源图上：比那张图细的规范层、降噪的做法跟着变；调试开关变了）：键是「现在」的，像素是「那时」的，
      // 放进去就是键相同、像素不同。不晋升，提交后的文档照常渲染。快照的 LUT 换过（[_snapshotLutsChanged]）也一样
      //
      // 带颜色门的画笔笔画的参照色变了（这一笔修饰写到了它们的点上，[_touchesGated] 没有判出来）：同样不晋升
      final refsMoved = _gatedBrushes.any(
        (c) => c.strokes.any((s) => pc.run.keys.refKey(s) != _base.run.keys.refKey(s)),
      );
      if (pc.run.pixelProps != _props || _snapshotLutsChanged || refsMoved) {
        pc.run.disposeAll();
        debugUnpromoted++;
        return LivePromotion(const {}, Future.value(), promoted: false);
      }
      final finals = <TileRect, ({ui.Image image, int key})>{};
      BrushComponent? comp;
      List<TileRect>? regions;
      try {
        pc.run.adoptLutSerials(_run);
        final crun = pc.run;
        final kind = pc.tap.kind == DocTapKind.mask ? CacheKind.mask : CacheKind.finalTile;
        final node = _liveNode == null
            ? null
            : pc.nodes
                  .whereType<CoverageWarpNode>()
                  .where((n) => n.local == _liveNode.local && n.component.id == _liveNode.component.id)
                  .firstOrNull;
        comp = node?.component as BrushComponent?;
        // 这个组件在输出空间的覆盖率：提交后的图里用得上它的目标（蒙版显示；出效果时这个局部调整在这里不为 0）
        bool wantsCov(_LiveTarget t) =>
            node != null &&
            t.underlay != null &&
            t.covKnown &&
            crun.checkpoints &&
            (pc.tap.kind == DocTapKind.mask || !crun.maskIsZeroOn(node.local, t.rectH));
        // 要等的事先做完（落笔前处处为 0、这一笔也没有碰到的目标：另存一张透明的覆盖率），做完再问一次调用方还要
        // 不要。下面往缓存里放的那一段没有 await：换图、预览区销毁落在晋升当中时，要么都放了，要么一样都不放
        for (final t in _targets) {
          if (!wantsCov(t) || t.covUnder != null) continue;
          final blank = await detachImage(await _merge(t.rectH, null, const []));
          t.covUnder = blank;
          if (checks.isNotEmpty) checks.add(verifyDeferredPasses([blank]));
          if (gone()) {
            pc.run.disposeAll();
            return LivePromotion(const {}, Future.value());
          }
        }
        // 进缓存、交给画面之前：各个目标的整图和覆盖率，连同这一笔还没有查过的补丁，查一次栅格化失败（失败 = 抛：
        // 什么都不放，调用方照「晋升出错」处理）
        await _verifyAll([
          for (final t in _targets) ...[
            if (t.underlay != null) t.underlay!,
            if (t.covUnder != null) t.covUnder!,
          ],
        ], checks);
        if (gone()) {
          pc.run.disposeAll();
          return LivePromotion(const {}, Future.value());
        }
        for (final t in _targets) {
          final under = t.underlay;
          if (under == null) continue;
          final key = crun.keys.finalKey(pc.tap, t.rectH, t.rect);
          if (key != t.baseKey || t.changed) {
            finals[t.rect] = (image: under.clone(), key: key);
            if (crun.checkpoints) {
              crun.store(kind, key, under.clone(), at: t.rect);
              // 这个目标读的快照的画面记成它的来源（照常渲染时也是）
              for (final k in t.snapKeys.values) {
                if (crun.cache!.contains(CacheKind.snapshot, k)) crun._snapRead.add((CacheKind.snapshot, k));
              }
              crun.linkOutput(kind, key, pc.nodes, pc.tap, t.rect, _layer);
            }
          }
          // 带颜色门的别的画笔组件：这一笔修饰没有碰到它们（[_touchesGated]），覆盖率没变，键随规范层变了
          if (crun.checkpoints) {
            for (final MapEntry(key: n, value: img) in t.covO.entries) {
              final c = n.component;
              if (c is! BrushComponent || !DocGraphBuilder.gates(c)) continue;
              crun.store(CacheKind.mask, crun.keys.covOKey(c, t.rectH), img.clone(), at: t.rectH);
            }
          }
          if (wantsCov(t)) {
            crun.store(CacheKind.mask, crun.keys.covOKey(node!.component, t.rectH), t.covUnder!.clone(), at: t.rectH);
          }
        }
        // 规范层上要存回去的覆盖率：这一笔用过的那些块（整块的、笔尖周围的）上补画这一笔。组件原来没有笔画时
        // 就是这一笔，在各个目标要读的那一块上画
        if (comp != null && crun.checkpoints) {
          final cb = crun._covBounds;
          final hadStrokes = _baseComp != null && _baseComp.strokes.isNotEmpty;
          regions = hadStrokes ? List.of(_usedCov) : [_coverageRegion(crun, _targets, pc.nodes) ?? cb];
          final mine = comp.strokes.where((s) => s.id == stroke.id).firstOrNull;
          if (mine != null) _gate?.handTo(crun, mine);
        }
      } catch (_) {
        pc.run.disposeAll();
        for (final f in finals.values) {
          f.image.dispose();
        }
        rethrow;
      }
      // 规范层的覆盖率：在用过的那些块上补画这一笔、放进缓存（照常等；**晋升不等它**：画面换上去就算晋升完，
      // 下一笔要现备覆盖率之前先等它，[_storing]）。落笔前缓存里没有整块的、这一笔也没有用过整块的：整块的留给
      // 空闲时的备料
      final c = comp, rgs = regions;
      final before = _storing[_ex];
      final lr = _retouch;
      final Future<void> stored;
      if (lr != null && lr.pinned && pc.run.checkpoints) {
        // 修饰笔画：规范空间那一侧（检查点另拷一份：会话自己的随会话释放）
        stored = _storeCanon(pc, lr.detached(), stroke, before);
      } else if (c == null || rgs == null || rgs.isEmpty) {
        pc.run.disposeAll();
        stored = Future<void>.value();
      } else {
        stored = () async {
          try {
            if (before != null) await before;
            final gate = debugBeforeStore;
            if (gate != null) await gate();
            _ex.cache?.markPainting([DocRenderExecutor.coverageLineage(c)]);
            // 小块先（下一笔多半就落在这附近）
            rgs.sort((a, b) => a.area.compareTo(b.area));
            for (final rg in rgs) {
              await pc.run.step();
              (await pc.run._coverageOn(c, rg)).image.dispose();
            }
          } on DocRenderCancelled {
            // 调用方不要了
          } catch (e) {
            // 只是预先放好：失败了下一笔照常现画
            debugPrint('[LiveSession] coverage not promoted: $e');
          } finally {
            pc.run.disposeAll();
          }
        }();
      }
      if (!identical(stored, before)) {
        final mine = stored.catchError((Object _) {});
        _storing[_ex] = mine;
        mine.whenComplete(() {
          if (identical(_storing[_ex], mine)) _storing[_ex] = null;
        });
      }
      return LivePromotion(finals, stored);
    } finally {
      _close();
    }
  }

  /// 修饰笔画松手之后规范空间那一侧（[commit] 的 `coverageStored`；**晋升不等它**，画面换上去就算晋升完）：在备好
  /// 的那一块上把整笔画一次（与每帧同一段代码，照常等），得到提交后的文档在这一块上的内容——
  /// - 按提交后的键存成合成图（`_Run.canonImageKey`）：下一笔开会话时直接命中，它「这一笔之前的内容」就是这一张；
  ///   整层的那一张就是整图渲染要的整层修饰结果（之后在适应窗口改调色，不再把全部修饰笔画重画一遍）；
  /// - 这一笔的单元整个落在这一块里的，各自的补丁按 `RetouchUnit.key` 存进去（之后按 tile 渲染直接取）。
  /// 层不透明度 < 1、要现拼段输入、这一笔读到备好的范围之外的不做：之后的渲染照常现算。[lr]：检查点的另一份拷贝，
  /// 归这里
  Future<void> _storeCanon(_Prepared pc, _LiveRetouch lr, Stroke stroke, Future<void>? before) async {
    final crun = pc.run;
    try {
      if (before != null) await before;
      final gate = debugBeforeStore;
      if (gate != null) await gate();
      final plan = crun.plan;
      // 层不透明度 < 1：这一笔后面还有这一层的混合补丁，它自己的补丁不是这一块上最终的内容，下一笔「之前的内容」
      // 也不是「全部单元」——不存
      if (plan == null || lr.opacity < 1) return;
      RetouchStroke? rs;
      final mine = <RetouchUnit>[];
      for (final u in plan.units) {
        if (u.stroke?.id == stroke.id) {
          rs = u.stroke;
          mine.add(u);
        }
      }
      final region = lr.region;
      if (rs == null || plan.overlapping(region).isEmpty) return;
      if (lr.rt.hasMembranes) {
        await _storeHeal(crun, plan, lr, mine, stroke);
        return;
      }
      final cache = crun.cache!;
      final key = crun.canonImageKey(plan, region, null);
      final patches = [
        for (final u in mine)
          if (region.contains(u.rect) && !cache.contains(CacheKind.patch, u.key)) u,
      ];
      if (patches.isEmpty && cache.contains(CacheKind.retouched, key)) return;
      if (!crun.liveRetouchReady(lr, region, rs)) return;
      await crun.step();
      final whole = await detachImage(await crun.liveRetouchRegion(lr, region, rs, deferred: false));
      try {
        crun.store(CacheKind.retouched, key, whole.clone());
        for (final u in patches) {
          await crun.step();
          final patch = await detachImage(await cropRegion(whole, region, u.rect));
          crun.store(CacheKind.patch, u.key, patch, priority: CachePriority.normal);
        }
        debugCanonStored++;
      } finally {
        whole.dispose();
      }
    } on DocRenderCancelled {
      // 调用方不要了
    } catch (e) {
      // 只是预先放好：失败了之后的渲染照常现算
      debugPrint('[LiveSession] retouch not promoted: $e');
    } finally {
      lr.dispose();
      crun.disposeAll();
    }
  }

  /// 修复的一笔松手之后规范空间那一侧（[_storeCanon]）：**不重算**——追上最后一个点的那一次更新算好的补丁和两张膜
  /// （[_LiveRetouch.heal]）另存成独立的图，按提交后的计划里这一笔的单元的键放进缓存：膜（`RetouchUnit.membraneKey`，
  /// `CacheKind.membrane`）、补丁（`RetouchUnit.key`）、开会话时备的那一块上的合成图（下一笔在同一处开的会话的检查点；
  /// 整层的那一张就是整图渲染要的修饰结果）。不存的：层不透明度 < 1、现拼过段输入（[_HealPatch.asUnit]）、最后一次
  /// 更新没有追上最后一个点（[commit] 里补的那一帧出了错）
  Future<void> _storeHeal(_Run crun, RetouchPlan plan, _LiveRetouch lr, List<RetouchUnit> mine, Stroke stroke) async {
    final hp = lr.heal, before = lr.before;
    if (hp == null || before == null || !hp.asUnit || hp.stroke.points.length != stroke.points.length) return;
    // 修复不切块：一笔一个单元，矩形就是它的覆盖率矩形
    if (mine.length != 1 || mine.single.piece || mine.single.rect != hp.rect) return;
    final u = mine.single;
    final cache = crun.cache!;
    final mk = u.membraneKey;
    if (mk != null && hp.membranes.length == 2) {
      final keys = [contentKey(['membrane', mk, 0]), contentKey(['membrane', mk, 1])];
      if (!keys.every((k) => cache.contains(CacheKind.membrane, k))) {
        await crun.step();
        final pair = <ui.Image>[];
        try {
          for (final m in hp.membranes) {
            pair.add(await detachImage(m.clone()));
          }
        } catch (_) {
          for (final m in pair) {
            m.dispose();
          }
          rethrow;
        }
        for (var i = 0; i < 2; i++) {
          crun.store(CacheKind.membrane, keys[i], pair[i], priority: CachePriority.normal);
        }
      }
    }
    if (!cache.contains(CacheKind.patch, u.key)) {
      await crun.step();
      crun.store(CacheKind.patch, u.key, await detachImage(hp.image.clone()), priority: CachePriority.normal);
    }
    // 合成图：开会话时备的那两块（下一笔在同一处开的会话要的就是它们；修复读的那一侧是「目标和源」的外包，这一笔
    // 也落在里面）。涂抹中扩过的范围包着它们：从手头的图里裁
    for (final region in [lr.region0, ?lr.srcRegion0]) {
      final from = [before, ?lr.src].where((c) => c.rect.contains(region)).firstOrNull;
      if (from == null || plan.overlapping(region).isEmpty) continue;
      final key = crun.canonImageKey(plan, region, null);
      if (cache.contains(CacheKind.retouched, key)) continue;
      await crun.step();
      final whole = await detachImage(
        await drawToRect(region, wide: crun.wide, (c) {
          drawPixels(c, from.image, from.rect);
          drawPixels(c, hp.image, hp.rect);
        }),
      );
      crun.store(CacheKind.retouched, key, whole);
    }
    debugCanonStored++;
  }

  /// 测试：修饰笔画松手之后规范空间那一侧存回去了几次（所有会话合计）
  @visibleForTesting
  static int debugCanonStored = 0;

  /// 各个目标合起来要读的那一块覆盖率（规范层像素网格上的矩形）；有目标算不出输入区域、或者合起来太大时为 null
  /// （= 整幅）
  ///
  /// 整层的目标按这一层的各个 tile 合起来算（与空闲时的备料 `DocRenderExecutor.prewarmCoverage` 同一个算法：它画的
  /// 整块才包得住这里要的）
  static TileRect? _coverageRegion(_Run run, List<_LiveTarget> targets, List<DocNode> nodes) {
    final cb = run._covBounds;
    final layer = run._outputLayer;
    final rects = <TileRect>[
      for (final t in targets)
        if (t.rectH == layer)
          for (final id in TileLayer.output(run.chain.outputSize, run.k).tiles)
            run.withHalo(nodes, TileLayer.output(run.chain.outputSize, run.k).rectOf(id), layer)
        else
          t.rectH,
    ];
    TileRect? region;
    for (final rect in rects) {
      final r = rect == layer ? null : run.keys.coverageInput(rect);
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

  /// 放弃（待定的一笔被放弃、指针取消、视口变了要另开一个）：补丁都丢掉，这一笔什么都不晋升。可以重复调用。
  ///
  /// **任何时刻都可以调**，包括 [update] / [commit] / [prepare] 正在进行的时候：那一次调用在它的下一个检查点结束
  /// （[update] 交出 null、[commit] 交出空的晋升，不抛异常；它已经做完、按内容键放进缓存的检查点留着——那是那些键
  /// 的正确内容），会话的图和执行状态在它返回之后释放（[_whileOpen]）。没有调用在进行时当场释放
  void cancel() => _close();

  void _close() {
    if (_closed) return;
    _closed = true;
    DocRenderExecutor.debugLiveSessions--;
    if (_inFlight == 0) _release();
  }

  bool _released = false;

  /// 会话的图和两个执行状态放掉：会话结束了，而且没有还在进行的调用（[_whileOpen]）
  void _release() {
    if (_released) return;
    _released = true;
    for (final p in [..._patches, ..._covPatches]) {
      p.image.dispose();
    }
    _patches.clear();
    _covPatches.clear();
    for (final t in _targets) {
      t.dispose();
    }
    for (final img in [..._retired, ..._frameInputs, for (final batch in _unverified) ...batch.inputs]) {
      img.dispose();
    }
    _retired.clear();
    _frameInputs.clear();
    _unverified.clear();
    _baseCov?.image.dispose();
    _baseCov = null;
    _fold?.dispose();
    _fold = null;
    _retouch?.dispose();
    _gate?.dispose();
    _live.run.liveSnapshot = null;
    _live.run.disposeAll();
    _base.run.disposeAll();
    _snapRun?.disposeAll();
  }
}

/// 两张渲染图（落笔前的、放进一笔修饰笔画之后的）从 `warp` 起是不是相同：节点一一对应、内容相同，调色的抖动和
/// 各个局部调整的次序也相同。修饰笔画只改规范空间的节点
bool _liveSameSuffix(_Prepared a, _Prepared b) {
  if (a.run.developDithers != b.run.developDithers) return false;
  final aa = a.run.applyNodes, ba = b.run.applyNodes;
  if (aa.length != ba.length) return false;
  for (var i = 0; i < aa.length; i++) {
    if (aa[i].id != ba[i].id) return false;
  }
  final ia = a.nodes.indexWhere((n) => n is GeometryWarpNode), ib = b.nodes.indexWhere((n) => n is GeometryWarpNode);
  if (ia < 0 || ib < 0 || a.nodes.length - ia != b.nodes.length - ib) return false;
  for (var i = 0; ia + i < a.nodes.length; i++) {
    final x = a.nodes[ia + i], y = b.nodes[ib + i];
    if (x.kind != y.kind || x.id != y.id || x.fp != y.fp) return false;
  }
  return true;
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
