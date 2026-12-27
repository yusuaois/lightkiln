part of 'doc_executor.dart';

/// Puts the stroke so far into a document.
///
/// Live frames show its result, and pointer up commits its result, so the last frame equals the
/// committed document. Must be a pure function: equal inputs give documents with equal content.
typedef LiveStrokeApply = EditDocument Function(EditDocument base, Stroke stroke);

/// An image that a live session draws into: a rectangle of the output layer (a tile or the whole
/// layer) and what it showed at pointer down.
@immutable
class LiveTarget {
  /// Pixel rectangle in the output layer at the LOD of the session.
  final TileRect rect;

  /// What this rectangle shows now: the document before the stroke. Null when not rendered yet; the
  /// session then draws it. The session keeps a clone, and the caller still owns this one.
  final ui.Image? image;

  /// Content key of [image], if known. An image whose key differs from the one of the document
  /// before the stroke shows an older document and counts as absent. Without a key, the caller
  /// guarantees that the image matches.
  final int? key;

  const LiveTarget(this.rect, {this.image, this.key});
}

/// Part of the committed coverage ([LiveSession._baseCov]). `tail` holds the last committed strokes
/// that the image does not contain yet, because they are still being stored after pointer up. Each
/// frame draws them on top first.
typedef _CovBase = ({ui.Image image, TileRect rect, TileRect valid, List<Stroke> tail});

/// A block of committed coverage being drawn: the key of its canonical frame, its component
/// (`coverageLineage`) and the block. `done` completes when it is drawn or has failed.
typedef _DrawingBlock = ({int frame, int lineage, TileRect block, Future<void> done});

/// A patch: the new content of [rect] in the output layer. [image] has the size of [rect].
class _LivePatch {
  final TileRect rect;
  final ui.Image image;
  const _LivePatch(this.rect, this.image);
}

/// What a live session shows right now. The object owns its image handles; call [dispose] after
/// use.
///
/// Holds only **whole images**: one for each changed target, with the patches merged in, which
/// replaces the image on screen. Patches are not handed out: a small image drawn separately does
/// not scale to the same pixels as the merged one, because its mipmap grid starts at its own origin
/// and its edge texels clamp. It would leave rectangular marks during the stroke, and the picture
/// would change again when merged.
class LiveOverlay {
  /// Changed targets: rectangle → current whole image.
  final Map<TileRect, ui.Image> images;

  /// Whether the real result is not available in this frame, because what the stroke needs is not
  /// prepared yet (see [LiveSession.prepare]). The screen then shows the trace of the stroke.
  final bool pending;

  const LiveOverlay(this.images, {this.pending = false});

  /// A [pending] overlay without images.
  static const notReady = LiveOverlay({}, pending: true);

  void dispose() {
    for (final img in images.values) {
      img.dispose();
    }
  }
}

/// Result of [LiveSession.commit].
class LivePromotion {
  /// Targets whose key changed with the commit: rectangle → committed image, owned by the caller,
  /// and its content key. With a cache, the images are already stored under these keys.
  final Map<TileRect, ({ui.Image image, int key})> finals;

  /// Completes when the committed coverage of the component is in the cache, where the next stroke
  /// continues from it. Completes immediately when there is nothing to store.
  final Future<void> coverageStored;

  /// Whether the results were handed over under the keys of the committed document.
  ///
  /// False when the request properties or snapshot LUTs no longer match those at the start of the
  /// session ([LiveSession.commit]). [finals] is then empty although the content changed, and the
  /// caller must keep the last frame of the stroke until a normal render replaces it. True with
  /// empty [finals] means that the stroke changed no target.
  final bool promoted;

  const LivePromotion(this.finals, this.coverageStored, {this.promoted = true});

  void dispose() {
    for (final f in finals.values) {
      f.image.dispose();
    }
  }
}

/// A batch of images not yet checked for rasterization failures ([LiveSession._stage]).
class _Unverified {
  /// Images that are kept by the targets of the session. When replaced later they move to the
  /// [inputs] of a later batch. Batches are checked in order, so all of them are alive during the
  /// check of this one.
  final List<ui.Image> kept;

  /// Images drawn into [kept] that nobody holds any more (patches, replaced underlays and cells).
  /// Disposed after the check.
  final List<ui.Image> inputs;

  /// The check of this batch when nothing waits for it (`verifyDeferredPasses`,
  /// [LiveSession._verifyLater]). Null when checked immediately.
  Future<Object?>? check;

  _Unverified(this.kept, this.inputs);
}

/// A composited part of the canonical layer: the checkpoint that a live session prepares for
/// retouch strokes (`_Run.canonImageCached`, `canonImage`).
///
/// Shows the base and the selected units on [rect] of the layer, or a part of the base alone. [key]
/// is its cache entry, or null when unknown or not cached.
class _CanonImage {
  final ui.Image image;
  final TileRect rect;
  final (CacheKind, int)? key;
  const _CanonImage(this.image, this.rect, this.key);

  _CanonImage clone() => _CanonImage(image.clone(), rect, key);
}

/// The latest result of a heal stroke so far (`_Run.liveHealPatch`): the content before the stroke
/// and the stroke on its whole coverage rectangle [rect], in canonical pixels, and the two
/// membranes (target and source, empty when none was solved).
class _HealPatch {
  /// The stroke it was computed from.
  final Stroke stroke;
  final TileRect rect;
  final ui.Image image;
  final List<ui.Image> membranes;

  /// Whether [image] is the patch that a cold render computes for this stroke (content of
  /// `RetouchUnit.key`) and [membranes] are its membranes, so that both can be cached under the
  /// committed keys. False with layer opacity below 1, where [image] is mixed content, and after
  /// compositing a segment input on the fly.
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

/// What a live session needs for a **retouch stroke** (clone, history brush, heal): its layer, how
/// it relates to the existing strokes of the layer, and canonical checkpoints.
///
/// The stroke is always appended to the last rendered retouch layer
/// (`EditDocument.appendRetouchStroke`). All units of the plan before the stroke therefore precede
/// it, except the trailing mix patches of this layer (opacity below 1).
///
/// Checkpoints are composited parts of the canonical layer, taken from the cache or computed by
/// `LiveSession.prepareAhead`:
/// - [before]: the content before the stroke (the base and all units except the mix patches of this
///   layer) on [region], which is what all targets read.
/// - [src]: the same content on what clone reads, [region] shifted by the offset. When close, it is
///   joined with [region] and [srcRegion] is null.
/// - [snap]: the content of the history brush snapshot on [region].
/// Downstream needs no checkpoint after the `warp`, because every frame starts there from this
/// canonical part. It only needs the output-space coverage of the other local adjustments.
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

  /// Margin in pixels around what the targets read. A patch computes its own input region
  /// (`TileKeyer.canonInput`, with a margin and rounded outward), which can exceed that of the
  /// target by a pixel or two.
  static const int kMargin = 8;

  final _Prepared base;
  final _Prepared live;
  final RetouchToolRuntime rt;

  /// The retouch layer of the stroke and its opacity.
  final NodeId layerId;
  final double opacity;

  /// Plan of the document before the stroke. Empty without retouch segments.
  final RetouchPlan plan;

  /// Prepared region and the separately prepared source region. [cover] extends them when a heal
  /// stroke leaves them. [region0] is the region at the start of the session.
  TileRect region;
  TileRect? srcRegion;
  late TileRect region0;
  TileRect? srcRegion0;

  /// Heal: latest patch and membranes of the stroke so far. `LiveSession` replaces it in every
  /// update; owned by this object.
  _HealPatch? heal;

  /// Clone and history brush: folded result of the chunks that are already final, owned by this
  /// object. Heal does not use it, because its membrane is solved for the whole stroke in every
  /// update.
  StrokeFold? fold;

  /// Extra margin in pixels when [cover] extends the prepared range, so that the next few updates
  /// do not extend it again.
  static const int kGrow = 128;

  /// History brush: id of the snapshot, its sub-document with canonical-space nodes, and its plan.
  final NodeId? snapshotId;
  final ({EditDocument doc, List<DocNode> prefix})? snapDoc;
  final RetouchPlan? snapPlan;

  /// Existing strokes in the last segment of this layer: their targets in C pixels
  /// (`retouchTargetBounds`, for the segment test), the pixel rectangles of their units on the
  /// canonical layer, and the segment number.
  final List<ui.Rect> lastSegTargets;
  final List<TileRect> lastSegRects;
  final int? lastStage;

  /// Whether the plan before the stroke has stroke units, or mix patches, in this layer.
  final bool hasLayerUnits;
  final bool hasMixUnits;

  _CanonImage? before, src, snap;

  bool _notMix(RetouchUnit u) => !(u.isMix && u.layer == layerId);

  /// Selects the content before the stroke: everything except the trailing mix patches of this
  /// layer. Null when there are none, which gives the key of all units.
  bool Function(RetouchUnit u)? get beforeFilter => hasMixUnits ? _notMix : null;

  /// Selects the segment input when the stroke joins the last segment of this layer: also leaves
  /// out the stroke units of that segment.
  bool srcJoin(RetouchUnit u) => _notMix(u) && !(u.layer == layerId && !u.isMix && u.stage == lastStage);

  /// Selects the layer input: units of earlier layers.
  bool otherLayers(RetouchUnit u) => u.layer != layerId;

  bool get pinned => before != null && (srcRegion == null || src != null) && (snapDoc == null || snap != null);

  /// Cache entries of the checkpoints. The caller keeps them in the cache while the brush tool is
  /// over the photo.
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
    // [reach] (`retouchReach` of `DocRenderExecutor.beginLive`) is how far the coverage rectangle
    // of the stroke extends beyond its points, in C pixels.
    final reachPx = reach <= 0
        ? 0
        : (reach * math.max(frame.width / frame.extent.width, frame.height / frame.extent.height)).ceil();
    // Region that all targets read, computed as for tiled renders. It is the whole layer when it
    // cannot be computed or is too large, unless that does not fit in a texture.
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

  /// Returns the region to prepare for [x] and a separate one for what the stroke reads. Joins them
  /// when they are close, with less than half extra area. Heal reads the bounds of the target and
  /// its shape shifted to the source (`HealToolRuntime.readPixels`), so its separate region
  /// contains [x].
  static (TileRect, TileRect?) _regionsFor(RetouchToolRuntime rt, RetouchStroke s, TileRect x, RasterFrame frame) {
    final read = rt.readPixels(s, x, frame);
    if (read == null || x.contains(read)) return (x, null);
    final both = x.expandToInclude(read);
    return both.area <= x.area + x.area ~/ 2 ? (both, null) : (x, read);
  }

  /// Whether the prepared range contains the whole coverage rectangle [cov] of stroke [rs] and what
  /// it reads. Only for heal.
  bool covers(TileRect cov, RetouchStroke rs) {
    final b = before;
    if (b == null || !b.rect.contains(cov)) return false;
    final read = rt.readPixels(rs, cov, base.run.canonFrame);
    return read == null || (src ?? b).rect.contains(read);
  }

  /// Extends the prepared range by [kGrow], clipped to the layer, when it no longer contains the
  /// coverage rectangle [cov] of the stroke or what it reads. Only for heal. Computes the
  /// checkpoints as usual, with caching. Returns whether it was extended.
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

  /// Takes the checkpoints from the cache without GPU work. Returns whether all of them are
  /// present.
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

  /// Computes missing checkpoints, waiting and caching as usual. Returns the last image computed,
  /// or null when none was missing.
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

  /// Returns a copy with its own checkpoint handles, for storing canonical results in the
  /// background after pointer up. The session disposes its own.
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

/// Thrown by [LiveSession.update] when a retouch stroke gets close to brush strokes with a color
/// gate (Auto Mask). The pixels they read and their reference colors change, so the prepared
/// coverage no longer holds. The rest of the stroke has no live result and renders after pointer
/// up.
class LiveGateTouched implements Exception {
  const LiveGateTouched();
  @override
  String toString() => 'LiveGateTouched';
}

/// What a live session needs for a stroke painted into a brush component with a **color gate**
/// (Auto Mask).
///
/// A brush stroke does not change the canonical layer, so the whole stroke uses the same two
/// checkpoints, taken from the cache or computed by `LiveSession.prepareAhead`:
/// - [guide]: the guide image, the canonical layer on [region], with wide images narrowed to 8
///   bits. Every frame binds it whole.
/// - The RGBA8 pixels of the reference color level ([_Run._refLevelBytes], kept by [run]).
/// Each frame reads the reference colors of the new points ([refsOf]).
class _LiveGate {
  _LiveGate(this.run, this.tolerance, this.cover) : region = _regionOf(run, cover);

  /// Run of the document before the stroke.
  final _Run run;
  final double tolerance;

  /// Contains everything that frames draw and prepare from the committed coverage. On the canonical
  /// pixel grid; may extend outside the layer.
  TileRect cover;

  /// Part of the canonical layer needed to draw [cover], aligned outward to [kAlign], so that the
  /// sessions of the effect and of the mask overlay usually share it.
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

  /// Takes the checkpoints from the cache. Returns whether all of them are present.
  Future<bool> pinCached() async {
    run._cachedRefLevelBytes;
    if (guide == null) {
      final g = run.canonImageCached(_plan, run._denoiseNode, region, null);
      if (g != null) await _keep(g);
    }
    return pinned;
  }

  /// Computes what is missing, waiting and caching as usual. Returns the computed guide image, or
  /// null when it was present.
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

  /// Extends [cover] to contain [rect] and prepares the guide image again.
  Future<void> extend(TileRect rect) async {
    cover = cover.expandToInclude(rect);
    region = _regionOf(run, cover);
    guide?.image.dispose();
    guide = null;
    await pinCompute();
  }

  StrokePoints? _points;
  Uint8List _refs = Uint8List(0);

  /// Returns the reference colors for [points], the stroke so far. Reuses those of leading points
  /// that have not moved since the last call.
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

  /// Returns the gate for drawing [tail], the last committed strokes, and the live stroke [live]
  /// with reference colors [refs].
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

  /// Lends the guide image to [to], which then does not composite one for gated coverage.
  void lendGuide(_Run to) {
    final g = guide;
    if (g != null) to.keepGateGuide(g.image.clone(), g.rect);
  }

  /// Hands the guide image and the reference colors of [committed] to [to], the run of the
  /// committed document, so that it neither composites nor reads back to draw this stroke.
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

/// State of a target in the session.
class _LiveTarget {
  final TileRect rect;

  /// [rect] expanded by the sharpen halo and clipped to the layer: the range of the checkpoints.
  final TileRect rectH;

  /// Content key of this rectangle in the document before the stroke.
  final int baseKey;

  _LiveTarget(this.rect, this.rectH, this.baseKey);

  /// Underlay: the content before the stroke with the settled patches, as a detached image. Null
  /// when missing, which needs a full draw.
  ui.Image? underlay;

  /// Whole image shown now: [underlay] with the pending patches on top. Null when equal to
  /// [underlay].
  ui.Image? shown;

  /// Whether the content differs from the image that the caller gave.
  bool changed = false;

  /// Whether the session drew [underlay] or [covUnder] itself because the target had no image at
  /// pointer down. They still hold the record of that render and must be detached before caching:
  /// on Skia they would keep its intermediate textures alive (`rasterizePass`).
  bool underlayRaw = false;
  bool covRaw = false;

  ui.Image? get current => shown ?? underlay;

  /// Settled cells of targets larger than a tile (see [LiveSession._settle]). [rect] is divided
  /// into cells of [LiveSession.kCellEdge]; each detached image holds the current content of its
  /// cell and lies on top of [underlay]. [covCells] is the same for [rectH], on top of [covUnder].
  final cells = <TileRect, ui.Image>{};
  final covCells = <TileRect, ui.Image>{};

  /// Checkpoints that cover [rectH]: the image after the `warp` and the output-space coverage of
  /// the other textured components. A component is missing when its local adjustment is 0
  /// everywhere here.
  ui.Image? warped;
  final covO = <CoverageWarpNode, ui.Image>{};

  /// Checkpoints of history restore: snapshot pictures by local adjustment id, each a cached region
  /// that contains the needed range, with its rectangle in the output layer.
  ///
  /// For the adjustment that the stroke paints into, it covers [rectH]. For others it covers only
  /// where the mask may be nonzero, and is missing when it is 0 everywhere. [snapKeys] holds their
  /// cache keys.
  final snaps = <NodeId, ({ui.Image image, TileRect rect})>{};
  final snapKeys = <NodeId, int>{};

  /// The snapshot picture that [LiveSession._pin] computed last, one of [snaps].
  ui.Image? snapComputed;

  /// Whether the checkpoints are ready.
  bool pinned = false;

  /// Cache keys of the checkpoints, recorded by [LiveSession._pin]. Empty without a cache.
  List<(CacheKind, int)> keys = const [];

  /// Output-space coverage of the component that the stroke paints into, on [rectH]: the coverage
  /// before the stroke with the merged patches. Null with [covKnown] means 0 everywhere before the
  /// stroke (not created yet). Without [covKnown] the earlier coverage is unknown and there is no
  /// promotion.
  ui.Image? covUnder;
  bool covKnown = false;

  /// Disposes all images. Can be called repeatedly: once when the session ends and again when
  /// checkpoints still being prepared at that time are done.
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

/// A live session: renders a brush stroke while it is being painted, with the final renderer.
///
/// Each frame recomputes only the small part that the stroke changed. At pointer up the parts are
/// merged into the images they cover and cached under the keys of the committed document. The
/// render after the commit then hits everywhere and the picture does not move.
///
/// Each frame ([update]):
/// - Dirty rectangle in canonical space: the bounds of the points that were not final in the last
///   frame, in that frame and in this one ([LiveStrokeTracker]).
/// - Patch rectangle: conservative bounds in the output layer of all pixels that read the dirty
///   rectangle, expanded by the sharpen halo.
/// - Coverage: the committed coverage with the whole stroke so far (`StrokeRasterizer.rasterize`
///   with `base` and `region`, as in the coverage cache), warped to output space.
/// - Output-space nodes on the patch rectangle, with the same code as for tiles. Inputs are cropped
///   from the checkpoints: the image after the `warp` and the output-space coverage of the other
///   components.
/// - Merge: copies the patch exactly into the targets it covers and hands out whole images
///   ([LiveOverlay]).
/// Pixels outside the patch stay bit-identical, so each target always equals a render from scratch
/// of the document with the stroke so far. The passes are `deferred` (`rasterizePass`): the raster
/// thread runs them before showing the frame.
///
/// Each target keeps a detached underlay, and each frame draws the pending patches over it. After
/// [kSettleAfter] patches the image becomes the new underlay. Drawing on top of the last frame's
/// result instead would build an ever longer chain of images on Skia.
///
/// [DocRenderExecutor.beginLive] prepares the graph, keys, checkpoints and committed coverage,
/// possibly early, when a brush is selected. It builds the graph with a probe stroke, which shows
/// which component the stroke goes to and whether it changes the graph (first stroke of an empty
/// brush, a new local adjustment). If it does, dither and more changes, so the first frame redraws
/// all targets completely.
///
/// When the stroke does not affect this tap (its adjustment has no effect yet), [update] and
/// [commit] do nothing.
///
/// A session has one tap and one LOD; the effect and the mask overlay use separate ones. When the
/// viewport changes, the caller must [cancel] and open a new one. Calls of [update] must not
/// overlap.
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

  /// Request of the document before the stroke.
  final DocRenderRequest _req;
  final LiveStrokeApply _apply;

  /// The document before the stroke: prepares checkpoints and the committed coverage, waiting and
  /// caching as usual.
  final _Prepared _base;

  /// The document with the probe stroke: its nodes run in every frame, with deferred passes and
  /// without caching.
  final _Prepared _live;

  /// `CoverageWarp` node of the component that receives the stroke. Null when it is not a brush
  /// stroke of a local adjustment or does not affect this tap.
  final CoverageWarpNode? _liveNode;

  /// State for a retouch stroke. Null for other strokes and when it does not affect this tap (its
  /// layer is disabled, or a mask view that does not read the image). At most one of this and
  /// [_liveNode] is set.
  final _LiveRetouch? _retouch;

  /// State for a component with a color gate (Auto Mask), or null without one.
  final _LiveGate? _gate;

  /// The document with the probe stroke, which [_live] renders.
  final EditDocument _probed;

  /// The component that receives the stroke in the document before it. Null for a new component.
  final BrushComponent? _baseComp;

  /// Whether the stroke changes the structure of the render graph, so that the old content of the
  /// targets cannot be an underlay.
  final bool _rebase;
  final List<_LiveTarget> _targets;

  /// Committed coverage of the component, on which every frame draws the stroke. The image covers
  /// `rect` on the canonical pixel grid and is verified on `valid`, which lies inside `rect`. Null
  /// without committed strokes or before it is fetched ([_committedCoverageFor]).
  ///
  /// Uses the whole region when it is cached at pointer down, from `prewarmCoverage` or the
  /// promotion of the last stroke. Otherwise it draws the committed strokes on a bounded block
  /// around the brush tip ([_tipBlock]), with caching, and prepares the next block when the stroke
  /// leaves it. Never draws the whole coverage in the background during a stroke.
  _CovBase? _baseCov;

  /// Region that all targets read on the canonical pixel grid, or `_covBounds` for the whole layer.
  /// This is what whole committed coverage refers to.
  final TileRect? _covRegion;

  /// Request properties that affected pixels when the session began ([_Run.pixelProps] of the
  /// document before the stroke). Checkpoints and patches depend on them, so **promotion requires
  /// the same properties** ([_commit]).
  final ({int sourceKey, bool fullSource, int denoiseMode, bool transient, int k, int salt}) _props;

  /// For tests: how often a commit was not promoted because the request properties no longer
  /// matched, over all sessions.
  @visibleForTesting
  static int debugUnpromoted = 0;

  /// Ranges of committed coverage that this stroke used (`valid` of each block). At pointer up the
  /// stroke is drawn on them and they are stored under the committed strokes.
  final _usedCov = <TileRect>[];

  final LiveStrokeTracker _tracker;

  /// Folded result of the chunks of a local brush stroke that are already final ([_liveCoverage]).
  /// Holds only this stroke, so it stays valid when [_baseCov] moves to another block.
  StrokeFold? _fold;

  /// For tests: number of images in the folded result.
  @visibleForTesting
  int get debugFoldImages => (_fold ?? _retouch?.fold)?.debugImages ?? 0;

  /// Patches not yet settled into the underlay, and the output-space coverage of the component in
  /// those frames, each on the patch rectangle expanded by the halo.
  final _patches = <_LivePatch>[];
  final _covPatches = <_LivePatch>[];

  bool _closed = false;
  Future<void> _tail = Future.value();

  /// Stroke of the latest [update].
  Stroke? _last;

  /// Number of patches after which the current images of the targets become the new underlays. Each
  /// frame draws every pending patch once, so without this a long stroke would mean hundreds of
  /// draws. On Skia settling costs a readback per touched target.
  static const int kSettleAfter = 24;

  /// For tests: replaces [kSettleAfter].
  @visibleForTesting
  static int? debugSettleAfter;

  /// Cell size for settling targets larger than a tile (whole-layer base, whole mask overlay), see
  /// [_settle].
  static const int kCellEdge = 512;

  /// For tests: replaces [kCellEdge].
  @visibleForTesting
  static int? debugCellEdge;

  /// For measurements: does not assemble or hand out whole images for targets that settle by cells,
  /// to isolate that cost. **The picture is wrong during the stroke** and correct after pointer up.
  static bool debugNoAssemble = false;

  /// For measurements: how often whole images of targets that settle by cells were assembled during
  /// strokes, and their pixels, over all sessions.
  static int debugAssembles = 0;
  static int debugAssemblePixels = 0;

  static int get _cellEdge => debugCellEdge ?? kCellEdge;

  /// Whether a target of size [r] settles by cells. A tile with its sharpen halo does not.
  static bool _byCells(TileRect r) => r.area > (_cellEdge * 5 ~/ 4) * (_cellEdge * 5 ~/ 4);

  /// Splits [r] into cells of [kCellEdge], starting at its top-left corner.
  static Iterable<TileRect> _cellsOf(TileRect r) sync* {
    final e = _cellEdge;
    for (var y = r.top; y < r.bottom; y += e) {
      for (var x = r.left; x < r.right; x += e) {
        yield TileRect(x, y, math.min(x + e, r.right), math.min(y + e, r.bottom));
      }
    }
  }

  /// Whether the stroke affects this tap. Otherwise [update] and [commit] do nothing.
  bool get affects => _liveNode != null || _rebase || _retouch != null;

  /// Whether the stroke changes the structure of the render graph, so that the first frame redraws
  /// all targets.
  bool get rebases => _rebase;

  /// Content keys of the targets before the stroke, by rectangle.
  Map<TileRect, int> get baseKeys => {for (final t in _targets) t.rect: t.baseKey};

  /// For tests and measurements: frames, patches, fully redrawn targets, settled underlays, frames
  /// that fell back to whole targets, and total patch pixels.
  int debugFrames = 0;
  int debugPatches = 0;
  int debugFullTargets = 0;
  int debugSettles = 0;
  int debugFallbacks = 0;
  int debugPatchPixels = 0;

  /// How often the guide image of the color gate had to be extended and prepared again.
  int debugGuideExtends = 0;

  /// Number of cells detached, and of targets detached as a whole at pointer up.
  int debugCellSettles = 0;
  int debugWholeDetaches = 0;

  /// Committed coverage: number of blocks prepared around the brush tip, the time of each in ms,
  /// and cache hits, not counting the one at pointer down.
  int debugTipBlocks = 0;
  final debugTipBlockMs = <double>[];
  int debugCoverageHits = 0;

  /// Margin around the dirty area for the block at the brush tip, in canonical pixels. The block is
  /// then aligned outward to [kTipAlign].
  static const int kTipMargin = 384;
  static const int kTipAlign = 128;

  /// For tests and measurements: replace [kTipMargin] and [kTipAlign].
  static int? debugTipMargin;
  static int? debugTipAlign;

  /// For tests: patch rectangles of the latest frame.
  List<TileRect> debugLastRects = const [];

  _Run get _run => _live.run;
  TileRect get _layer => _run._outputLayer;
  NodeId? get _maskTap => _live.tap.kind == DocTapKind.mask ? _live.tap.local : null;

  // ---- Before pointer down ----

  /// Whether the checkpoints need the image after the `warp`. A mask view without a luminance range
  /// does not read it.
  static bool _needsWarped(_Prepared live) {
    final maskTap = live.tap.kind == DocTapKind.mask ? live.tap.local : null;
    final nodes = live.nodes;
    final maskHasRange = maskTap != null && nodes.any((n) => n is RangeMaskNode && n.local == maskTap);
    return nodes.any((n) => n is GeometryWarpNode) && (maskTap == null || maskHasRange);
  }

  /// Returns the components whose coverage target [t] needs as checkpoints.
  ///
  /// For a mask view these belong to the shown local adjustment. For the effect, adjustments that
  /// are 0 everywhere are left out. The component that receives the stroke is computed in every
  /// frame and not included.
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

  /// Returns the snapshot pictures that target [t] needs as checkpoints: the local adjustment, its
  /// snapshot and the range.
  ///
  /// The adjustment that the stroke paints into needs all of [_LiveTarget.rectH]. Others need only
  /// where the mask may be nonzero and are left out when it is 0 everywhere. A mask view reads
  /// none.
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

  /// Prepares the checkpoints of target [t] on its rectangle with halo: the image after the `warp`,
  /// the output-space coverage of the other components, and the snapshot pictures of history
  /// restore ([_wantedSnapshots]).
  ///
  /// Takes them from the cache or computes them, waiting and caching as usual. The first two run on
  /// [base]. Snapshot pictures run on [snapRun], the document with the probe stroke, which includes
  /// snapshots that the stroke adds.
  ///
  /// With [cacheOnly], missing ones are not computed and the target stays unprepared. Opening a
  /// session uses this: right after a pan it would otherwise render a whole batch of tiles before
  /// the first frame. Background preparation fills them in while the screen shows the trace.
  ///
  /// [canonReady] means that the caller has prepared the canonical region of this target
  /// ([_pinMissing]). Returns whether anything was computed, which leaves images in the run of
  /// [base] ([_dropPrepLeftovers]).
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
    // [liveWarp]: a retouch stroke computes the image after the `warp` from the canonical layer in
    // every frame, so the checkpoints leave it out.
    final needWarped = !liveWarp && _needsWarped(live);
    final wanted = _wantedCoverage(live, liveNode, t);
    final snaps = _wantedSnapshots(live, liveNode, t);
    t.snapComputed = null;
    // Keys come from the document before the stroke; the stroke does not affect these entries. For
    // a snapshot picture, both the key it is stored under and the key of the cached region found,
    // which can be larger.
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
    // Snapshot pictures come last. Their sub-graphs run on rectangles inside [t.rectH] and can crop
    // `warp` results and coverage with equal keys from the checkpoints above.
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

  /// Returns the run that computes missing snapshot pictures: the document with the probe stroke,
  /// waiting and caching as usual, unlike the per-frame run. Created on first use and kept until
  /// the session ends.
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

  /// Whether a LUT used by a snapshot was reloaded after the session began. Computed snapshot
  /// pictures then use the new content, while promotion keys use the load serials of the per-frame
  /// run ([_Run.adoptLutSerials]). This stroke is then not promoted.
  bool _snapshotLutsChanged = false;

  /// Returns [need] of the snapshot picture for a history restore node in a frame, from the
  /// checkpoints of the targets ([_Run.liveSnapshot]). Parts without a checkpoint are transparent:
  /// the mask is 0 there and they are not read.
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

  /// Disposes what preparing the checkpoints left in the run of the document before the stroke: the
  /// canonical region, component coverage ([_Run._covMemo]) and snapshot regions.
  ///
  /// The checkpoints themselves are held by the targets and the cache. That run lives until the
  /// session ends, and its images do not count toward the cache budget. Call it after all targets
  /// are done, because targets that read the whole coverage share one memoized image.
  void _dropPrepLeftovers() {
    _base.run.endBatch();
    _snapRun?.endBatch();
  }

  /// Prepares all targets that still lack checkpoints, together. Used before and after pointer down
  /// and by [_update] when a frame needs them.
  ///
  /// Tries the cache for each target first. The rest is computed as one batch: the canonical region
  /// is composited once, and each brush component is rasterized once on the joined region
  /// (`_Run.groupCoverage`). Target by target, a stroke would be drawn again for every target it
  /// touches. The result is bit-identical, because coverage depends only on the strokes that touch
  /// it and the `warp` samples by layer pixel.
  ///
  /// Returns the last checkpoint computed, still owned by the session, or null when nothing was
  /// computed.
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
        // Do not join when the region would need several batches because the whole layer does not
        // fit in a texture.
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
    // Canonical checkpoints of a retouch stroke. What the last stroke is storing after pointer up
    // ([_storeCanon]) is probably what is needed, so wait for it first.
    if (lr != null && !lr.pinned && !_closed) {
      final pending = _storing[_ex];
      if (pending != null) await pending;
      if (!_closed) last = await lr.pinCompute() ?? last;
    }
    final gate = _gate;
    if (gate != null && !gate.pinned && !_closed) last = await gate.pinCompute() ?? last;
    return last;
  }

  /// Cache keys of the checkpoints of all targets. Empty without a cache or when the stroke does
  /// not affect this tap. While the brush tool is over the photo, the caller holds them in the
  /// cache (`TileCache.holdEntries`), because a reopened session takes checkpoints only from there.
  List<(CacheKind, int)> get checkpointKeys => [
    for (final t in _targets) ...t.keys,
    ...?_retouch?.keys,
    ?_gate?.guide?.key,
  ];

  /// Whether checkpoints for the first frame are missing, of the targets or in canonical space
  /// (retouch strokes, color gate), so that [prepareAhead] has work to do.
  bool get needsPrepare => affects && _unpinned;

  bool get _unpinned =>
      _targets.any((t) => !t.pinned) || !(_retouch?.pinned ?? true) || !(_gate?.pinned ?? true);

  /// For tests and measurements: number of targets without checkpoints, and of all targets.
  int get debugUnpinnedTargets => affects ? _targets.where((t) => !t.pinned).length : 0;

  /// For tests and measurements: whether the canonical checkpoints of a retouch stroke are ready
  /// (null for other strokes), their total pixels, and their rectangles in the canonical layer.
  bool? get debugCanonPinned => _retouch?.pinned;
  List<TileRect> get debugCanonRects => [
    for (final c in [_retouch?.before, _retouch?.src, _retouch?.snap])
      if (c != null) c.rect,
  ];
  int get debugTargets => _targets.length;

  /// For tests and measurements: ranges of the canonical checkpoints to prepare for a retouch
  /// stroke, for the targets and for what the stroke reads.
  List<TileRect> get debugCanonPlanned => [?_retouch?.region, ?_retouch?.srcRegion];

  // ---- Frames ----

  /// Updates the stroke to [stroke], which extends the previous one. Returns what to show; the
  /// caller disposes it.
  ///
  /// Returns null when nothing changed, when the stroke does not affect this tap, or after [cancel]
  /// or [commit].
  Future<LiveOverlay?> update(Stroke stroke) {
    final done = _tail.then(
      (_) => _whileOpen(() async {
        try {
          return await _update(stroke);
        } on DocRenderCancelled {
          // Abandoned meanwhile ([cancel]): not an error, but no frame.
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

  // ---- Calls in progress and abandoning ----

  /// Number of calls ([update], [commit], [prepare]) that have not returned yet.
  int _inFlight = 0;

  /// Runs [body], a call of the session, and keeps its runs, targets, patches and coverage alive
  /// until it returns.
  ///
  /// [cancel] is synchronous and can happen while [body] awaits. When [body] resumes it still uses
  /// the run and puts new images into targets, so releasing at once would leak those and use
  /// disposed ones. [_close] therefore only sets a flag, and the last call to return does the
  /// [_release].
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
    // Trace fallback: before the first real result, if the committed coverage or checkpoints are
    // not ready, do not wait. Report that nothing is ready, so that the screen shows the trace and
    // the caller calls [prepare] after that frame. The first frame after that draws the whole
    // stroke so far. After the first real result this waits instead; callers that do not want to
    // wait ask [readyForNext] first.
    if (!_realShown && !force && !debugWaitForCoverage && !readyFor(stroke)) {
      _resync = true;
      debugPendingFrames++;
      if (!_prepareClock.isRunning && debugPrepareMs == null) _prepareClock.start();
      return LiveOverlay.notReady;
    }
    final run = _run;
    // Some targets still lack checkpoints (the frame at pointer up, or tests that wait for a
    // frame), so prepare them here. Wait for a running preparation first: both use the same run.
    while (_preparing != null) {
      await _preparing;
      if (_closed) return null;
    }
    // An underlay is being drawn on the same run. Wait for it; it stops once [_last] is set.
    if (_drawingUnderlay case final drawing?) {
      await drawing;
      if (_closed) return null;
    }
    if (_unpinned) {
      // Register this as the running preparation, so that [prepare] and [prepareAhead] wait for it.
      // Errors surface here, not for those that wait.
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
    // Range of the canonical layer to redraw in this frame, in whole pixels of the canonical grid.
    final ui.Rect? dirty;
    if (lags) {
      // Heal: recompute the whole stroke so far, because the membrane depends on the whole
      // boundary. Its whole coverage rectangle must be redrawn, which contains the previous one.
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
    // Targets without an underlay: draw them completely. The result is their current content.
    for (final t in fresh) {
      if (_closed) return null;
      await _drawUnderlay(t, stroke);
      rects.add(t.rect);
    }
    // Other targets: draw patches on the output bounds of the dirty rectangle and merge them.
    final added = <_LivePatch>[];
    if (dirty != null) {
      final ready = [for (final t in _targets) if (!fresh.contains(t)) t];
      final out = ready.isEmpty ? null : _outRectOf(dirty);
      List<TileRect> pieces;
      if (ready.isEmpty) {
        pieces = const [];
      } else if (out == null) {
        // No conservative bounds because some points have no preimage: redraw all targets in this
        // frame.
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
    // Targets touched by the patches of this frame: draw the pending patches over the underlay.
    // Targets drawn completely in this frame are already current.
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

  /// Brush components with a color gate in the document. Needed only for retouch strokes.
  late final List<BrushComponent> _gatedBrushes = [
    if (_retouch != null)
      for (final n in _base.nodes)
        if (n is CoverageRasterNode && n.gate != null) n.component,
  ];

  /// Extra texels of the reference level in [_touchesGated], for rounding and the antialiased edge:
  /// the rectangle of a retouch unit there exceeds the stroke bounds by a pixel or two.
  static const int kGateReach = 4;

  /// For tests: replaces the value above. With a very negative value no stroke counts as touching.
  @visibleForTesting
  static int? debugGateReach;

  /// How often [LiveGateTouched] was thrown in this process.
  @visibleForTesting
  static int debugGateTouches = 0;

  /// Whether the retouch stroke so far writes near brush strokes with a color gate. If not, the
  /// canonical pixels and reference texels that they read are unchanged and the prepared coverage
  /// stays valid. Tests bounds, so it can only err toward touching.
  bool _touchesGated(Stroke stroke) {
    if (_gatedBrushes.isEmpty) return false;
    final run = _base.run;
    final layer = run._canonLayer;
    final cov = retouchCoverageRect(stroke, run.canonFrame, halo: _retouch!.rt.coverageHalo(stroke));
    if (cov == null) return false;
    final r = cov.inflate((debugGateReach ?? kGateReach) * math.max(1, layer.width / run._refFrame.width).ceil());
    if (r.isEmpty) return false;
    // Points and pixels outside the layer use the texel at its edge, so a stroke that writes to the
    // edge also touches everything beyond it.
    const far = 1 << 20;
    final reach = TileRect(
      r.left <= 0 ? -far : r.left,
      r.top <= 0 ? -far : r.top,
      r.right >= layer.right ? far : r.right,
      r.bottom >= layer.bottom ? far : r.bottom,
    );
    return _gatedBrushes.any((c) => run._strokesIn(c, reach).isNotEmpty);
  }

  /// Draws target [t] completely as its underlay. A null [stroke] means an empty stroke before
  /// pointer down.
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

  /// Whether this is a heal stroke, whose results lag behind, because its membrane is solved for
  /// the whole stroke.
  ///
  /// Each [update] recomputes the **whole stroke so far** in dozens of passes and waits for them.
  /// The caller then calls again with the latest points, and the screen shows the last result with
  /// the newest part as a trace. Each result equals a cold render of the document with the stroke
  /// at that time, and the one that reaches the last point equals the committed document.
  bool get lags => _retouch?.rt.hasMembranes ?? false;

  /// For measurements: also defers the membrane and patch passes of heal, as if every frame
  /// computed one. **Measurements only**: these passes are not checked for rasterization failures.
  static bool debugHealDeferred = false;

  /// For tests and measurements: how often a heal stroke was recomputed, and how often its prepared
  /// range was extended.
  int debugHealUpdates = 0;
  int debugHealExtends = 0;

  /// Recomputes the patch of a heal stroke for the points so far and puts it in
  /// [_LiveRetouch.heal], from which this update composites canonical content
  /// (`_Run.liveHealRegion`). Extends the prepared range first if needed ([_LiveRetouch.cover]).
  ///
  /// Returns the range to redraw in canonical pixels: the whole coverage rectangle of the stroke.
  /// Null when the stroke has not changed or does not touch the canonical layer.
  Future<ui.Rect?> _healAdvance(_LiveRetouch lr, Stroke stroke) async {
    final have = lr.heal;
    // A stroke only grows, so an equal number of points means the same stroke.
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
    // Earlier deferred passes may still refer to the replaced image, but their display lists keep
    // the texture alive, so it can be disposed.
    have?.dispose();
    return next?.rect.toRect();
  }

  /// Extends the dirty rectangle by what the coverage rectangle of the stroke has newly enclosed
  /// when the layer opacity is below 1.
  ///
  /// The opacity mix covers the **whole coverage rectangle** (mix units of `RetouchPlan`), not only
  /// pixels with nonzero coverage, and on Impeller mix(x, x) does not always round back to x (see
  /// `_Run._retouch`). Newly enclosed pixels have coverage 0 and are outside the dirty rectangle of
  /// [LiveStrokeTracker], but a cold render mixes them, so they would differ by one level.
  ///
  /// Takes the bounds of the added L-shaped range, up to the whole coverage rectangle for a
  /// diagonal stroke.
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

  /// Coverage rectangle that the session has already drawn, for [_withMixGrowth]. In canonical
  /// pixels; null before the first frame.
  TileRect? _mixRect;

  LiveOverlay _overlay() => LiveOverlay({
    for (final t in _targets)
      if (t.changed && t.current != null) t.rect: t.current!.clone(),
  });

  // ---- Trace fallback ----

  /// Whether a real result has been shown. Later frames are then always real and [_update] waits
  /// for what is missing.
  bool _realShown = false;

  /// Whether a trace was shown, so that the next real result must draw the whole stroke so far.
  bool _resync = false;

  /// The running preparation: [prepare], [prepareAhead], [prepareNext], or the part of [_update]
  /// that prepares checkpoints. Only one runs at a time, because they share a run.
  Future<void>? _preparing;

  /// For tests: [update] waits for missing coverage and checkpoints instead of reporting that
  /// nothing is ready, so that every frame has a real result.
  static bool debugWaitForCoverage = false;

  /// For tests: awaited before background preparation starts, to get more frames without a result.
  @visibleForTesting
  static Future<void> Function()? debugBeforePrepare;

  /// For tests: awaited before [prepareNext] starts, per session.
  @visibleForTesting
  static Future<void> Function(LiveSession)? debugBeforePrepareNext;

  /// For tests: awaited after a block of committed coverage is registered as being drawn and before
  /// it is drawn.
  @visibleForTesting
  static Future<void> Function(LiveSession)? debugWhileDrawing;

  /// For tests: awaited before coverage is stored after pointer up.
  @visibleForTesting
  static Future<void> Function()? debugBeforeStore;

  /// For tests: called before a frame starts to render. Throwing makes the frame fail in the
  /// session.
  @visibleForTesting
  static Future<void> Function()? debugBeforeRender;

  /// For tests and measurements: number of frames that reported nothing ready, and the time in ms
  /// from the first of them until ready.
  int debugPendingFrames = 0;
  double? debugPrepareMs;
  final _prepareClock = Stopwatch();

  /// For tests: completes when the running preparation is done, immediately without one.
  @visibleForTesting
  Future<void> get debugPrepared => _preparing ?? Future.value();

  /// Whether this stroke has shown a real result.
  bool get realShown => _realShown;

  /// Whether the real result of this frame needs no waiting: all targets have checkpoints, the
  /// committed coverage is at hand or in the cache (which takes it from there), and the coverage of
  /// the last stroke has been stored.
  bool readyFor(Stroke stroke) {
    // A closed session takes nothing from the cache: nobody would dispose the clones.
    if (_closed) return false;
    // The stroke does not affect this tap: [update] produces nothing and there is nothing to wait
    // for.
    if (!affects) return true;
    // A running preparation will replace the coverage at hand, so this frame cannot use it.
    if (_preparing != null || _unpinned) return false;
    final comp = _baseComp;
    if (_liveNode == null || comp == null || comp.strokes.isEmpty) return true;
    final need = _prepareRegion(stroke);
    return need == null || _takeCoverage(comp, need);
  }

  /// Whether the committed coverage at hand contains [need], after taking it from the cache if that
  /// has it. Only a lookup, no rasterization.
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

  /// Whether [update] with [stroke] needs no preparation, after the first real result
  /// ([realShown]).
  ///
  /// If not, the caller does not call [update]. The last result stays on screen, the newest part
  /// shows as a trace, and [prepareNext] prepares in the background. Looks only at what the newly
  /// added part reads, not the whole stroke as [readyFor] does, because the bounds of a long stroke
  /// can be the whole layer.
  bool readyForNext(Stroke stroke) {
    if (_closed) return false;
    if (!affects) return true;
    final comp = _baseComp;
    if (_liveNode == null || comp == null || comp.strokes.isEmpty || debugWaitForCoverage) return true;
    // Preparation has failed: let [update] try once more and surface the error if it fails again.
    if (_prepareFailed && _preparing == null) return true;
    // A running preparation will replace the coverage at hand, and [update] would wait for it.
    if (_preparing != null) return false;
    // The whole region is at hand, so there is no need to compute what this frame reads.
    if (_baseCov?.valid.contains(_covRegion ?? _base.run._covBounds) ?? false) return true;
    final need = _nextRegion(stroke);
    return need == null || _takeCoverage(comp, need);
  }

  /// Returns the part of the committed coverage that the next [update] with [stroke] would read, or
  /// null for none.
  TileRect? _nextRegion(Stroke stroke) {
    final dirty = _tracker.peek(stroke);
    return dirty == null ? null : _regionReadBy(dirty);
  }

  /// Returns the part of the committed coverage that must be at hand after preparing, on the
  /// canonical pixel grid, or null for none: what the stroke so far reads. [_committedCoverageFor]
  /// adds [kTipMargin]. The whole region of all targets would take longer than a stroke when there
  /// are many strokes.
  ///
  /// Counts only the part inside the targets, which is what frames draw ([_piecesFor]), expanded by
  /// the halo. The bounds of a stroke that extends beyond the targets would exceed [_covRegion],
  /// which is what idle preparation provides, and a ready session would show a trace first.
  TileRect? _prepareRegion(Stroke stroke) {
    final b = LiveStrokeTracker(_run.canonFrame).advance(stroke);
    return b == null ? null : _regionReadBy(b);
  }

  /// Returns the part of the committed coverage that a frame reads after [dirty] changed on the
  /// canonical layer, or null when it touches no target.
  TileRect? _regionReadBy(ui.Rect dirty) {
    final run = _run;
    final cb = run._covBounds;
    final out = _outRectOf(dirty);
    // No conservative bounds: that frame redraws all targets and reads their joined region.
    if (out == null) return _covRegion ?? cb;
    TileRect? box;
    for (final t in _targets) {
      box = box == null ? t.rect : box.expandToInclude(t.rect);
    }
    final p = box == null ? out.value : out.value.intersect(box);
    if (p.isEmpty) return null;
    final r = run.withHalo(_live.nodes, p, _layer);
    final cin = run.keys.coverageInput(r);
    // This rectangle is asked for only once, as they differ in every frame, so drop what is
    // memoized for it.
    if (!_targets.any((t) => t.rectH == r)) run.keys.forgetRect(r);
    return cin == null ? cb : cin.shift(cb.left, cb.top);
  }

  /// Prepares in the background what the stroke needs, after [update] reported that nothing is
  /// ready. Does nothing when already preparing. Returns a future that completes when done.
  ///
  /// Call it **only after the first frame with the trace is on screen**: preparation rasterizes
  /// hundreds of strokes and the checkpoints of visible tiles, and that frame would otherwise wait
  /// behind them on the GPU.
  Future<void> prepare(Stroke stroke) {
    if (_closed || _realShown) return Future.value();
    return _startPrepare(stroke);
  }

  /// Prepares missing checkpoints in the background **before pointer down**.
  ///
  /// [DocRenderExecutor.beginLive] takes them only from the cache, where they can be missing after
  /// eviction or after a pan to prefetched tiles, which store only final results. The caller calls
  /// this when idle. Does nothing when all are present or a preparation is running. Meanwhile
  /// [readyToStart] is false; a stroke that begins now shows a trace first and then uses this
  /// preparation. `pause` and `isCancelled` of the request apply.
  ///
  /// After computing something, waits for the GPU to finish. On Impeller a pass returns when
  /// submitted, and the first frame would otherwise queue behind the preparation.
  Future<void> prepareAhead() {
    if (_closed || _realShown || !needsPrepare) return Future.value();
    return _startPrepare(null);
  }

  /// Whether [prepareUnderlays] has work to do: the stroke changes the graph ([rebases]), has not
  /// begun, all checkpoints are present and some targets lack an underlay. Components that already
  /// have strokes do not count, because their underlay needs the committed coverage that [prepare]
  /// provides.
  bool get lacksUnderlays =>
      !_closed &&
      _last == null &&
      _rebase &&
      _liveNode != null &&
      (_baseComp?.strokes.isEmpty ?? true) &&
      !_unpinned &&
      _targets.any((t) => t.underlay == null);

  /// The underlay being drawn by [prepareUnderlays]. [_update] waits for it because both use the
  /// same run.
  Future<void>? _drawingUnderlay;

  /// Draws the underlays of the targets **before pointer down**, for the document with an **empty
  /// stroke**. This is what the first frame would draw for targets that the stroke does not touch.
  ///
  /// It is not registered in [_preparing] and [readyToStart] ignores it: a stroke that begins
  /// earlier still gets a real first frame, which draws the missing ones. Draws one target at a
  /// time, waits for the GPU and yields between them, and stops when the stroke begins ([_last]) or
  /// [stop] returns true.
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
        // On Skia the wait above does nothing: let pending input run first, so that pointer down
        // stops this at once.
        await Future<void>.delayed(Duration.zero);
      }
    } on DocRenderCancelled {
      // the session has ended
    } catch (e, st) {
      // The first frame draws what is missing.
      if (!_closed) debugPrint('[LiveSession] underlay failed: ${describeError(e, st)}');
    }
  });

  /// Prepares in the background what the next [update] with [stroke] reads, after the first real
  /// result. Call it when [readyForNext] is false; returns the running preparation if there is one.
  ///
  /// Afterwards [readyForNext] is true for [stroke] unless it failed ([prepareFailed]). As with
  /// [prepare], call it after the frame with the trace is on screen, and do not call [update]
  /// meanwhile, because it would wait.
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

  /// Whether a preparation is running.
  bool get preparing => _preparing != null;

  /// Whether the last preparation failed without being abandoned. The caller should not retry at
  /// once. The next successful [update] clears it.
  bool get prepareFailed => _prepareFailed;
  bool _prepareFailed = false;

  /// Runs a preparation. A null [stroke] prepares only checkpoints, before pointer down
  /// ([prepareAhead]). With [next] prepares only the coverage that the newly added part reads
  /// ([prepareNext]).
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
        // _committedCoverageFor also takes it from the cache. Taking it here would leave an extra
        // clone.
        if (!(have != null && have.valid.contains(need))) await _committedCoverageFor(need);
        if (_closed) return;
      }
      if (_prepareClock.isRunning) {
        _prepareClock.stop();
        debugPrepareMs = _prepareClock.elapsedMicroseconds / 1000;
      }
    } on DocRenderCancelled {
      // the session has ended
    } catch (e, st) {
      _prepareFailed = true;
      if (!_closed) debugPrint('[LiveSession] prepare failed: ${describeError(e, st)}');
    }
  }


  /// Returns conservative bounds of the output pixels that read [dirty] on the canonical pixel
  /// grid, expanded by the sharpen halo and clipped to the layer. May be empty. Null when part of
  /// the border of [dirty] has no image in output space.
  ///
  /// An output pixel reads the bilinear neighbors of the canonical positions of its samples; pixels
  /// without a preimage have coverage 0 and read nothing. The mapping is one-to-one where preimages
  /// exist, and `GeometryChain.toOutput` is its inverse. All samples that read [dirty] therefore
  /// lie within [dirty] expanded by 3 texels (1 for bilinear filtering, 2 for the margin of input
  /// regions), and the image of a rectangle is bounded by the image of its border. Samples 13
  /// points per side, allows for curvature between them by second differences as
  /// `WarpGeometry.sampledBounds` does, and adds 1 output pixel for the footprint. Debug builds
  /// verify that the ring of pixels outside does not read [dirty] ([TileKeyer.coverageInput]).
  ///
  /// Retouch strokes are read by the image warp, which adds two steps in the order of
  /// `WarpGeometry.sampledTexels`:
  /// - Sample positions clamp to the source, so a dirty rectangle at the edge of the layer is
  ///   extended outward to the preimage of the output.
  /// - Lateral chromatic aberration reads R and B at center + (position − center)·k, so the bounds
  ///   are joined with those of [dirty] scaled by 1 / k around the optical center.
  ({TileRect value})? _outRectOf(ui.Rect dirty) {
    final run = _run;
    final halo = run.haloOf(_live.nodes);
    if (_retouch == null) {
      final core = _mapToOutput(dirty.inflate(3));
      if (core == null) return null;
      assert(_debugReadsNothingOutside(core, dirty), 'live patch bounds $core are not conservative: a pixel outside reads the dirty rectangle $dirty');
      // Sharpen spreads the change by its halo.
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
    assert(_debugReadsNothingOutside(core!, dirty), 'live patch bounds $core are not conservative: a pixel outside reads the dirty rectangle $dirty');
    return (value: core!.inflate(halo).intersect(_layer));
  }

  /// Returns the bounds in the output layer, not clipped, of the image of [r] on the canonical
  /// pixel grid. Null when part of its border has no image in output space. See [_outRectOf].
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

  /// Whether no pixel in the 6 px wide ring around [core] reads [dirty], in the coverage or, for
  /// retouch strokes, in the canonical layer.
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
    // Input regions are bounds and can be much larger than what a long rotated strip reads. Halve
    // strips that touch the dirty rectangle until they are 6 px squares.
    bool reads(TileRect r) {
      final cin = image ? run.keys.canonInput(r) : run.keys.coverageInput(r);
      run.keys.forgetRect(r);
      // No input region because some pixels have no preimage: cannot be verified, which does not
      // count as a failure.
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

  /// Returns the retouch stroke that [stroke] becomes in the document. Applying it decides the
  /// tool, the sample offset and the snapshot.
  RetouchStroke _retouchStroke(Stroke stroke) {
    final doc = _apply(_req.document, stroke);
    for (final l in doc.retouch.layers.reversed) {
      if (l.isPlaceholder) continue;
      for (final s in l.strokes.reversed) {
        if (s is RetouchStroke && s.id == stroke.id) return s;
      }
    }
    throw StateError('retouch stroke ${stroke.id.value} not found after applying it to the document');
  }

  /// Splits the output rectangle [out] into pieces to draw. A single piece when [out] with its halo
  /// lies inside the prepared checkpoints, also across several targets; otherwise one piece per
  /// target.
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

  /// Returns [r] of the checkpoints, assembled from the images of the targets that cover it. [of]
  /// returns the image of a target; parts without one are transparent, that is coverage 0. Does not
  /// assemble when [r] matches a target exactly.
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

  /// Renders the document before the stroke with [stroke] on [p] of the output layer. [p] with its
  /// halo must lie inside the prepared checkpoints.
  ///
  /// Also returns the output-space coverage of the component that receives the stroke, on [p] with
  /// its halo, or null when the stroke does not affect this tap. A null [stroke] means an empty
  /// stroke ([prepareUnderlays]) and never a retouch stroke. The caller owns the images. All passes
  /// are deferred, and [_frameInputs] keeps every image made on the way until it is checked for
  /// rasterization failures.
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
      // Input: the image after the `warp`. A mask view without a luminance range needs only its
      // size.
      if (lr != null) {
        // Retouch stroke: start at the `warp` node, from the content before the stroke with the
        // stroke on the canonical region that this rectangle reads.
        final whole = run._canonLayer;
        final cin = run.keys.canonInput(r) ?? whole;
        run._setCanon(
          lr.rt.hasMembranes
              // Heal: the patch that this update computed for the whole stroke ([_healAdvance])
              // over the content before it.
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
        // Another local adjustment that is 0 everywhere on this rectangle: skip its nodes. The one
        // that receives the stroke must run.
        if (local != null && maskTap == null && local != liveNode?.local && run.maskIsZeroOn(local, r)) continue;
        if (n is CoverageWarpNode) {
          rr.putCoverage(n, identical(n, liveNode) ? liveCovO!.clone() : await _crop(r, (t) => t.covO[n]));
          continue;
        }
        await rr.exec(n);
      }
      if (maskTap == null) await rr.narrow();
      final out = rr.take(tap);
      // When a test makes this pass fail, the nominal size of the image differs from that of the
      // pass (`debugFailDeferredPass`).
      assert((out.width == p.width && out.height == p.height) || debugFailingDeferredPasses);
      final cov = liveCovO;
      liveCovO = null;
      return (image: out, covO: cov);
    } finally {
      liveCovO?.dispose();
      rr.dispose();
      // This rectangle is used only once, so drop what is memoized for it.
      run.keys.forgetRect(r);
      run._zeroMemo.removeWhere((k, _) => k.$2 == r);
    }
  }

  /// Extra margin in pixels around what the targets read, for the ranges of [_fold] and
  /// [_LiveGate]: patches compute their own input region, which can exceed it by a pixel or two.
  static int get _kReadMargin => debugReadMargin ?? 16;

  /// For tests: replaces the value above. With a negative value the prepared range is always too
  /// small.
  @visibleForTesting
  static int? debugReadMargin;

  /// Returns the output-space coverage, on [r] of the output layer, of the component that receives
  /// the stroke: the committed coverage with [stroke], warped.
  Future<ui.Image> _liveCoverage(TileRect r, Stroke? stroke) async {
    final run = _run;
    final cb = run._covBounds;
    final cin = run.keys.coverageInput(r);
    // Region to draw on the canonical pixel grid, or null for the whole layer.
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
      // The folded images are valid only for their original range.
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

  /// Returns cached committed coverage of component [c] that contains [need] on the canonical pixel
  /// grid, or null. Only a lookup, no rasterization.
  ///
  /// The strokes it has drawn must be exactly the current ones that touch its **whole** rectangle,
  /// so that later frames inside it can keep using it. With a color gate, the tolerance, guide
  /// image and reference colors must also match, as in [_Run._coverageFromCache]. Returns the
  /// largest match.
  ///
  /// With [behind] > 0, a region that misses at most that many of the last strokes also counts if
  /// no complete one exists, preferring fewer missing. The missing strokes are in `tail`.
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

  /// How many strokes the coverage at hand may be behind (`tail` of [_CovBase]) while the coverage
  /// of the last stroke is still being stored.
  static const kMaxBehind = 1;

  /// Allowed number of missing strokes now: [kMaxBehind] while coverage is being stored, otherwise
  /// 0.
  int get _behindNow => _storing[_ex] == null ? 0 : kMaxBehind;

  /// Coverage still being stored after pointer up (`coverageStored` of [commit]), by executor. The
  /// next stroke waits for it before it prepares a block, which is probably the same one.
  static final _storing = Expando<Future<void>>('liveCoverageStoring');

  /// Committed coverage blocks being rasterized, by executor. Two sessions (effect and mask
  /// overlay) on the same canonical layer need the same block, so the second waits and takes it
  /// from the cache ([_committedCoverageFor]).
  static final _drawing = Expando<List<_DrawingBlock>>('liveCoverageDrawing');

  /// Number of committed coverage blocks being rasterized on [ex]. For tests.
  @visibleForTesting
  static int debugDrawingBlocks(DocRenderExecutor ex) => _drawing[ex]?.length ?? 0;

  /// Returns a block that contains [need] and is being drawn by another session for the same
  /// canonical layer and component, or null. Null without a cache, since there would be nothing to
  /// take after waiting.
  _DrawingBlock? _drawingElsewhere(BrushComponent c, TileRect need) {
    final run = _base.run;
    if (run.cache == null || !run.checkpoints) return null;
    final frame = contentKey(TileKeyer.frameKeyOf(run.canonFrame)), lineage = DocRenderExecutor.coverageLineage(c);
    return _drawing[_ex]
        ?.where((d) => d.frame == frame && d.lineage == lineage && d.block.contains(need))
        .firstOrNull;
  }

  /// Returns committed coverage for a frame that reads [abs] when the coverage at hand does not
  /// contain it.
  ///
  /// Looks in the cache first, otherwise draws a block around the brush tip ([_tipBlock]), with
  /// caching. The block is bit-identical to that part of the whole coverage, see
  /// [_Run._coverageOn]. [debugTipBlockMs] records the extra time.
  Future<_CovBase> _committedCoverageFor(TileRect abs) async {
    final comp = _baseComp!;
    final brun = _base.run;
    final pending = _storing[_ex];
    if (pending != null) await pending;
    if (_closed) throw const DocRenderCancelled();
    var got = _cachedCoverage(brun, comp, abs);
    // Another session is drawing a block that contains it, so wait. If that fails or its session
    // ends, the cache has nothing and this one draws it.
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
        // Committed coverage renders normally and the rasterizer checks its own intermediates, so
        // keep them out of [_frameInputs] of this frame.
        r = await collectingDeferredPasses(null, () => brun._coverageOn(comp, block));
      } finally {
        drawing.remove(mine);
        done.complete();
      }
      // The session now owns this block and the cache has it, so do not keep another copy in the
      // memo of the run. The run lives until the session ends and would keep the texture alive
      // after its eviction.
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

  /// Returns the block to prepare around the brush tip: [abs] expanded by [kTipMargin], aligned
  /// outward to [kTipAlign] and clipped to the coverage layer. With a color gate it is also clipped
  /// to the prepared guide image, so that no canonical content must be composited.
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

  /// Whether a stroke that begins now gets a real result from its first [update], that is,
  /// [readyFor] holds for any stroke on the targets.
  ///
  /// Requires that all targets have their checkpoints ([DocRenderExecutor.beginLive] takes them
  /// only from the cache, where they may have been evicted), no preparation is running, the
  /// coverage of the last stroke has been stored, and the committed coverage for all targets is at
  /// hand ([coverageAtHand]).
  bool get readyToStart {
    if (_closed) return false;
    if (!affects) return true;
    if (_preparing != null || _unpinned) return false;
    final comp = _baseComp;
    if (_liveNode == null || comp == null || comp.strokes.isEmpty) return true;
    return coverageAtHand;
  }

  /// Whether the committed coverage at hand is enough to begin a stroke: there are no committed
  /// strokes, or the joined region of all targets is at hand or in the cache (which takes it from
  /// there).
  ///
  /// While the coverage of the last stroke is being stored, a region that misses only that stroke
  /// is enough. Once stored, and unless a frame is being rendered, it is replaced by the complete
  /// one from the cache.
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

  /// For tests: number of images from preparation still in the run of the document before the
  /// stroke (canonical regions, coverage, snapshot regions). Should be 0 afterwards, see
  /// [_dropPrepLeftovers].
  @visibleForTesting
  int get debugRunLeftovers {
    final run = _base.run;
    return run._covMemo.length + run._regionKeep.length + (run._canon == null ? 0 : 1);
  }

  /// For tests: ranges of committed coverage that this stroke used.
  @visibleForTesting
  List<TileRect> get debugUsedCoverage => List.unmodifiable(_usedCov);

  /// For tests: number of entries memoized by rectangle in the two runs of the session, in the key
  /// calculators (including those of snapshots) and for masks that are 0 everywhere.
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

  /// Compares the committed coverage at hand ([_baseCov]) on its verified range with one drawn from
  /// scratch on the whole coverage layer without the cache. Returns the number of differing bytes,
  /// or null when none is at hand. For tests.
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
    // Draw the missing last strokes on top first, as frames do.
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

  /// For tests: number of strokes that the committed coverage at hand is behind, 0 without any.
  @visibleForTesting
  int get debugBaseBehind => _baseCov?.tail.length ?? 0;

  // ---- Merging into targets ----

  static final _copy = ui.Paint()
    ..blendMode = ui.BlendMode.src
    ..filterQuality = ui.FilterQuality.none;

  /// Draws [under], then the settled [cells], then [patches] in order, each clipped to [rect], and
  /// copies bytes exactly. [under] covers [underRect], by default [rect]; null means transparent.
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

  /// Settles the pending patches and clears them, together with the output-space coverage of the
  /// component.
  ///
  /// Settling detaches the image. On Skia this is a readback, because the image holds the record of
  /// the underlay and all patches; on Impeller it is free. A target about the size of a tile gets
  /// its whole image as the new underlay. **Larger targets settle only the cells of [kCellEdge]
  /// that these patches touched**, because a readback of the whole layer would block several
  /// frames. Their whole image is assembled in every frame from underlay, cells and pending
  /// patches, and detached once at pointer up ([_wholeTargets]).
  ///
  /// Kept images and the patches drawn into them count only after a check for rasterization
  /// failures ([_stage]), which does not block; the patches are disposed then. At pointer up
  /// [stage] is false: the patches stay, and [_commit] checks them with the whole images before
  /// caching.
  Future<void> _settle({bool stage = true}) async {
    if (_patches.isEmpty && _covPatches.isEmpty) return;
    debugSettles++;
    final patches = List.of(_patches), cov = List.of(_covPatches);
    final kept = <ui.Image>[];
    for (final t in _targets) {
      // Abandoned meanwhile: do not detach further, since each one is a readback on Skia. The
      // session still holds everything and [_release] disposes it.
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
          // The current whole image is underlay and cells, with the same pixels as before with the
          // patches.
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
    // Patches of this batch and replaced images are disposed only after the check, because a failed
    // patch does not make the underlay fail. The intermediates behind the patches ([_frameInputs])
    // are checked with this batch. When nothing was settled they wait for the next one, since on
    // Skia a failure would not be visible yet.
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

  /// Images drawn into kept images that nobody holds any more (replaced underlays, cells after
  /// assembly). Disposed after the check for rasterization failures ([_stage], [_verifyAll]).
  final _retired = <ui.Image>[];

  /// Handles to the results of all deferred passes behind the patches and fully drawn targets
  /// (`collectingDeferredPasses`, [_renderRect]): patches, coverage, assembled inputs, and
  /// intermediates of develop, local adjustments and the rasterizer.
  ///
  /// Their owners dispose them after use. They are kept here until checked, because a patch drawn
  /// from a failed intermediate does not fail itself and would otherwise be merged and promoted.
  /// They are checked with the next settled batch ([_settle]) or at pointer up ([_verifyAll]).
  final _frameInputs = <ui.Image>[];

  /// Nominal size in bytes (8-bit RGBA) of the first [_frameInputsCounted] images in
  /// [_frameInputs].
  int _frameInputBytes = 0;
  int _frameInputsCounted = 0;

  /// Size of [_frameInputs] in bytes above which they are checked without waiting for the next
  /// settling ([_stageFrameInputs]).
  static const int kFrameInputBudget = 16 << 20;

  /// After the passes of a frame are submitted: when [_frameInputs] has grown large (fully drawn
  /// targets, large brush tips), queues a marker to check and dispose them.
  ///
  /// Only needed where kept images are not detached (Impeller), since holding them there costs
  /// memory. On Skia the display lists of the patches hold these images anyway.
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

  /// Batches recorded by [_stage] and not checked yet. Only used where kept images are not detached
  /// (Impeller).
  final _unverified = <_Unverified>[];

  /// Rasterization failure of a kept image, found by a check ([_checkBatch], [_verifyLater],
  /// [_verifyAll]) or reported by the engine while merging (`isRasterizationFailure`). The
  /// underlays can no longer be trusted, so later calls of [update] and [commit] throw it.
  Object? _failure;

  /// Whether to check kept images for rasterization failures where they are not detached
  /// (Impeller). **Off by default.**
  ///
  /// The engine does not report failures there, and finding them needs a readback of a probe image
  /// (`verifyDeferredPasses`), which would delay the committed result by about two frames at
  /// pointer up. When off, a failed image is kept and cached by content key. On Skia kept images
  /// are waited for when detached and are always checked.
  static bool checkKeptOnImpeller = false;

  /// Whether kept images are checked ([_stage], [_verifyAll]) and the intermediates behind patches
  /// kept for that.
  static bool get _checksKept => !debugSkipKeptCheck && (!deferredResultsNeedMark || checkKeptOnImpeller);

  /// For measurements: never checks kept images. **Failed images then stay**, so measurements only.
  static bool debugSkipKeptCheck = false;

  /// For measurements: does not keep the intermediates behind patches ([_frameInputs]). **Their
  /// failures then go unnoticed**, so measurements only.
  static bool debugSkipFrameInputs = false;

  /// For measurements, over all sessions: number of waits for checks at pointer up, their total
  /// time in ms, and markers queued during strokes.
  static int debugKeptChecks = 0;
  static double debugKeptCheckMs = 0;
  static int debugKeptMarks = 0;

  /// Records a batch of [kept] images and the [inputs] drawn into them, to be checked for
  /// rasterization failures. Takes ownership of [inputs]. With an empty [kept], disposes them
  /// directly.
  ///
  /// Deferred passes do not report failures (`rasterizePass`), and an image drawn from a failed one
  /// does not fail. Kept images and everything drawn into them must therefore be checked, which is
  /// possible only after the raster tasks have run:
  /// - On Skia the kept images were waited for when detached, so the check runs at once.
  /// - On Impeller it needs `verifyDeferredPasses` and is off by default ([checkKeptOnImpeller]).
  ///   When on, the batch is checked without waiting ([_verifyLater]), because waiting would delay
  ///   the frame. A failure goes to [_failure], and the next [update] or [commit] throws it.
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
      // The kept images were waited for when detached, so all earlier tasks have run.
      _checkBatch(batch);
      final failure = _failure;
      if (failure != null) throw failure;
      return;
    }
    debugKeptMarks++;
    _verifyLater(batch);
  }

  /// Checks [batch] without blocking. Records the result when done and disposes the inputs
  /// ([_checkBatch]).
  void _verifyLater(_Unverified batch) {
    final check = verifyDeferredPasses([...batch.inputs, ...batch.kept]);
    batch.check = check;
    check.then((e) {
      // If the session has been released, the batch is no longer listed and its result does not
      // matter.
      if (e != null && _unverified.contains(batch)) _failure ??= e;
      _checkBatch(batch, verified: true);
    });
  }

  /// Checks [batch], whose raster tasks have all run, and disposes its inputs. With [verified],
  /// `verifyDeferredPasses` has already checked it and [_failure] holds the result. Does nothing
  /// when the batch has been handled or the session released.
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

  /// Returns the images at pointer up that are neither checked nor in a batch: intermediates behind
  /// patches, pending patches, [_retired] and [kept].
  ///
  /// Batches in [_unverified] are left out. Each has its own check, which disposes its images and
  /// could do so before another check gets to them.
  List<ui.Image> _pendingImages(List<ui.Image> kept) => [
    ..._frameInputs,
    for (final p in _patches) p.image,
    for (final p in _covPatches) p.image,
    ..._retired,
    ...kept,
  ];

  /// Starts the checks to await at pointer up where kept images are not detached (Impeller): those
  /// of the recorded batches and a new one for [_pendingImages]. Does not block; [_verifyAll]
  /// awaits them. Empty on Skia.
  List<Future<Object?>> _startReleaseChecks(List<ui.Image> kept) => [
    if (deferredResultsNeedMark && _checksKept) ...[
      for (final batch in _unverified) ?batch.check,
      verifyDeferredPasses(_pendingImages(kept)),
    ],
  ];

  /// Checks all unchecked images at pointer up, before they are cached and shown, and throws on a
  /// rasterization failure.
  ///
  /// Awaits [checks] from [_startReleaseChecks], which include [kept]. **This is the only place
  /// where the caller waits for these checks.** When empty (Skia), checks at once.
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
    // The checks of the recorded batches have completed and their results are recorded above:
    // dispose the inputs.
    for (final batch in List.of(_unverified)) {
      _checkBatch(batch, verified: true);
    }
    final failure = _failure;
    if (failure != null) throw failure;
  }

  /// Gives every target one detached whole image at pointer up, and the same for the output-space
  /// coverage of the component, because everything cached must be detached. Targets with cells
  /// combine underlay and cells here. Targets that the session drew completely and never patched
  /// still hold the record of that render and are detached too.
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

  // ---- End ----

  /// Commits [stroke] at pointer up and ends the session. If its points differ from the last
  /// [update], or there was none, renders one more frame first.
  ///
  /// Merges the patches into the targets and caches them under the keys of the **committed
  /// document**: the final results of the targets and the coverage of the component in output and
  /// canonical space. Rendering the committed document then hits. A target whose key changed
  /// without being patched (the stroke bounds touch what it reads, but no pixel changed) stores its
  /// old image under the new key.
  ///
  /// Returns the committed images and keys of the targets whose key changed. The caller owns the
  /// images.
  Future<LivePromotion> commit(Stroke stroke) {
    final done = _tail.then(
      (_) => _whileOpen(() async {
        try {
          return await _commit(stroke);
        } on DocRenderCancelled {
          // Abandoned by the caller ([cancel] or isCancelled of the request): nothing to promote.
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
        // Only traces so far, but promotion needs the real result. Wait for the background
        // preparation first, since it replaces the coverage at hand, then prepare what is missing.
        final p = _preparing;
        if (p != null) await p;
        if (_closed) return LivePromotion(const {}, Future.value());
        (await _update(stroke, force: true))?.dispose();
      }
      // Abandoned by the caller (another photo, preview area disposed): store nothing.
      bool gone() => _closed || (_req.isCancelled?.call() ?? false);
      if (gone()) return LivePromotion(const {}, Future.value());
      await _settle(stage: false);
      await _wholeTargets();
      // All images to check have been submitted. Queue the checks now without waiting: the raster
      // thread works on them while the committed keys are computed below.
      final checks = _startReleaseChecks([for (final t in _targets) ...[?t.underlay, ?t.covUnder]]);
      if (gone()) return LivePromotion(const {}, Future.value());
      // Keys of the committed document. No GPU work: a stroke does not change develop, so its
      // textures keep their load serials.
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
      // Spot heals without a source are not in the render graph, so renders after the commit skip
      // them too.
      final doc = spec.document(committed);
      final pc = _ex._plan(creq, doc, cache: _ex.cache);
      // This run only computes the committed keys; the pixels are from the time of the session. If
      // request properties that affect pixels have changed since then (full-size pixels arrived,
      // debug switches), equal keys would stand for different pixels. Do not promote; the committed
      // document renders normally. The same applies when a snapshot LUT was reloaded
      // ([_snapshotLutsChanged]) or when reference colors of gated brush strokes changed although
      // [_touchesGated] did not notice.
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
        // Targets for which the output-space coverage of the component is useful after the commit:
        // in a mask view, or where the local adjustment is not 0.
        bool wantsCov(_LiveTarget t) =>
            node != null &&
            t.underlay != null &&
            t.covKnown &&
            crun.checkpoints &&
            (pc.tap.kind == DocTapKind.mask || !crun.maskIsZeroOn(node.local, t.rectH));
        // Do everything that waits first (a transparent coverage for targets that were 0 and stay
        // untouched), then ask again whether the caller still wants the result. Storing below has
        // no await, so an abandoned promotion stores either everything or nothing.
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
        // Before caching and showing: check the whole images and coverage of the targets and all
        // unchecked patches for rasterization failures. A failure throws, nothing is stored, and
        // the caller treats it as a failed promotion.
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
              // Record the snapshot pictures that this target read as its sources, as a normal
              // render does.
              for (final k in t.snapKeys.values) {
                if (crun.cache!.contains(CacheKind.snapshot, k)) crun._snapRead.add((CacheKind.snapshot, k));
              }
              crun.linkOutput(kind, key, pc.nodes, pc.tap, t.rect, _layer);
            }
          }
          // Other brush components with a color gate: this retouch stroke did not touch them
          // ([_touchesGated]), so their coverage is unchanged, but their keys changed with the
          // canonical layer.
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
        // Canonical coverage to store: draw the stroke on the blocks that it used. If the component
        // had no strokes, draw it alone on the region that the targets read.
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
      // Draw the stroke on the canonical coverage blocks it used and cache them. **Promotion does
      // not wait for this**; the next stroke waits before it prepares coverage ([_storing]). A
      // whole region that was neither cached nor used is left to idle preparation.
      final c = comp, rgs = regions;
      final before = _storing[_ex];
      final lr = _retouch;
      final Future<void> stored;
      if (lr != null && lr.pinned && pc.run.checkpoints) {
        // Retouch stroke: the canonical side, with its own checkpoint handles, because those of the
        // session are released with it.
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
            // Small blocks first: the next stroke is probably close by.
            rgs.sort((a, b) => a.area.compareTo(b.area));
            for (final rg in rgs) {
              await pc.run.step();
              (await pc.run._coverageOn(c, rg)).image.dispose();
            }
          } on DocRenderCancelled {
            // abandoned by the caller
          } catch (e, st) {
            // This only prepares ahead: on failure the next stroke draws it.
            debugPrint('[LiveSession] coverage not promoted: ${describeError(e, st)}');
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

  /// Stores the canonical side of a retouch stroke after pointer up (`coverageStored` of [commit]).
  /// **Promotion does not wait for it.** Takes ownership of [lr], a copy of the checkpoints.
  ///
  /// Draws the whole stroke once on the prepared region, with the same code as frames but waiting,
  /// and stores:
  /// - The composite under its committed key (`_Run.canonImageKey`). The next session finds its
  ///   content before the stroke there, and a whole-layer composite is the retouched layer that
  ///   whole-layer renders need.
  /// - The patches of units of this stroke that lie completely inside the region, by
  ///   `RetouchUnit.key`, for tiled renders.
  /// Does nothing with layer opacity below 1, when a segment input must be composited, or when the
  /// stroke reads outside the prepared range. Later renders then compute it.
  Future<void> _storeCanon(_Prepared pc, _LiveRetouch lr, Stroke stroke, Future<void>? before) async {
    final crun = pc.run;
    try {
      if (before != null) await before;
      final gate = debugBeforeStore;
      if (gate != null) await gate();
      final plan = crun.plan;
      // Layer opacity below 1: a mix patch of this layer follows the stroke, so neither its patch
      // nor the content before the next stroke is final here. Store nothing.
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
      // abandoned by the caller
    } catch (e, st) {
      // This only prepares ahead: on failure later renders compute it.
      debugPrint('[LiveSession] retouch not promoted: ${describeError(e, st)}');
    } finally {
      lr.dispose();
      crun.disposeAll();
    }
  }

  /// Stores the canonical side of a heal stroke after pointer up ([_storeCanon]) **without
  /// computing it again**.
  ///
  /// Detaches the patch and membranes from the update that reached the last point
  /// ([_LiveRetouch.heal]) and caches them under the keys of the stroke's unit in the committed
  /// plan: the membranes (`RetouchUnit.membraneKey`), the patch (`RetouchUnit.key`) and the
  /// composite on the region prepared at the start, which is the checkpoint of the next session
  /// there or the retouched whole layer.
  ///
  /// Stores nothing with layer opacity below 1, when a segment input was composited on the fly
  /// ([_HealPatch.asUnit]), or when the last update did not reach the last point.
  Future<void> _storeHeal(_Run crun, RetouchPlan plan, _LiveRetouch lr, List<RetouchUnit> mine, Stroke stroke) async {
    final hp = lr.heal, before = lr.before;
    if (hp == null || before == null || !hp.asUnit || hp.stroke.points.length != stroke.points.length) return;
    // Heal is never split: one unit per stroke, whose rectangle is its coverage rectangle.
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
    // Composites on the two regions prepared at the start of the session, which the next session in
    // the same place needs. The source region of heal is the bounds of target and source, so this
    // stroke lies inside it as well. The range extended during the stroke contains them, so crop
    // from the images at hand.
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

  /// For tests: how often the canonical side of a retouch stroke was stored after pointer up, over
  /// all sessions.
  @visibleForTesting
  static int debugCanonStored = 0;

  /// Returns the coverage region that all targets read, on the canonical pixel grid. Null means the
  /// whole layer, when a target has no input region or the joined region is too large.
  ///
  /// A whole-layer target joins the regions of the tiles of that layer, with the same algorithm as
  /// `DocRenderExecutor.prewarmCoverage`, so that what idle preparation draws contains what is
  /// needed here.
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

  /// Abandons the session: drops all patches and promotes nothing. Can be called repeatedly.
  ///
  /// Can be called at **any time**, also while [update], [commit] or [prepare] is running. That
  /// call ends at its next checkpoint without throwing: [update] returns null and [commit] an empty
  /// promotion. Checkpoints it has already cached stay valid. The images and runs of the session
  /// are released after it returns ([_whileOpen]), or at once when no call is running.
  void cancel() => _close();

  void _close() {
    if (_closed) return;
    _closed = true;
    DocRenderExecutor.debugLiveSessions--;
    if (_inFlight == 0) _release();
  }

  bool _released = false;

  /// Releases the images and both runs, once the session has ended and no call is running
  /// ([_whileOpen]).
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

/// Whether two render graphs, before and after adding a retouch stroke, are the same from the
/// `warp` on: equal nodes, dither of develop, and order of local adjustments. A retouch stroke only
/// changes canonical-space nodes.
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

/// Whether two render graphs, before and after adding a stroke, differ only in the strokes of the
/// component that receives it. Only the coverage nodes of component [comp] in [local] and its mask
/// composition may differ; the number of components, their operations and opacities must be equal.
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
