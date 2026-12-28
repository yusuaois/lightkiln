import 'dart:async';
import 'dart:collection';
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
import '../../services/debug/document_facts.dart';
import '../../services/debug/error_log.dart';
import '../../services/debug/slow_log.dart';
import '../../utils/debouncer.dart';
import '../../utils/mobile.dart';
import '../../utils/monotonic.dart';
import '../../utils/shader_pass_util.dart';
import '../providers.dart';

/// Where the brush tool points now, reported to [ViewportRenderNotifier.liveArm] and `liveStart`.
@immutable
class LiveBrushIntent {
  /// Where a stroke would go now.
  final BrushStrokePlacement placement;

  /// Mask hint to update in every frame while painting, null when none is shown.
  final LiveMaskTarget? mask;

  /// Color of the trace ([LiveTrace]), null for the color of the mask hint. Retouch tools pass the
  /// color of their range hint, because red means a mask in this app.
  final ui.Color? traceColor;

  /// The result does not follow every frame. With the healing brush it depends on the outline of
  /// the whole stroke, so the session computes the stroke so far again each time, which takes tens
  /// of milliseconds or more.
  ///
  /// Such a stroke starts as a trace. Each finished result replaces it, and the trace covers only
  /// what was added since. On release the last result is computed and promoted, with the previous
  /// one plus the trace on screen until then.
  final bool lags;

  /// How far the coverage rectangle of this stroke may reach beyond its dabs, in canonical pixels,
  /// estimated before pointer down (`retouchReach` of `DocRenderExecutor.beginLive`).
  ///
  /// The healing membrane reads a border around the stroke, so checkpoints cover this much more. 0
  /// for other tools.
  final double retouchReach;

  /// There is no real result while painting: the source of a spot heal is searched after release.
  /// No live session; the screen shows the trace.
  ///
  /// The trace stays after release until the stroke is rendered on screen or leaves the document
  /// (no source found, undone).
  final bool traceOnly;

  const LiveBrushIntent(
    this.placement, {
    this.mask,
    this.traceColor,
    this.lags = false,
    this.retouchReach = 0,
    this.traceOnly = false,
  });

  /// The same placement with the mask hint target [mask]. The placement must be the one the session
  /// was opened with, so that new items keep the ids used on screen.
  LiveBrushIntent withMask(LiveMaskTarget? mask) => LiveBrushIntent(
    placement,
    mask: mask,
    traceColor: traceColor,
    lags: lags,
    retouchReach: retouchReach,
    traceOnly: traceOnly,
  );

  /// The same placement, showing only the trace.
  LiveBrushIntent asTraceOnly() => LiveBrushIntent(
    placement,
    mask: mask,
    traceColor: traceColor,
    lags: lags,
    retouchReach: retouchReach,
    traceOnly: true,
  );
}

/// The local adjustment whose mask hint is updated while painting, in the same images as the
/// viewport shows it: visible tiles, or the whole image ([ViewportRenderNotifier.maskBaseLodFor]).
///
/// [local] may be created only by this stroke (the first one with a preset brush): the session
/// finds its tap in the document that contains the stroke.
@immutable
class LiveMaskTarget {
  final NodeId local;

  const LiveMaskTarget(this.local);
}

class _LiveTargetSpec {
  final TileRect rect;

  /// The tile, null for a whole image.
  final TileId? id;
  final ui.Image? image;
  final int? key;
  const _LiveTargetSpec(this.rect, this.id, this.image, this.key);
}

class _LiveSlotSpec {
  final ui.Image src;
  final int lod;

  /// The target is a whole image (base, mask hint) and not tiles.
  final bool whole;
  final List<_LiveTargetSpec> targets;
  final NodeId? maskLocal;

  /// Fallback for a mask hint on tiles: when one of their keys does not belong to this document,
  /// the session opens on this whole image instead ([ViewportRenderNotifier._beginLiveSlot]),
  /// because it does not render whole mask tiles that are missing.
  final _LiveSlotSpec? wholeAlt;
  _LiveSlotSpec(this.src, this.lod, this.whole, this.targets, {this.maskLocal, this.wholeAlt});

  bool _disposed = false;

  /// The clones of the target images are no longer needed.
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

  /// Key of the result, including document and placement. The mask hint has its own ([maskKey]),
  /// and when only that changes, only its session is replaced.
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

/// The session of one tap: the result or the mask hint.
class _LiveSlot {
  /// The target is a whole image. For the mask hint this may change until the session is open
  /// ([_LiveSlotSpec.wholeAlt]).
  bool onBase;
  final NodeId? maskLocal;

  /// Tile targets: rectangle → tile.
  Map<TileRect, TileId> ids;
  _LiveSlot(this.onBase, this.maskLocal, this.ids);

  factory _LiveSlot.of(_LiveSlotSpec s) => _LiveSlot(s.whole, s.maskLocal, _idsOf(s));

  static Map<TileRect, TileId> _idsOf(_LiveSlotSpec s) => {
    for (final t in s.targets)
      if (t.id != null) t.rect: t.id!,
  };

  bool get isMask => maskLocal != null;

  /// The session being opened (null when that fails), and the open one.
  late Future<LiveSession?> session;
  LiveSession? ready;

  /// This side was replaced ([ViewportRenderNotifier._replaceMaskSlot]): a session still being
  /// opened is closed right after.
  bool dropped = false;

  /// To whom the session yields at checkpoints, asked by the `pause` of its request: the
  /// registration in the scheduler while opening and preparing checkpoints before pointer down,
  /// null afterwards, when it is in the highest lane.
  Future<void>? Function()? pause;

  /// Number of points of the current stroke in the result on screen, 0 without one.
  int shownPoints = 0;

  /// Set while the session waits: the stroke has left the prepared block, the result stays at
  /// [shownPoints], and the next block is prepared in the background (`LiveSession.prepareNext`).
  ///
  /// The value is the stroke at that time, and the new block covers at least this much. Null when
  /// not waiting.
  Stroke? waiting;

  /// The block for [waiting] is ready, but the result is not on screen yet.
  bool blockReady = false;
}

/// The sessions of one stroke, with the same placement and document.
class _LiveGroup {
  /// The placement used to open the sessions. The mask hint target follows the latest report
  /// ([ViewportRenderNotifier._keepOrReplaceMask]).
  LiveBrushIntent intent;
  final List<Object?> key;
  final EditDocument doc;
  _LiveGroup(this.intent, this.key, this.maskKey, this.doc);

  late _LiveSlot effect;
  _LiveSlot? mask;

  /// Key of the current mask hint session ([_LiveSpec.maskKey]). When it changes, only that session
  /// is replaced ([ViewportRenderNotifier._replaceMaskSlot]).
  List<Object?> maskKey;

  /// The pointer is down: preparation no longer yields.
  bool urgent = false;
  final _hurry = Completer<void>();
  Future<void> get hurried => _hurry.future;

  void hurry() {
    if (urgent) return;
    urgent = true;
    _hurry.complete();
  }

  bool cancelled = false;

  /// Checkpoints are being prepared before pointer down (`ViewportRenderNotifier._armCheckpoints`).
  bool preparing = false;

  /// Yields at a checkpoint, but only until pointer down ([hurry]), since the stroke needs what is
  /// being prepared.
  Future<void>? pauseOn(RenderTicket ticket) {
    if (urgent) return null;
    final wait = ticket.pause();
    return wait == null ? null : Future.any([wait, hurried]);
  }

  /// Closes the sessions, those still being opened as soon as they are open.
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
  /// The base: the whole image in output space at the level of the base. Null before the first
  /// frame.
  final ui.Image? base;

  /// Document of [base].
  final EditDocument? baseDoc;

  /// Tiles over the base (output space, `TileId.lod` = output level, finer than the base). Some may
  /// still show an older document until the new ones are ready.
  final Map<TileId, ui.Image> tiles;

  /// Whether the zoom needs a finer level than the base and all visible tiles show the current
  /// document and source. False when the base is enough, as at fit.
  final bool complete;

  /// The document fully shown on screen: that of the tiles when they cover the viewport, otherwise
  /// that of the base, or the older one when both are visible.
  ///
  /// Retouch overlays use it to see whether a commit is on screen.
  final EditDocument? shownDoc;

  /// Live picture while painting: whole images of the tiles the stroke changes, drawn over the same
  /// tiles in [tiles]. With only the base it is [liveBase], shown instead of [base].
  ///
  /// Not part of the document and not in [shownDoc]. Empty or null while not painting.
  final Map<TileId, ui.Image> liveTiles;
  final ui.Image? liveBase;

  /// The local adjustment whose mask hint is shown, null for none. The images below belong to it.
  final NodeId? maskLocal;

  /// Whole image of the mask hint, at the level from [ViewportRenderNotifier.maskBaseLodFor]. Alone
  /// at fit, under [maskTiles] when zoomed in, so that newly visible areas are not empty.
  final ui.Image? maskBase;

  /// Tiles of the mask hint, with the level and ids of [tiles]. Old ones stay until a new batch is
  /// complete.
  final Map<TileId, ui.Image> maskTiles;

  /// Mask hint while painting: whole images of the changed tiles, drawn over the same ones in
  /// [maskTiles], or [liveMask] instead of [maskBase].
  final Map<TileId, ui.Image> liveMaskTiles;
  final ui.Image? liveMask;

  /// Traces ([LiveTrace]: polylines in display coordinates, drawn over base and tiles) of a stroke
  /// whose real result is not ready while painting, and of released strokes that the document on
  /// screen does not contain yet.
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

  /// Levels that have tiles.
  Set<int> get levels => {for (final t in tiles.keys) t.lod};
}

/// What the viewport should show now.
typedef _Target = ({
  EditDocument doc,
  ui.Image src,
  int lod,
  TileLayer layer,
  List<TileId> visible,
  ui.Rect? focus,
});

/// Decides what the preview area renders and in which order.
///
/// Two layers. The base is the whole image ([ViewportRenderState.base]), at the finer of the level
/// set by the preview quality and the one for its size on screen ([baseLodFor]). When the zoom
/// needs a finer level ([ViewTransform.displayLod]), the visible tiles of that level lie on top
/// ([ViewportRenderState.tiles]).
///
/// A tile is identified by its content key (`TileKeyer`: same key ⇒ same pixels), and results are
/// in the render cache of the photo ([renderCacheProvider]):
/// - A changed document evicts nothing. Only tiles with a new key are rendered, and the old ones
///   stay until the whole batch is ready. The same while dragging a slider.
/// - Panning back, undo and redo come from the cache. While panning, cached tiles fill in first,
///   and the others are rendered [kViewSettle] after it stops.
/// - Only tiles on screen are held here.
///
/// All tiles are evicted when the output geometry or the photo changes and when a comparison starts
/// or ends, and stale ones as soon as nothing will replace them.
///
/// On Android tiles are one level coarser while a slider is dragged ([dragCoarserTiles]): from the
/// first change, unless that level is the base. They are swapped as a complete batch, and so are
/// the finer ones after release. Intermediate results of the coarser level that develop does not
/// change are prepared when idle (`DocRenderExecutor.prewarmIntermediates`).
///
/// Order ([RenderScheduler]): visible tiles, base, prefetch.
/// - The base yields to tiles at checkpoints. While tiles cover it completely, it is rendered only
///   after [kHiddenBaseDelay] without changes.
/// - Prefetch ([_prefetch]) starts when everything visible is done and idle for
///   `RenderScheduler.kIdleBeforePrefetch`. It uploads the source regions around the viewport and
///   renders a ring of tiles, one row more in the direction of the pan, into the cache
///   (`CachePriority.prefetch`). Any interaction cancels it, and a change of viewport or document
///   starts it over. The ring is skipped while a tile takes longer than [prefetchMaxTileMs] and
///   measured again every [ringProbeInterval].
/// - The brush coverage of the selected local adjustment ([_armSelectedCoverage]) is prepared for
///   the visible area as soon as it is selected, because the next stroke builds on it.
///
/// A stale batch ends at a checkpoint and never reaches the screen; finished tiles stay in the
/// cache. After a batch was interrupted by a document change, the next one always completes
/// ([_protectNext]), so that quick edits still appear.
///
/// Overlays use the base too: each one updates `developOutputProvider`,
/// `lastRenderedDocumentProvider` and `renderedPreviewGenerationProvider`.
class ViewportRenderNotifier extends Notifier<ViewportRenderState> {
  /// Delay before newly visible tiles are rendered after the viewport changes. Until then only
  /// cached ones are filled in.
  static const Duration kViewSettle = Duration(milliseconds: 100);

  /// Time without changes before a base fully covered by tiles is rendered.
  static const Duration kHiddenBaseDelay = Duration(milliseconds: 500);

  /// Whether tiles are one level coarser while a slider is dragged (see the class). Only on phones
  /// and tablets, because at 1:1 a phone screen has nine full-size tiles and updates too slowly.
  /// Tests may change it.
  static bool dragCoarserTiles = isMobile;

  /// Average time per tile in milliseconds ([prefetchTileMs]) above which the ring is not rendered.
  ///
  /// A ring has 20–25 tiles. Above this limit it takes about 3 s and is mostly interrupted by the
  /// next action.
  static double prefetchMaxTileMs = 120;

  /// Time after which a skipped ring is measured again with one side. Tests may change it.
  static Duration ringProbeInterval = const Duration(seconds: 20);

  /// For performance scripts: false stops the base from yielding to tiles and from waiting while
  /// covered.
  @visibleForTesting
  static bool debugPreviewYields = true;

  /// For tests: false turns prefetch off.
  @visibleForTesting
  static bool debugPrefetch = true;

  /// For performance scripts: finest level of tiles, null for no limit.
  @visibleForTesting
  static int? debugFinestLod;

  /// For tests: false skips the shader warm-up after the first frame, which could outlast the test.
  @visibleForTesting
  static bool debugWarmup = true;

  /// Raised when the viewport or source changes: a running batch then yields after a tile.
  int _viewGen = 0;

  /// Raised when the document changes.
  int _docGen = 0;
  final _slowPicture = SlowPicture();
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

  /// Content key of each tile in [state].
  final _keys = <TileId, int>{};

  /// Document whose output geometry placed the tiles in [state].
  EditDocument? _placedDoc;

  /// Document fully shown by the tiles on screen, from the last time all visible ones were ready.
  EditDocument? _tilesDoc;

  /// Whether [state] may have tiles of another document or source that wait to be replaced.
  bool _contentStale = false;

  /// The running batch, completes when it ends.
  Completer<void>? _batch;

  /// The last batch was interrupted by a document change, so this one does not yield to such
  /// changes. Otherwise continuous edits would never reach the screen.
  bool _protectNext = false;

  /// Whether tiles were needed last time (zoom finer than the base).
  bool _wasFine = false;

  /// While dragging a slider, after the first change: tiles use the coarser level
  /// ([dragCoarserTiles]). Cleared on release and when evicting.
  bool _coarse = false;

  /// Level of coarser tiles from a drag that are still on screen, null without any. The batch after
  /// release then swaps all at once.
  int? _coarseLod;

  /// Content keys of the tiles shown before switching to the coarser level.
  ///
  /// Every batch during the drag marks them and their inputs (`warp` results, masks) as recently
  /// used. They are needed right after release, and the drag would push them out of the cache.
  List<int> _fineKeys = const [];

  /// The reverse: cache keys of the intermediate results prepared for the coarser level
  /// (`prewarmIntermediates`). Every other batch marks them as recently used, or edits would push
  /// them out before the next drag.
  List<(CacheKind, int)> _coarseWarm = const [];

  /// Whether the original was shown (comparison held) at the last document change.
  bool _wasComparing = false;

  // ---- Base ----

  /// Number of mounted widgets that show the base. It is not rendered without any.
  int _baseUsers = 0;
  bool _baseRendering = false;
  bool _basePending = false;

  /// Raised when the source changes: the result of an older base render is dropped.
  int _baseGen = 0;
  bool _warmedUp = false;

  /// Source image whose next finer level was warmed up. Recorded only when it has full-size pixels.
  ui.Image? _levelWarmedFor;

  /// Wakes a covered base that waits for idle time, when the document changes or it is no longer
  /// covered.
  Completer<void>? _baseWake;

  // ---- Prefetch ----

  int _prefetchGen = 0;

  /// Center of the viewport (output pixels at L0) and direction of the last pan.
  ui.Offset? _lastCenter;
  ui.Offset _panDir = ui.Offset.zero;

  /// For tests: number of tiles rendered by the last prefetch.
  @visibleForTesting
  int debugPrefetched = 0;

  /// Average time per tile of the last rings for this photo in milliseconds, null before the first.
  /// Each finished side counts half, the old value the other half.
  ///
  /// Batches that fill in tiles after a pan do not count: they also compute source, coverage and
  /// masks of the new area and take about twice as long per tile. They are only logged in
  /// [debugTileCosts].
  double? prefetchTileMs;

  /// Time of the last measurement of [prefetchTileMs] on the monotonic clock ([monotonicNow]), null
  /// before the first. With system time set back, the ring would never be measured again.
  Duration? _ringMeasuredAt;

  /// For tests and performance scripts: the last prefetch skipped the ring, because tiles are too
  /// expensive.
  @visibleForTesting
  bool debugRingSkipped = false;

  /// For tests and performance scripts: tiles whose intermediate results the last prefetch prepared
  /// for the coarser level, without those already there, and the time taken.
  @visibleForTesting
  ({int tiles, int ms}) debugCoarsePrewarm = (tiles: 0, ms: 0);

  /// For performance scripts: measured times of new tiles (origin, count, milliseconds each), at
  /// most 64 entries.
  @visibleForTesting
  final debugTileCosts = <({String from, int tiles, double ms})>[];

  /// Logs a batch that filled in newly visible tiles. Does not count in [prefetchTileMs].
  void _noteFillCost(TileBatchStats stats) {
    final ms = stats.msPerTile;
    if (ms == null) return;
    _logTileCost('fill', stats.rendered, ms);
  }

  void _logTileCost(String from, int tiles, double ms) {
    if (debugTileCosts.length >= 64) debugTileCosts.removeAt(0);
    debugTileCosts.add((from: from, tiles: tiles, ms: ms));
  }

  /// Updates the estimate [old] after prefetching one side of the ring with [total] tiles, and
  /// tells whether it counted. [interrupted]: stopped halfway. [limit] = [prefetchMaxTileMs].
  ///
  /// What counts is the time per tile if the whole side were rendered
  /// (`TileBatchStats.estimatedMsPerTile`, with the preparation spread over the side):
  /// - Exact (not interrupted, with the whole side or more than two tiles rendered): averaged with
  ///   the old value.
  /// - A lower bound or an extrapolation (interrupted, or only one tile rendered): counts only
  ///   above the limit, where it proves that tiles are expensive. Averaging a low bound would turn
  ///   the ring on again by mistake.
  /// - Nothing rendered, all in the cache: no measurement.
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

  /// Adds one finished side of the ring to [prefetchTileMs]. Returns whether it counted.
  bool _noteRingCost(TileBatchStats stats, int total, {required bool interrupted}) {
    final r = ringEstimateAfter(prefetchTileMs, stats, total, interrupted: interrupted, limit: prefetchMaxTileMs);
    // Log every side that rendered something, whether it counts or not.
    if (stats.rendered > 0) {
      _logTileCost('ring', stats.rendered, stats.estimatedMsPerTile(total, interrupted: interrupted));
    }
    if (!r.counted) return false;
    prefetchTileMs = r.value;
    _ringMeasuredAt = monotonicNow();
    return true;
  }

  /// For tests: nothing is running or waiting, scheduled prefetches included.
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

  /// For tests that do not settle: what is unfinished while [debugIdle] is false.
  @visibleForTesting
  String get debugBusy => [
    if (_rendering) 'tile batch',
    if (_pending) 'tile batch pending',
    if (_settlePending) 'waiting for the viewport to settle',
    if (_filling) 'filling from the cache',
    if (_baseRendering) 'base',
    if (_basePending) 'base pending',
    if (_prefetchBusy != 0) 'prefetch ×$_prefetchBusy',
    if (_selBusy != 0) 'selected coverage ×$_selBusy',
    if (_liveBusy) 'live session frame',
    if (_liveWork != 0) 'live session preparation or promotion ×$_liveWork',
    if (_maskBaseRendering || _maskBasePending) 'whole mask hint',
    if (_maskBaseScheduled) 'whole mask hint (covered, delayed)',
    if (_maskTilesRendering || _maskTilesPending) 'mask hint tiles',
    if (_keptTraces.isNotEmpty) 'traces kept after release ×${_keptTraces.length}',
  ].join(', ');

  /// Prefetches scheduled and not finished.
  int _prefetchBusy = 0;

  /// Value of [_prefetchGen] for the last scheduled prefetch while it waits or runs, otherwise
  /// null.
  int? _prefetchArmed;

  /// For tests: number of prefetches scheduled.
  @visibleForTesting
  int debugPrefetchArms = 0;

  /// Coverage of the selected local adjustment: generation, raised to invalidate a running
  /// preparation, and the number of unfinished ones.
  int _selGen = 0;
  int _selBusy = 0;

  /// What the running preparation is for, so that the same request does not start again.
  ({EditDocument doc, NodeId local, int lod, List<TileId> tiles, int? maskLod, bool hold, int gen})? _selJob;

  /// The running preparation differs from the request only in the document, [hold] or the mask
  /// level. It still renders the right area, so let it finish and run again: most of it will then
  /// hit the cache.
  bool _selRerun = false;

  bool _comparing() =>
      ref.read(compareBypassProvider) || ref.read(compareViewModeProvider) == CompareViewMode.hold;

  @override
  ViewportRenderState build() {
    // Another photo: nothing on screen may stay.
    ref.listen(activeFilePathProvider, (prev, next) {
      if (prev == next) return;
      // The live picture and kept traces belong to the previous photo.
      _liveReset();
      _evictNow();
      _clearBase();
      _clearMaskBase();
      // Another photo and document: the measured tile times no longer apply.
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
      _slowPicture.change();
      // New source for the same photo (PPG → AHD): the old base stays until the new one is ready.
      _runBase();
      // The same for the whole mask hint. One being rendered has the old source and is dropped.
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
      // New source for the same photo: no old tile key matches any more, so treat it like a
      // document change.
      if (_fineNow()) {
        _markContentStale();
        _triggerRender();
      } else {
        _evictNow();
      }
      // The full-size pixels are there: check the base again with them. Unchanged keys hit the
      // cache.
      _runBase();
      _restartLive();
    });
    ref.listen(zoomScaleProvider, (prev, next) {
      if (prev != next) _onViewChanged();
    });
    // Panned: render newly visible tiles.
    ref.listen(viewportTransformProvider, (_, _) => _onViewChanged());
    ref.listen(hiResViewportSizeProvider, (prev, next) {
      if (prev != next) _onViewChanged();
    });
    ref.listen(hiResDisplaySizeProvider, (prev, next) {
      if (prev == next) return;
      _onViewChanged();
      // The size of the picture on screen changed, and the level of the base may change with it.
      _runBase();
    });
    ref.listen(previewEdgesProvider, (prev, next) {
      if (prev != next) _runBase();
    });
    ref.listen(debouncedDocumentProvider, (prev, next) {
      if (identical(next, prev)) return;
      _docGen++;
      _slowPicture.change();
      _prefetchGen++;
      // Only a new geometry invalidates the coverage being prepared for the selected local
      // adjustment. After other edits it is still right and is updated when done
      // ([_armSelectedCoverage]).
      if (next == null || prev == null || next.chain != prev.chain) _selGen++;
      // Tiles do not fit a new output geometry. When a comparison starts or ends, the other
      // document must show at once.
      final placed = _placedDoc;
      final comparing = _comparing();
      // Changed while dragging a slider: from this batch on, tiles are one level coarser.
      if (dragCoarserTiles && ref.read(isUserDraggingSliderProvider)) _coarse = true;
      final fine = _fineNow();
      // No tiles needed (grace period after zooming out), so nothing would replace these.
      if (next == null || (placed != null && next.chain != placed.chain) || comparing != _wasComparing || !fine) {
        _evictNow();
        // A new output geometry makes everything prepared for the coarser level useless. Other
        // edits do not: develop leaves its keys alone, and a stroke changes only the tiles it
        // touches, which the next idle preparation replaces.
        if (next == null || (placed != null && next.chain != placed.chain)) _coarseWarm = const [];
      } else {
        _markContentStale();
      }
      _wasComparing = comparing;
      // No debounce: old tiles are on screen, replace them soon, also during a drag.
      if (fine) _schedule();
      _wasFine = fine;
      _dropBaseIfMisplaced(next);
      _wantFullSource();
      _runBase();
      _runMaskBase();
      // The prepared session has the previous document. When the document changes while painting
      // (undo, a write from elsewhere), open a new one.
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
        // A stroke was released before its preparation was done. Prepare the coverage for the next
        // one now instead of after the base ([_runBase]), which never gets finished between quick
        // strokes.
        if (_keptTraces.isNotEmpty) _armSelectedCoverage();
      }
    });
    // Dragging changed the mask: the whole mask hint does not wait for the throttle.
    ref.listen(renderDocumentProvider, (_, _) {
      if (!identical(_maskBaseWants, ref.read(debouncedDocumentProvider))) _runMaskBase();
    });
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      // End of a drag: render the base at its idle level and check tiles against the final request,
      // since pixels differ during a drag with denoise. Coarser tiles go back to their level.
      if (prev == true && next == false) {
        _coarse = false;
        _fineKeys = const [];
        // Coarser tiles are on screen: not sharp until the finer batch is complete.
        if (_coarseLod != null) _markStale();
        _runBase();
        // Render the whole mask hint again with the final request (it was transient during the
        // drag). Its tiles follow this batch and are swapped in when complete.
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
    // Another local adjustment is selected: prepare its brush coverage now.
    ref.listen(selectedLocalIdProvider, (prev, next) {
      if (prev != next) _armSelectedCoverage();
    });
    ref.onDispose(() {
      _disposed = true;
      _settle.dispose();
      final wake = _baseWake;
      if (wake != null && !wake.isCompleted) wake.complete();
      // Riverpod does not allow reading the state in onDispose: use the copy.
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

  /// Output level of the base: the finer of the level for the preview quality
  /// ([previewEdgesProvider]) and the coarsest one with at least the pixels it covers on screen.
  ///
  /// [dragging] uses the edge for dragging, which may be coarser. Quality "Low" ignores the screen,
  /// to save power.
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

  /// Output level for the current zoom, never coarser than the base, and level of the base.
  ///
  /// [coarse], by default [_coarse], gives the coarser level for dragging, but only when it is
  /// still finer than the base.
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

  /// Whether the zoom needs a finer level than the base and the source can be rendered at full
  /// size.
  bool _fineNow() {
    final doc = ref.read(debouncedDocumentProvider);
    if (doc == null || ref.read(hiResSourceProvider) == null) return false;
    final l = _lods(doc);
    return l != null && l.lod < l.base;
  }

  /// What to show now: document, source, level and visible tiles. Null when no tiles are needed.
  /// [coarse] as in [_lods].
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

  /// Lets changes that are still pending reach their listeners. Call it when a render has returned,
  /// before checking whether its result is still wanted: the next read of [state] would do the
  /// same, between that check and showing the result.
  void _catchUp() {
    if (!_disposed) state;
  }

  // ---- Sampling ----

  /// Side of the sampled patch on screen in logical pixels.
  static const double sampleLogicalPixels = 3;

  /// The patch to sample: pixels of output level [lod] with centers in the square of side [l0Side]
  /// around [at] (both in output pixels at L0), or the pixel containing [at] when there are none.
  /// Clipped to [bounds]; outside, the nearest pixel.
  @visibleForTesting
  static TileRect samplePatch(ui.Offset at, double l0Side, int lod, TileRect bounds) {
    assert(!bounds.isEmpty);
    final s = (1 << lod).toDouble();
    (int, int) span(double c, int lo, int hi) {
      // The center of pixel i is at pixelCenter(i)·s.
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

  /// Average color of a patch ([samplePatch]) around [at] (output pixels at L0) before local
  /// adjustments, after develop. Encoded values 0–1.
  ///
  /// Samples what is on screen: the document is [debouncedDocumentProvider], and the level is that
  /// of the tiles (the finer one also while dragging) or of the base. Renders only the tiles it
  /// touches, and not as `transient`, so that the cache can be used. Null without source, shaders
  /// or document, or when rendering fails.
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
    } catch (e, st) {
      debugPrint('[ViewportRender] sample failed: ${describeError(e, st)}');
      return null;
    } finally {
      ticket.end(presents: false);
    }
  }

  // ---- State ----

  void _set({ui.Image? base, EditDocument? baseDoc, Map<TileId, ui.Image>? tiles, bool? complete, bool dropBase = false}) {
    final b = dropBase ? null : (base ?? state.base);
    final bd = dropBase ? null : (baseDoc ?? state.baseDoc);
    final t = tiles ?? state.tiles;
    final c = complete ?? state.complete;
    final shown = _shown(bd, t);
    // Remove a kept trace in the same update that shows a document with its stroke rendered. A spot
    // heal without source is in the document but not in the picture, so its trace stays until the
    // source is written back and rendered.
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
      // Mask tiles are hidden while the hint is shown as a whole image ([_maskWhole]), because only
      // one image may draw each pixel. Except for those kept until the whole image of the session
      // is up ([_maskTilesHeld]).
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

  /// Whether [d] contains stroke [id], in a brush component or in the retouch layer (a retouch
  /// stroke has the id of its path).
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

  /// Whether rendering [d] shows stroke [id]: it is in the document ([_docHasStroke]) and not a
  /// spot heal without source (`SpotHealData.pending`), which the graph skips.
  static bool _docRendersStroke(EditDocument d, NodeId id) {
    for (final l in d.retouch.layers) {
      for (final s in l.strokes) {
        if (s.id != id) continue;
        return !(s is RetouchStroke && s.data is SpotHealData && (s.data as SpotHealData).isPending);
      }
    }
    return _docHasStroke(d, id);
  }

  /// Removes the kept trace of [stroke], which will never be drawn: the search for its source
  /// failed.
  void dropKeptTrace(NodeId stroke) {
    if (_disposed) return;
    final n = _keptTraces.length;
    _keptTraces.removeWhere((k) => k.stroke == stroke);
    if (_keptTraces.length != n) _set();
  }

  /// Removes all kept traces.
  void _dropKeptTraces({bool notify = true}) {
    if (_keptTraces.isEmpty) return;
    _keptTraces.clear();
    if (notify) _set();
  }

  /// The latest state, for onDispose, where [state] cannot be read.
  ViewportRenderState _current = const ViewportRenderState();

  /// The document fully shown on screen, see [ViewportRenderState.shownDoc].
  EditDocument? _shown(EditDocument? baseDoc, Map<TileId, ui.Image> tiles) {
    if (tiles.isEmpty) return baseDoc;
    final td = _tilesDoc;
    if (_covered(tiles)) return td;
    if (td == null || baseDoc == null) return null;
    return td.revision <= baseDoc.revision ? td : baseDoc;
  }

  /// Completes when the running batch ends, while tiles cover the whole viewport, current or old.
  /// Otherwise null.
  ///
  /// The base is hidden then and should wait: rendering both at once would only delay the visible
  /// one.
  Future<void>? get coveringBatch {
    final batch = _batch;
    if (batch == null || !debugPreviewYields) return null;
    return _hiddenBehindTiles() ? batch.future : null;
  }

  /// Whether [t] is the coarser level for dragging.
  bool _isCoarse(_Target t) => _coarse && t.lod != _lods(t.doc, coarse: false)?.lod;

  /// Whether a batch started at the coarser level ([coarse]) and the slider has been released
  /// since: its result must not go to the screen.
  bool _staleCoarse(bool coarse) => coarse && !_coarse;

  /// Whether tiles hide the base completely.
  bool _hiddenBehindTiles() => _covered(state.tiles);

  /// Whether [tiles] cover the viewport: all visible tiles of the current level are there, or,
  /// while levels are being swapped for a drag, those of the level before.
  bool _covered(Map<TileId, ui.Image> tiles) {
    if (tiles.isEmpty) return false;
    bool by(_Target? t) => t != null && t.visible.isNotEmpty && t.visible.every(tiles.containsKey);
    if (by(_target())) return true;
    return (_coarse || _coarseLod != null) && by(_target(coarse: !_coarse));
  }

  void _markStale() {
    if (state.complete) _set(complete: false);
  }

  /// Document or source changed: tiles on screen may be stale. They stay until the new batch is
  /// ready.
  void _markContentStale() {
    if (state.tiles.isNotEmpty) _contentStale = true;
    _markStale();
  }

  // ---- Viewport ----

  /// The viewport changed: fills in cached tiles at once and renders the others [kViewSettle] after
  /// it stops, because their passes compete with the frames of the gesture.
  ///
  /// The delay only applies while nothing is being rendered. When the change interrupts a batch,
  /// the next one starts at once for the viewport at that time ([_schedule]). Waiting there too was
  /// no faster.
  void _onViewChanged() {
    _viewGen++;
    _prefetchGen++;
    _selGen++;
    // Prepared for the coarser level of the previous viewport: stop marking it as used, or it would
    // push out the tiles just left. Prepared again for the new viewport when idle.
    _coarseWarm = const [];
    _trackPan();
    _wantFullSource();
    final fine = _fineNow();
    if (!fine) {
      if (_wasFine) {
        _wasFine = false;
        // No tiles needed any more: keep them for 2 s, so that zooming back and forth does not
        // flicker. Not with stale ones, which nothing would replace.
        _contentStale ? _evictNow() : _evictLater();
      }
      // The base is visible again, so it need not wait. The same for the whole mask hint.
      _wakeBase();
      _runMaskBase();
      _liveViewChanged();
      return;
    }
    _wasFine = true;
    // Newly visible tiles are missing: the viewport is not sharp.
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
    // Less than 2% of the viewport is no pan: the center jitters while zooming.
    if (d.distance > 0.02 * math.max(r.width, r.height)) _panDir = d;
  }

  void _triggerRender() {
    _settlePending = true;
    _settle.run(kViewSettle, () {
      _settlePending = false;
      _schedule();
    });
  }

  /// The viewport changed and has not settled yet ([kViewSettle]).
  bool _settlePending = false;

  /// Fills in visible tiles that are in the cache, from panning back or prefetching. Renders
  /// nothing.
  Future<void> _fillFromCache() async {
    // The last stroke is being promoted: wait until its results are in the cache, which schedules a
    // batch.
    if (_promoting != null) return;
    if (_filling) {
      _fillAgain = true;
      return;
    }
    final t = _target();
    final shaders = ref.read(shaderRegistryProvider).value;
    if (t == null || shaders == null) return;
    final mask = _maskRenderLocal;
    // Mask hint tiles are filled in only at the idle level, and not during a drag: an unchanged
    // mask keeps its tiles, a changed one is shown as a whole image.
    final maskFill =
        mask != null &&
        !ref.read(isUserDraggingSliderProvider) &&
        !_isCoarse(t) &&
        _hasMask(t.doc, mask) &&
        !_maskCurrent(t, mask);
    // All on screen and nothing to replace.
    if (state.complete && t.visible.every(state.tiles.containsKey) && !maskFill) return;
    _filling = true;
    _fillAgain = false;
    final viewGen = _viewGen, docGen = _docGen;
    // Decide now whether this batch is the coarser one: the slider may be released during an await
    // below.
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
      _catchUp();
      // Released ([_staleCoarse]): drop the coarser batch. The one scheduled by the release renders
      // the finer level.
      if (_disposed || viewGen != _viewGen || docGen != _docGen || _staleCoarse(coarse)) {
        _disposeTiles(fresh.values);
        return;
      }
      // Only fill gaps. Stale tiles are replaced together by the rendering batch, or old and new
      // would mix on screen.
      final add = <TileId, ui.Image>{};
      for (final e in fresh.entries) {
        if (state.tiles.containsKey(e.key)) {
          _disposeLater(e.value);
        } else {
          add[e.key] = e.value;
        }
      }
      // From here on the images belong to the screen or are already scheduled for release: an error
      // below must not dispose them again.
      fresh.clear();
      if (add.isNotEmpty) _show(t.doc, add, keys, coarse: coarse);
      // Everything visible came from the cache, so the picture is sharp without waiting for the
      // next batch.
      _settleOn(t.doc, t.visible, keys);
      // Mask hint tiles: also only fill gaps from the cache.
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
          // While the hint is a whole image, tiles take over only when the cache has the complete
          // batch, as in [_runMaskTiles].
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
    } catch (e, st) {
      _disposeTiles(fresh.values);
      debugPrint('[ViewportRender] cache fill failed: ${describeError(e, st)}');
    } finally {
      _filling = false;
      if (_fillAgain && !_disposed) _fillFromCache();
    }
  }

  Future<void> _schedule() async {
    // The last stroke is being promoted: [liveCommit] schedules this batch when its results are in
    // the cache, and then everything hits.
    if (_promoting != null) return;
    if (_rendering) {
      // The running batch ends by its own rule (isCancelled), then schedules the latest state.
      _pending = true;
      return;
    }
    final t = _target();
    // Reading the document may have delivered a change of it, whose listener starts a batch itself.
    if (t == null || _rendering) return;
    ref.read(renderCacheProvider).setFocus(t.focus);
    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null) return; // not loaded yet, the next trigger tries again

    _rendering = true;
    _pending = false;
    _prefetchGen++;
    final batch = _batch = Completer<void>();
    final ticket = _scheduler.begin(RenderLane.visible);
    final viewGen = _viewGen, docGen = _docGen;
    final dragging = ref.read(isUserDraggingSliderProvider);
    if (debugRecordSelEvents) _selEvent('vb lod=${t.lod} drag=${dragging ? 1 : 0}');
    // A document change interrupted the last batch, so finish this one.
    final protected = _protectNext;
    final visible = t.visible;
    final keys = <TileId, int>{};
    final fresh = <TileId, ui.Image>{};
    // This batch renders the coarser level for dragging.
    final coarse = _isCoarse(t);
    if (coarse) {
      // The intermediate results of the finer level are needed on release: mark them as recently
      // used.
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
    // Switching levels at the start or end of a drag: tiles of the other level cover the viewport.
    final swapsLevel =
        (coarse && state.tiles.keys.any((id) => id.lod != t.lod)) || (_coarseLod != null && _coarseLod != t.lod);

    // When the batch replaces old tiles or switches levels, swap all at once, because the contents
    // differ. When it only fills gaps, show each tile as it arrives.
    bool replaces() => swapsLevel || visible.any((v) => state.tiles.containsKey(v) && _keys[v] != keys[v]);
    bool? atomic;
    var rendered = 0;
    var cancelledByDoc = false;
    // This batch replaced stale tiles (undo, redo and so on).
    var replacedStale = false;
    // This batch changed the screen. When no key changed, as in the check after a promotion, there
    // is no frame to let through first.
    var presented = false;
    final stats = TileBatchStats();
    bool isCancelled() {
      if (_disposed) return true;
      // Released: do not finish the coarser batch.
      if (coarse && !_coarse) return true;
      // Viewport or source changed: yield after at least one tile, which is then in the cache. Ask
      // the executor (stats.rendered), because onTile comes only at the end when a batch is swapped
      // as a whole.
      if (viewGen != _viewGen) return rendered > 0 || stats.rendered > 0;
      // Document changed: finish during a drag and after an interrupted batch, or nothing would
      // ever reach the screen. Otherwise yield at once; unaffected tiles will come from the cache.
      if (docGen != _docGen && !dragging && !protected) {
        cancelledByDoc = true;
        return true;
      }
      return false;
    }

    try {
      // Mask hint tiles are not in this batch but follow it ([_runMaskTiles]). When a drag changes
      // the mask, the hint is a whole image ([_runMaskBase]). The same render graph as the base, at
      // the level shown. Only visible tiles that do not show the current document.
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
          _catchUp();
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
        // Stale tiles are replaced together, so there is no need to wait for the GPU after each
        // one.
        together: () => atomic ??= replaces(),
        stats: stats,
      );
      if (debugRecordSelEvents) _selEvent('vbe r=${stats.rendered} h=${stats.hits}');
      _protectNext = false;
      _catchUp();
      // Filled in newly visible tiles: log the time per tile.
      if (atomic == false && !dragging && viewGen == _viewGen) _noteFillCost(stats);
      if (_disposed) {
        _disposeTiles(fresh.values);
        return;
      }
      if (viewGen != _viewGen) {
        // The viewport changed meanwhile. All are in the cache for the next batch.
        _disposeTiles(fresh.values);
        return;
      }
      // Released meanwhile: drop the coarser batch. isCancelled checks this only at checkpoints,
      // and a release after the last one gets here. Showing it would flash the coarser level and
      // report it as sharp. The release has already scheduled the finer batch.
      if (_staleCoarse(coarse)) {
        _disposeTiles(fresh.values);
        return;
      }
      // The document changed again. During a drag or for a protected batch show it anyway, since it
      // is newer than the screen, and render the latest next.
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
    } catch (e, st) {
      _disposeTiles(fresh.values);
      debugPrint('[ViewportRender] tiles failed: ${describeFailedRender(e, st, t.doc)}');
      // Rendering failed: stale tiles must not stay over the base.
      if (!_disposed && _contentStale) _evictNow();
    } finally {
      ticket.end(presents: presented);
      _selEvent('vbx');
      _rendering = false;
      if (identical(_batch, batch)) _batch = null;
      batch.complete();
      // Something was scheduled or changed meanwhile: start the next batch at once, even while the
      // viewport still moves, see [_onViewChanged].
      if (!_disposed && (_pending || viewGen != _viewGen || docGen != _docGen)) {
        _pending = false;
        _schedule();
      }
      // Mask hint tiles follow in the `background` lane, after the next batch, the base and session
      // preparation. When this batch has replaced stale tiles, the mask tiles are probably stale
      // too and follow directly.
      if (!_disposed && _maskRenderLocal != null) _runMaskTiles(afterStale: replacedStale && !dragging);
    }
  }

  /// Puts [images] on screen, replacing the same tiles. [coarse]: rendered at the coarser level for
  /// dragging.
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

  /// Clears [_coarseLod] when no coarser tile is on screen any more.
  void _forgetCoarseIfGone(Map<TileId, ui.Image> tiles) {
    final lod = _coarseLod;
    if (lod != null && !tiles.keys.any((id) => id.lod == lod)) _coarseLod = null;
  }

  /// A batch finished after the document had changed again (dragging, protected batch): records
  /// that all visible tiles show [doc] ([ViewportRenderState.shownDoc]). They are still stale.
  void _noteShown(EditDocument doc, List<TileId> visible, Map<TileId, int> keys) {
    final all = visible.every((v) => state.tiles.containsKey(v) && _keys[v] == keys[v]);
    if (!all || visible.isEmpty) return;
    _tilesDoc = doc;
    // This batch covers the viewport, so tiles of other levels are older: release them. Finer ones
    // would be drawn on top and hide it.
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

  /// All visible tiles are current: releases the others (other levels, outside the viewport), which
  /// stay in the cache, and schedules a prefetch.
  void _settleOn(EditDocument doc, List<TileId> visible, Map<TileId, int> keys) {
    final keep = visible.toSet();
    final allCurrent = visible.every((v) => state.tiles.containsKey(v) && _keys[v] == keys[v]);
    if (!allCurrent) return;
    if (identical(doc, ref.read(debouncedDocumentProvider))) _slowPicture.done(doc);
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

  /// Releases the tiles on screen now. [keepLive] keeps a prepared session.
  void _evictNow({bool notify = true, bool keepLive = false}) {
    _disposeTiles(state.tiles.values);
    _keys.clear();
    // Mask hint tiles go too, and without tiles [_maskWhole] has no meaning.
    _dropMaskTiles(notify: false);
    _maskWhole = false;
    _placedDoc = null;
    _tilesDoc = null;
    _contentStale = false;
    _coarseLod = null;
    if (notify && (state.tiles.isNotEmpty || state.complete)) _set(tiles: const {}, complete: false);
    // The base is visible again.
    _wakeBase();
    // The targets of a prepared session are gone. A running stroke gets a new one when the viewport
    // has settled.
    if (!keepLive && _strokeIntent == null) _dropLiveGroup();
  }

  /// Releases the tiles on screen after 2 s, so that zooming back and forth does not flicker. The
  /// cache has its own budget.
  void _evictLater() {
    final tiles = state.tiles;
    Future.delayed(const Duration(seconds: 2), () {
      if (_disposed) return;
      if (_fineNow() || !identical(state.tiles, tiles)) return;
      // Since the viewport settled, the session is on the whole image ([_liveViewChanged]) and does
      // not need these tiles. [_armLive] compares keys and replaces it only if they differ.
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

  // ---- Base ----

  /// A widget that shows the base was mounted. Pairs with [detachBase].
  void attachBase() {
    _dropBaseIfMisplaced(ref.read(debouncedDocumentProvider));
    if (_baseUsers == 0) _slowPicture.shown();
    _baseUsers++;
    _wantFullSource();
    _runBase();
    _runMaskBase();
  }

  /// Starts decoding the full-size pixels when the screen needs them and they are missing (RAW from
  /// the decode cache), without waiting for idle time (`ImageNotifier.requestFullSource`).
  ///
  /// Needed when the zoom is finer than the base, or when the base itself would differ
  /// (`DocRenderExecutor.benefitsFromFullSource`).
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

  /// Drops the base when the output geometry changed while the main preview was not on screen (crop
  /// editor, side-by-side compare). Otherwise it would be stretched into the new frame on return.
  ///
  /// While the preview is on screen, the old base stays until the new one arrives.
  void _dropBaseIfMisplaced(EditDocument? doc) {
    final shown = state.baseDoc;
    if (state.base == null || shown == null) return;
    if (_baseUsers > 0 && doc != null) return;
    if (doc == null || doc.chain != shown.chain) _clearBase();
  }

  void detachBase() {
    if (_baseUsers > 0) _baseUsers--;
  }

  /// Whether the photo is still to appear: the base is on screen and has no picture yet.
  bool get awaitsBase => _baseUsers > 0 && state.base == null;

  /// Drops the whole mask hint when the photo changes.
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
    // The promoted base kept after release goes too.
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
    // The last stroke is being promoted: [liveCommit] calls this again when its results are in the
    // cache.
    if (_promoting != null) return;
    if (_baseRendering) {
      _basePending = true;
      // Waiting for idle time while covered: start the wait over.
      _wakeBase();
      return;
    }
    if (ref.read(shaderRegistryProvider).value == null ||
        ref.read(previewSourceProvider) == null ||
        ref.read(debouncedDocumentProvider) == null) {
      return;
    }
    // As in [_schedule].
    if (_baseRendering) return;
    _baseRendering = true;
    _basePending = false;
    _prefetchGen++;
    RenderTicket? ticket;
    EditDocument? doc;
    try {
      // Let the running tile batch finish, and wait for idle time while fully covered. Then render
      // the latest document.
      await _baseTurn();
      if (_disposed || _baseUsers == 0) return;
      _basePending = false;
      final shaders = ref.read(shaderRegistryProvider).value;
      final src = ref.read(previewSourceProvider);
      doc = ref.read(debouncedDocumentProvider);
      if (shaders == null || src == null || doc == null) return;
      final gen = _baseGen;
      final isDragging = ref.read(isUserDraggingSliderProvider);
      // Nothing on screen yet: show a quick frame as in a drag first. The final render of a
      // document with denoise starts at full size, which takes seconds on a phone.
      final draft = !isDragging && state.base == null;
      // Nobody sees a covered base: put it behind the histogram and thumbnails.
      final hidden = state.base != null && _hiddenBehindTiles();
      ticket = _scheduler.begin(hidden ? RenderLane.prefetch : RenderLane.preview);
      final t = ticket;
      // A visible batch has just ended: let its frame go first.
      await t.turn();
      if (_disposed || _baseUsers == 0) return;
      final result = await _executorFor(shaders).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(src, doc.source),
          outputLod: baseLodFor(doc, dragging: isDragging),
          // Obsolete with the next step: evicted first.
          transient: isDragging || draft,
          // A final render can take long (denoise at full size): yield to new changes. Finished
          // parts stay in the cache.
          isCancelled: isDragging || draft ? null : () => _basePending || _disposed || _baseUsers == 0,
          pause: t.pause,
        ),
      );
      ticket.end();
      ticket = null;
      if (draft) _basePending = true;
      _catchUp();
      if (gen != _baseGen || _disposed) {
        result.dispose();
        return;
      }
      final old = state.base;
      // The rendered base replaces the promoted one kept after release. Keep that one when this
      // render is neither the latest document nor contains the stroke, or the picture would go back
      // for a moment. Drop it whenever the stroke is included, because during a drag every frame is
      // already outdated on arrival.
      final kept = _keptBase;
      if (kept != null && (identical(doc, ref.read(debouncedDocumentProvider)) || _docHasStroke(doc, kept.stroke))) {
        _dropKeptBase(notify: false);
      }
      _baseKey = result.contentKey;
      _set(base: result.image, baseDoc: doc);
      if (old != null) _disposeLater(old);

      // Retouch overlays take their preview from the displayed output.
      ref.read(developOutputProvider.notifier).update(result.image.clone());
      ref.read(lastRenderedDocumentProvider.notifier).set(doc);
      // Tell overlays and performance scripts that this frame is there.
      ref.read(renderedPreviewGenerationProvider.notifier).increment();

      // After the first render, warm up node by node when idle. Any texture will do as sampler.
      if (!_warmedUp && debugWarmup) {
        _warmedUp = true;
        _runWarmup(shaders, result.image, wide: CanonicalSource(src, doc.source).wide);
      }
      // First final frame of this photo: prepare the next finer source level when idle. Without
      // full-size pixels (RAW from the decode cache) nothing can be prepared, so do not record it
      // as done: the base is checked again when the pixels arrive. Standard images need none of
      // this.
      if (!draft &&
          !isDragging &&
          !identical(_levelWarmedFor, src) &&
          CanonicalSource(src, doc.source).pixels != null) {
        _levelWarmedFor = src;
        unawaited(_prewarmSourceLevel(shaders, src, doc));
      }
      if (!draft && !isDragging) {
        if (!_fineNow() && identical(doc, ref.read(debouncedDocumentProvider))) _slowPicture.done(doc);
        _armSelectedCoverage();
        _armLive();
        // A covered base changed nothing visible: keep a prefetch that is already scheduled.
        if (!(hidden && _prefetchArmed == _prefetchGen)) _armPrefetch();
      }
    } on DocRenderCancelled {
      // Yielded to a new change, which the finally block handles.
    } on DisposedImageException {
      // The texture is gone: skip this frame.
      debugPrint('[ViewportRender] base skipped: source image disposed');
    } catch (e, st) {
      // A missing shader or failed node: keep the last frame instead of showing an incomplete one.
      debugPrint('[ViewportRender] base failed, keeping last frame: ${describeFailedRender(e, st, doc)}');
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

  /// Waits before rendering the base: for the running batch while tiles cover the viewport
  /// ([coveringBatch]), and for [kHiddenBaseDelay] without changes while fully covered.
  ///
  /// Returns at once when the base is visible again or has no first frame.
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
      // Also woken on dispose, after which the state cannot be read.
      if (_disposed) return;
      // No changes while waiting: idle long enough. When woken because the base is visible again,
      // the next round returns.
      if (docGen == _docGen && _hiddenBehindTiles()) return;
    }
  }

  /// Prepares the source one level finer than the reduced image in the render cache
  /// ([DocRenderExecutor.prewarmFinerLevel]).
  ///
  /// The first base of a document that resamples and tiles at about 50% zoom need it, and would
  /// otherwise wait for it to be reduced from the full-size pixels. Stops when the photo changes
  /// and yields to visible rendering and interaction.
  Future<void> _prewarmSourceLevel(ShaderRegistry shaders, ui.Image src, EditDocument doc) async {
    final ticket = _scheduler.begin(RenderLane.prefetch);
    try {
      await _executorFor(shaders).prewarmFinerLevel(
        CanonicalSource(src, doc.source),
        isCancelled: () => _disposed || !identical(ref.read(previewSourceProvider), src),
      );
    } on DocRenderCancelled {
      // The photo changed.
    } catch (e, st) {
      // Only a warm-up: computed on demand after a failure.
      debugPrint('[ViewportRender] source level prewarm failed: ${describeError(e, st)}');
    } finally {
      ticket.end();
    }
  }

  void _runWarmup(ShaderRegistry shaders, ui.Image sample, {required bool wide}) {
    if (_disposed) return;
    ui.Image clone;
    try {
      clone = sample.clone();
    } catch (_) {
      return;
    }
    final tasks = buildWarmupTasks(shaders: shaders, sample: clone, wide: wide);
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
        wide: wide,
      ),
    );
  }


  // ---- Mask hint ----
  //
  // The overlay only reports which local adjustment to show ([showMask]).
  // - Zoomed in, visible tiles are rendered with `Tap.mask` ([_runMaskTiles]): same level and keys
  //   as the result tiles, cached as `CacheKind.mask`. They are a task of their own in the
  //   `background` lane after the result tiles, which should not wait for them, and are swapped by
  //   the same rules.
  // - One whole image ([maskBaseLodFor]) lies below: alone at fit, and filling newly visible areas
  //   when zoomed in. While covered by mask tiles it is delayed like the base.
  // - Mask tiles are used only while they are current. When a drag changes the mask, only the whole
  //   image is shown ([_maskWhole]) and follows every change at its own pace. The same when the
  //   mask session of a stroke uses the whole image. Tiles take over again as a complete batch.
  // - While painting, the mask session works on these images ([_liveSpec]): on the visible tiles
  //   when all are current, otherwise on the whole image. Promoted images move in with their keys.
  // - When the brush points at a local adjustment without effect whose hint is off, its mask is
  //   rendered but not shown, because the session needs it ([_maskRenderLocal]).
  //
  // After the hint is turned off or changes to another adjustment, old images leave the cache by
  // age.

  /// What the overlay reported: the local adjustment whose mask hint is shown (null for none), and
  /// who reported it.
  NodeId? _maskWant;
  Object? _maskOwner;

  /// Mask hint tiles on screen (of [_maskTilesFor]) and their content keys. Those missing in
  /// [_maskKeys] wait to be replaced.
  Map<TileId, ui.Image> _maskTiles = const {};
  final _maskKeys = <TileId, int>{};
  NodeId? _maskTilesFor;

  /// Document for which all visible mask hint tiles were last current ([_settleMaskOn]).
  EditDocument? _maskTilesDoc;

  /// For tests and performance scripts: the document for which all visible mask hint tiles were
  /// last current.
  @visibleForTesting
  EditDocument? get debugMaskTilesDoc => _maskTilesDoc;

  /// Whether the mask hint is only the whole image, although the zoom needs tiles.
  ///
  /// True when visible mask tiles are not current and will not be for a while: a drag changes the
  /// mask ([_runMaskBase] compares keys), or the mask session of a stroke uses the whole image
  /// ([_beginLiveSlot]). Mask tiles are released then, since only one image may draw each pixel.
  /// Ends in the same update that swaps in a complete and current batch, outside of drags, strokes
  /// and promotions ([_runMaskTiles], [_fillFromCache]), so that old tiles never flash.
  bool _maskWhole = false;

  /// For tests: whether the mask hint is only the whole image.
  @visibleForTesting
  bool get debugMaskWhole => _maskWhole;

  /// The whole mask hint: image, content key, local adjustment, document, and whether it was
  /// rendered as `transient` during a drag.
  ///
  /// The key is null for the last frame of a stroke whose promotion gave nothing. The document is
  /// null for a promoted image, whose key belongs to the committed document, so that the next check
  /// hits the cache. A transient one is rendered again after release.
  ({ui.Image image, int? key, NodeId local, EditDocument? doc, bool transient})? _maskBase;
  bool _maskBaseRendering = false;
  bool _maskBasePending = false;

  /// Completes when the running render of the whole mask hint ends. Set only in the preview lane or
  /// above: the lowest lane waits for all others, so a task with a ticket waiting for it would
  /// deadlock.
  Completer<void>? _maskBaseDone;

  /// How often the whole mask hint came from a stroke ([_adoptPromotion]).
  ///
  /// Those are newer than a render already running, whose document was read at its start. When the
  /// count has changed since, its result is dropped and rendered again, or the hint would go back
  /// to the state before the stroke for a moment.
  int _maskBaseAdopted = 0;
  final _maskBaseLater = Debouncer();

  /// For tests: document of the whole mask hint, null for a promoted or kept one.
  @visibleForTesting
  EditDocument? get debugMaskBaseDoc => _maskBase?.doc;

  /// The task for mask hint tiles ([_runMaskTiles]) is running; it was requested again meanwhile,
  /// possibly by a caller that needs it right after the result.
  bool _maskTilesRendering = false;
  bool _maskTilesPending = false;
  bool _maskTilesPendingUrgent = false;

  /// Set while the running task waits for its turn in the `background` lane: completing it makes it
  /// give way to a request that must follow at once.
  Completer<void>? _maskTilesHurry;

  /// How often mask tiles came from a stroke ([_adoptPromotion]). They are newer than a task
  /// started before ([_runMaskTiles]), which then drops its result unless that is of the current
  /// document, and renders again.
  int _maskTilesAdopted = 0;

  /// A delayed render of the covered whole mask hint is scheduled (counts as unfinished in
  /// [debugIdle]).
  bool _maskBaseScheduled = false;

  /// Raised when the local adjustment to render or the source changes: a running render is dropped.
  int _maskGen = 0;

  /// The local adjustment last rendered, to detect changes of [_maskRenderLocal].
  NodeId? _maskRenderedFor;

  /// The local adjustment whose mask hint is on screen: that of the stroke while painting, even
  /// when the hint is off, otherwise the reported one.
  NodeId? get _maskShown => _strokeIntent?.mask?.local ?? _maskWant;

  /// The local adjustment whose mask is rendered, though not always shown (see above).
  NodeId? get _maskRenderLocal => _maskWant ?? _armIntent?.mask?.local;

  /// Output level of the whole mask hint: long edge up to 1024 px.
  ///
  /// The level of the base would be sharper, but while painting the session assembles the whole
  /// image in every frame, which is too slow on a phone.
  static int maskBaseLodFor(EditDocument doc) => wholeImageLod(doc, DocPurpose.maskView, 1024);

  static final _maskMemo = Expando<Map<NodeId, bool>>('maskHint');

  /// Whether [local] has a mask to show in [doc]. Not when it is missing, a placeholder or has all
  /// components off. The same test as in the render graph, remembered per document.
  static bool _hasMask(EditDocument doc, NodeId local) => (_maskMemo[doc] ??= {})[local] ??=
      DocGraphBuilder.build(doc, maskLocal: local).maskEnd.containsKey(local);

  /// Shows the mask hint of [local], null for none. [owner] is the reporting overlay ([hideMask]).
  void showMask(NodeId? local, {Object? owner}) {
    if (_disposed) return;
    _maskOwner = local == null ? null : owner;
    if (local == _maskWant) return;
    _maskWant = local;
    _maskChanged();
  }

  /// Called when the overlay [owner] is unmounted. Does nothing when another has reported since:
  /// the new one is mounted before the old one goes.
  void hideMask(Object owner) {
    if (_disposed || !identical(_maskOwner, owner)) return;
    showMask(null);
  }

  /// For tests: content keys of the mask hint tiles.
  @visibleForTesting
  Map<TileId, int> get debugMaskKeys => Map.unmodifiable(_maskKeys);

  /// For performance scripts: cache keys of the tiles and the base on screen
  /// ([CacheKind.finalTile]).
  @visibleForTesting
  ({Map<TileId, int> tiles, int? base}) get debugShownKeys => (tiles: Map.unmodifiable(_keys), base: _baseKey);

  /// Updates the state after the mask hint to show or render may have changed. Drops images of
  /// another local adjustment and renders the new ones.
  void _maskChanged() {
    final local = _maskRenderLocal;
    if (local != _maskRenderedFor) {
      _maskRenderedFor = local;
      _maskGen++;
      // Another local adjustment: its tiles are swapped in as a complete batch anyway. Not while
      // painting, which shows its own.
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

  /// Shows the mask hint only as whole image ([_maskWhole]) and releases its tiles, or keeps them
  /// for now with [keepTiles] ([_maskTilesHeld]). Then checks the whole image against the current
  /// document.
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

  /// Mask tiles from before pointer down stay on screen until the mask session, which works on the
  /// whole image, has its first result ([_maskWholeIfWholeSlot]).
  ///
  /// The covered whole image is rendered late and may lack the last few strokes, so showing it at
  /// pointer down would drop them from the hint. The tiles go in the same update that shows the
  /// image of the session ([_showLive]) or the promoted one ([_adoptPromotion]). A stroke that ends
  /// without any keeps them ([_endMaskHold]).
  bool _maskTilesHeld = false;

  /// Releases held mask tiles ([_maskTilesHeld]) once the whole image is up.
  void _dropHeldMaskTiles() {
    if (_maskWhole && _maskTilesHeld) _dropMaskTiles(notify: false);
    _maskTilesHeld = false;
  }

  /// The stroke ended without a whole image from the session: the held tiles stay, and the hint is
  /// no longer only the whole image.
  void _endMaskHold() {
    if (_maskWhole && _maskTilesHeld) _maskWhole = false;
    _maskTilesHeld = false;
  }

  /// Releases all mask hint tiles on screen.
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

  /// Puts mask hint tiles of [local] on screen.
  ///
  /// With [visible], releases tiles of other levels in the same update once all visible ones are of
  /// this batch ([keys]), so that no finer old tile covers a new one.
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

  /// When all visible mask hint tiles show [local] in [doc] ([keys]), records [doc] and releases
  /// the others (other levels, outside the viewport). [arm]: then prepares the mask session.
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
    // The mask session builds on them and can be prepared now.
    if (arm) _armLive();
  }

  /// Whether current mask hint tiles of [local] cover the visible area of [t].
  bool _maskCurrent(_Target t, NodeId local) =>
      _maskTilesFor == local &&
      identical(_maskTilesDoc, t.doc) &&
      t.visible.isNotEmpty &&
      t.visible.every((v) => _maskTiles.containsKey(v) && _maskKeys.containsKey(v));

  /// Whether tiles hide the whole mask hint. Never while it is the only one shown ([_maskWhole]).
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

  /// The document for the whole mask hint.
  ///
  /// The latest one when a drag changes the mask of this local adjustment (components, opacity,
  /// invert), so that the hint keeps up with the handle. Otherwise the throttled
  /// [debouncedDocumentProvider], also after a change of geometry, so that hint and picture match.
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

  /// Renders the whole mask hint of [_maskRenderLocal] for [_maskBaseWants].
  ///
  /// One at a time: when something changes meanwhile, it runs again. While covered by tiles it is
  /// delayed ([late]: the delay is over).
  ///
  /// During a drag with tiles it first compares the keys of the visible mask tiles without
  /// rendering. When they are current, the drag does not change the mask and the tiles stay.
  /// Otherwise it shows only the whole image ([_enterMaskWhole]) and renders that for every change:
  /// in the lane of the visible tiles, to be independent of the slower tile batches, and as
  /// `transient`, so a final one follows after release.
  Future<void> _runMaskBase({bool late = false}) async {
    // Not without the main preview, which holds `MaskHintLayer`. Not while painting or promoting
    // either: the session provides the hint, and this would only wait at a checkpoint.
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
      // No mask to show (placeholder, all components off): do not keep the old one.
      if (cur != null && cur.local == local) {
        _maskBase = null;
        _disposeLater(cur.image);
        _set();
      }
      if (_maskTilesFor == local) _dropMaskTiles();
      return;
    }
    final dragging = ref.read(isUserDraggingSliderProvider);
    // Already of this document. A transient one from a drag is rendered again after release.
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
            // The drag does not change the mask, and the tiles on screen are current. Only visible
            // ones were compared: release the others, and record nothing when the viewport changed
            // meanwhile.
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
      // The only mask hint while dragging.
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
      // A promotion replaced the whole image meanwhile ([_maskBaseAdopted]) and is newer: drop this
      // one and render again.
      if (_disposed || gen != _maskGen || adopted != _maskBaseAdopted) {
        r.dispose();
        return;
      }
      final old = _maskBase;
      _maskBase = (image: r.image, key: r.contentKey, local: local, doc: doc, transient: dragging);
      if (old != null) _disposeLater(old.image);
      _set();
      _selEvent('mb1');
      // The mask session builds on it when it uses the whole image (at fit, or without current mask
      // tiles).
      if (!dragging) _armLive();
    } on DocRenderCancelled {
      // Invalidated meanwhile.
    } catch (e, st) {
      debugPrint('[ViewportRender] mask hint failed: ${describeError(e, st)}');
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

  /// Renders the visible mask hint tiles of [_maskRenderLocal] at the idle level, as a task of its
  /// own in the `background` lane after the result tiles.
  ///
  /// Swaps them like result tiles: all at once when they replace stale ones or another level or
  /// adjustment, one by one when they only fill gaps. While only the whole image is shown
  /// ([_maskWhole]), they take over as a complete and current batch outside of drags, strokes and
  /// promotions.
  ///
  /// One at a time. A document change does not stop it, since the result is still newer than the
  /// screen, but it runs again. A viewport change stops it after a tile. Not during a drag, where
  /// unchanged tiles stay and a changed mask shows the whole image, and not while painting or
  /// promoting, where the session provides the hint.
  ///
  /// [afterStale]: the result batch has just replaced stale tiles (undo, redo), so the mask tiles
  /// are probably stale too. Then this does not queue but starts after the frame with the result
  /// and does not yield at checkpoints until the next pointer down, or the hint would follow
  /// visibly late. The lane stays the same, so nothing waits for it.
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
      // No mask to show any more (all components off): do not keep the old one.
      if (_maskTilesFor == local) _dropMaskTiles();
      return;
    }
    // All current, nothing to render.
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
    // Whether the result can no longer be shown: viewport, local adjustment or source changed, or
    // the document changed and a promotion has put newer tiles on screen ([_maskTilesAdopted]).
    bool gone() =>
        _disposed ||
        viewGen != _viewGen ||
        gen != _maskGen ||
        local != _maskRenderLocal ||
        (docGen != _docGen && adopted != _maskTilesAdopted);
    try {
      if (urgent) {
        // Let the frame with the result go first.
        await Future.any([SchedulerBinding.instance.endOfFrame, Future<void>.delayed(_kTraceFrameWait)]);
      } else {
        final hurry = _maskTilesHurry = Completer<void>();
        await Future.any([ticket.turn(), hurry.future]);
        _maskTilesHurry = null;
        // A request that must follow at once came in: give way, the finally block starts over for
        // it.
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
        // Complete batch: show it and leave whole-image mode in the same update.
        _maskWhole = false;
        _selEvent('maskTiles');
      }
      if (fresh.isNotEmpty) _showMaskTiles(local, fresh, keys, visible: t.visible);
      if (current) _settleMaskOn(t.doc, local, t.visible, keys);
    } on DocRenderCancelled {
      _disposeTiles(fresh.values);
    } catch (e, st) {
      _disposeTiles(fresh.values);
      debugPrint('[ViewportRender] mask hint tiles failed: ${describeFailedRender(e, st, t.doc)}');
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


  // ---- Live session ----
  //
  // The overlay reports where the brush points ([liveArm]), and a session is prepared when idle
  // (`DocRenderExecutor.beginLive`: render graph, keys, checkpoints of the targets, committed
  // coverage). On pointer down ([liveStart]) it is used if it still matches, otherwise prepared
  // then. The overlay reports every point ([liveUpdate]), but the session updates once per frame,
  // at its start, with all points so far; only the first point of a prepared stroke is computed at
  // once. The passes do not wait for the commit, and the result is in the state when this frame is
  // built. On release ([liveCommit]) the session puts its last images into the cache under the keys
  // of the committed document (promotion), and they move to the screen: tiles into `state.tiles`,
  // base and mask hint kept ([_keptBase]) until normal rendering replaces them. That then hits the
  // cache, so the picture does not change.
  //
  // Targets are the visible tiles when the zoom needs tiles, otherwise the base. Images are passed
  // with their content keys, so that the session can tell whether they show the document before the
  // stroke. When document or viewport change while painting, a new session is opened and catches up
  // with the whole stroke.

  /// Where the brush points (reported by the overlay [_armOwner]), and the intent of the current
  /// stroke, non-null from pointer down to release.
  LiveBrushIntent? _armIntent;
  Object? _armOwner;
  LiveBrushIntent? _strokeIntent;

  /// The prepared or active sessions, one for the result and one for the mask hint.
  _LiveGroup? _liveGroup;

  /// The latest stroke to compute in this frame, and the last one reported, for catching up in a
  /// new session.
  Stroke? _liveStroke;
  Stroke? _lastLiveStroke;
  bool _liveFrameQueued = false;
  bool _liveBusy = false;

  /// The result computed right at pointer down ([liveUpdate]) is in the state, but no frame has
  /// drawn it yet.
  bool _firstWaiting = false;

  /// Trace of the current stroke while there is no real result, and traces of released strokes
  /// without one, kept until the document on screen contains them. `seen`: the document has
  /// contained the stroke, so when it is gone, it was undone.
  LiveTrace? _liveTrace;

  /// The current stroke in display coordinates ([liveUpdate]), for the trace.
  LiveTrace? _liveDisplay;

  /// The stroke shows its real result: from now on only the part after the result is traced
  /// ([_tailSlot]). Cleared when the session is reopened ([_restartLive]).
  bool _strokeReal = false;

  /// [_liveFrame] last found no real result and showed the trace. [_queueTrace] then updates it in
  /// every frame until the result is there.
  bool _tracePending = false;

  /// [_liveFrame] has decided for this stroke and session whether it was ready.
  bool _liveDecided = false;

  /// The session was not ready at pointer down ([_armedReady]) or was reopened: show the trace
  /// until the first real result, even if the session could produce one in this frame. While the
  /// coverage of the last stroke is still being stored, that first frame takes about twice as long
  /// as a trace.
  bool _traceFirst = false;
  bool _traceQueued = false;

  /// Whether the result of the current stroke does not follow every frame ([LiveBrushIntent.lags]).
  bool get _lagging => _strokeIntent?.lags ?? false;

  /// The session after whose result the trace continues, from its `shownPoints`. Null for no trace.
  ///
  /// Always the session of the mask hint if there is one, otherwise that of the result: trace and
  /// hint have the same red, so the trace looks like more of the hint, without overlap or gap. Only
  /// while that session waits for its next block ([_LiveSlot.waiting]), or always for a lagging
  /// stroke. Comparing point counts would not do, because a normal result a frame late would make
  /// the trace flicker.
  _LiveSlot? get _tailSlot {
    final g = _liveGroup;
    if (g == null || !_strokeReal) return null;
    final m = g.mask;
    final slot = m != null && m.ready != null ? m : g.effect;
    return _lagging || slot.waiting != null ? slot : null;
  }

  /// Traces that stay between the release and the promotion of a lagging stroke, by its sessions.
  /// `shown` is the part on screen at release, `whole` the whole stroke, which replaces it when the
  /// promotion gives nothing and stays until the document on screen contains the stroke.
  final _promoTraces = Map<_LiveGroup, ({LiveTrace shown, LiveTrace whole})>.identity();

  /// The trace to draw now: the whole stroke before the first real result, then only the part after
  /// the result of [_tailSlot], starting at its last point so that it does not cover the result.
  ///
  /// Null when there is nothing to trace or no display coordinates.
  LiveTrace? _traceNow() {
    final d = _liveDisplay;
    if (d == null || !_strokeReal) return d;
    final slot = _tailSlot;
    if (slot == null || slot.shownPoints >= d.points.length) return null;
    return d.startingAt(math.max(0, slot.shownPoints - 1));
  }

  /// Updates the trace after the real result to the latest points ([_traceNow]). Does nothing when
  /// unchanged.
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

  /// Consecutive extra frames ([_liveFrame]) after a preparation has ended without new points.
  /// Reset by a new point.
  int _idleReplays = 0;
  static const _kMaxIdleReplays = 8;
  final _keptTraces = <_KeptTrace>[];

  /// Test hook: awaited before a promotion, so that the next stroke starts during it.
  @visibleForTesting
  static Future<void> Function()? debugBeforePromote;

  /// For performance scripts: number of frames with a trace. Those that continue a real result are
  /// counted in [debugTailFrames] instead.
  int debugTraceFrames = 0;
  int debugTailFrames = 0;

  /// For performance scripts: number of points of the stroke on screen, the largest of both results
  /// and the trace. Only grows within a stroke.
  int debugFeedbackShownPoints = 0;

  /// The promotion after release is running. Meanwhile the committed document is not rendered, so
  /// that it hits the cache later, and the next stroke waits.
  ///
  /// [_promotingGroup] has the sessions of that stroke, to be invalidated when the photo changes
  /// and on dispose.
  Future<void>? _promoting;
  _LiveGroup? _promotingGroup;

  /// Sessions of promoted strokes whose committed coverage is still being stored, to be invalidated
  /// when the photo changes and on dispose.
  final _storingGroups = <_LiveGroup>{};

  /// Registration of the current stroke in [RenderLane.live]. Taken at pointer down, passed to the
  /// promotion on release, and ended on cancel or a change of photo.
  ///
  /// A stroke without new points for [liveIdleYield] gives it up ([_liveIdleCheck]) and takes it
  /// again with the next point.
  RenderTicket? _liveTicket;

  /// Time without new points after which a stroke gives up the live lane, keeping its sessions and
  /// the picture.
  ///
  /// The lane otherwise ends only with a pointer up, a cancel, an unmount or a change of photo. On
  /// Windows none of these may come when the window loses focus while the button is held, and all
  /// lower lanes would wait until the next click. Shorter would be worse: when painting goes on
  /// after the lane was given up, work already submitted can delay a frame or two.
  ///
  /// Tests may change it.
  static Duration liveIdleYield = const Duration(seconds: 3);

  /// Time of the last point or of pointer down (monotonic clock), and the timer for the check, set
  /// only while the lane is held.
  Duration _lastLivePoint = Duration.zero;
  Timer? _liveIdleTimer;

  /// Number of sessions being prepared or promoted ([debugIdle]).
  int _liveWork = 0;
  final _liveRetarget = Debouncer();

  /// Content key of the base. The session uses it to tell whether that image shows the document
  /// before the stroke: during a drag, before the full-size pixels arrive or before a new source is
  /// rendered, the document is the same but the pixels differ.
  int? _baseKey;

  /// For tests and performance scripts: frames from live sessions; those of them that arrived after
  /// their frame was built and so came one late; and points of the stroke in the result on screen
  /// (0 at pointer down, and always when the stroke does not change the picture).
  int debugLiveFrames = 0;
  int debugLiveLateFrames = 0;
  int debugLiveShownPoints = 0;

  /// For performance scripts: calls of `update`, passes and pixels of each session (`effect`,
  /// `mask`). The pass hook of the scripts records the last two by [debugLiveSlotNow]. Includes the
  /// assembling pass ([LiveSession.debugAssembles]).
  final debugLiveWork = <String, List<int>>{'effect': [0, 0, 0], 'mask': [0, 0, 0]};

  /// For performance scripts: the session now in `update` (`effect` or `mask`), otherwise null.
  static String? debugLiveSlotNow;

  /// Whether the mask hint updates only every other frame while the result session delivers real
  /// results ([_liveFrame]), because updating both in every frame is too slow on a phone.
  ///
  /// Each hint shown equals a cold render of a prefix of the stroke, and `commit` catches up with
  /// the whole stroke.
  static bool maskEveryOtherFrame = true;

  /// The next [_liveFrame] skips the mask session; it was skipped and still lacks the latest
  /// points.
  bool _skipMaskNext = false;
  bool _maskOwed = false;

  /// For tests: number of frames in which the mask session was skipped.
  int debugMaskSkips = 0;

  /// Images of the current stroke on screen. Owned here and released a frame after being replaced.
  Map<TileId, ui.Image> _liveTiles = const {};
  ui.Image? _liveBaseImg;

  /// Images from the mask session of the current stroke (of [_liveMaskLocal]): tiles, or
  /// [_liveMaskImg] with only a whole image.
  Map<TileId, ui.Image> _liveMaskTiles = const {};
  ui.Image? _liveMaskImg;
  NodeId? _liveMaskLocal;

  /// The promoted base kept after release until normal rendering replaces the base. The next stroke
  /// builds on it. A promoted mask hint moves directly into [_maskTiles] or [_maskBase].
  ///
  /// `key` is null for the last frame of a stroke whose promotion gave nothing ([_adoptPromotion]).
  /// It is only shown, and the next stroke does not build on it.
  ({ui.Image image, int? key, NodeId stroke})? _keptBase;

  /// For tests: whether a prepared session is waiting to be used.
  @visibleForTesting
  bool get debugLiveArmed => _strokeIntent == null && _liveGroup?.effect.ready != null;

  /// For performance scripts: whether all sessions are prepared and no stroke is running. The first
  /// frame after pointer down is then a real result ([_armedReady]).
  bool get debugLiveReady => _strokeIntent == null && _armedReady();

  /// Whether the sessions are open and their first frame needs no waiting
  /// (`LiveSession.readyToStart`: checkpoints of all targets and the committed coverage they read
  /// are there). Otherwise the stroke starts with a trace ([_traceFirst]).
  bool _armedReady() {
    final g = _liveGroup;
    if (_promoting != null || g == null) return false;
    bool ok(_LiveSlot? s) => s == null || (s.ready != null && s.ready!.readyToStart);
    return ok(g.effect) && (g.mask == null || ok(g.mask));
  }

  /// For performance scripts: duration of the last promotion in milliseconds, from the commit of
  /// the session to the swap on screen. Null before the first.
  double? debugLastPromotionMs;

  /// For performance scripts: number and durations in milliseconds of coverage blocks prepared
  /// around the brush tip by the committed strokes (`LiveSession.debugTipBlocks`), both sessions
  /// together.
  int debugTipBlocks = 0;
  final debugTipBlockMs = <double>[];

  /// For tests: preparations of the selected coverage started, invalidated and unfinished
  /// ([_armSelectedCoverage]).
  @visibleForTesting
  int debugSelJobs = 0;
  @visibleForTesting
  int debugSelCancels = 0;
  @visibleForTesting
  int get debugSelBusy => _selBusy;

  /// For performance scripts: events of the coverage preparation (started, resumed, done,
  /// invalidated) and the end of the live lane, with times.
  final debugSelEvents = <(String, Duration)>[];

  /// Whether [debugSelEvents] is recorded. Off in the app, where every stroke would build strings
  /// and read the clock for nothing.
  static bool debugRecordSelEvents = false;

  void _selEvent(String what) {
    if (!debugRecordSelEvents) return;
    if (debugSelEvents.length >= 512) debugSelEvents.removeRange(0, 256);
    debugSelEvents.add((what, monotonicNow()));
  }

  /// For tests: whether all reported points are in the picture, with nothing waiting or being
  /// computed.
  @visibleForTesting
  bool get debugLiveSettled =>
      !_liveBusy && !_liveFrameQueued && _liveStroke == null && !debugLiveWaiting.effect && !debugLiveWaiting.mask;

  /// For tests: whether each session waits for its next block, and the points in the shown result
  /// of the mask session.
  @visibleForTesting
  ({bool effect, bool mask}) get debugLiveWaiting =>
      (effect: _liveGroup?.effect.waiting != null, mask: _liveGroup?.mask?.waiting != null);
  @visibleForTesting
  int get debugLiveMaskShownPoints => _liveGroup?.mask?.shownPoints ?? 0;

  /// For tests: the executor of this preview, to count node executions.
  @visibleForTesting
  DocRenderExecutor? get debugExecutor => _executor;

  /// For tests and performance scripts: the active or prepared session of the result.
  LiveSession? get debugLiveSession => _liveGroup?.effect.ready;

  /// For performance scripts: the active or prepared session of the mask hint.
  LiveSession? get debugLiveMaskSession => _liveGroup?.mask?.ready;

  /// For tests: the visible tiles, nearest to the center first. Empty when no tiles are needed.
  @visibleForTesting
  List<TileId> get debugVisibleTiles => (_fineNow() ? _target(coarse: false)?.visible : null) ?? const [];

  /// Why [_liveSpec] last gave nothing: what was not settled yet.
  String? _specMiss;

  /// For performance scripts: why a stroke would not be ready now, null when it is
  /// ([debugLiveReady]).
  ///
  /// `stroke` (painting), `promoting`, `noGroup <reason>` (no session, with the reason from
  /// [_liveSpec]), or `effect` / `mask` with `opening` or `notReady` (open, but not
  /// `readyToStart`).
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

  /// Reports where the brush points, null without a brush tool, and prepares the live sessions when
  /// idle.
  ///
  /// Called by the overlay when its placement or mask hint changes; does nothing when they are the
  /// same. For [owner] see [liveDisarm].
  void liveArm(LiveBrushIntent? intent, {Object? owner}) {
    if (_disposed) return;
    _armIntent = intent;
    _armOwner = intent == null ? null : owner;
    // Pointing at a local adjustment without effect and with its hint off: render its mask anyway,
    // since the session needs it.
    if (_maskRenderLocal != _maskRenderedFor) _maskChanged();
    _armLive();
    // With a mask hint, the coverage at its level is needed too. The same request does not start
    // again.
    _armSelectedCoverage();
  }

  /// The overlay [owner] was unmounted. Does nothing when another has reported since ([liveArm]):
  /// the new one is mounted before the old one goes.
  void liveDisarm(Object owner) {
    if (_disposed || !identical(_armOwner, owner)) return;
    liveArm(null);
  }

  /// Pointer down, before the first point. Returns the placement of the stroke: when the prepared
  /// session still matches, the one it was prepared with. The commit must use it, so that new items
  /// keep the ids used on screen.
  BrushStrokePlacement liveStart(LiveBrushIntent intent) {
    if (_disposed) return intent.placement;
    // No session is possible (a component with edge-aware refinement): show only the trace until
    // release.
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
    // A coverage preparation ([_armSelectedCoverage]) is not cancelled. It stops at its next
    // checkpoint while the live lane is held and continues after release. Show the mask hint during
    // the stroke, even when it is off.
    _set();
    final wait = _promoting;
    if (wait != null) {
      // The last stroke is still being promoted, and this one builds on its images and cache
      // entries: open the session afterwards and catch up with the points. The last frame of that
      // stroke stays until the promoted images replace it ([_clearLiveDisplay]).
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
    // A lagging stroke starts with a trace even when prepared, because its first result takes long.
    _traceFirst = !_armedReady() || _lagging;
    return _strokeIntent!.placement;
  }

  /// Reports the current stroke, once per point. A view of the sampler is enough. Computed once per
  /// frame, at its start.
  ///
  /// [display] has the same points in display coordinates (those of the preview content, like tiles
  /// and base), and [displayWidth] is the brush diameter there. They are drawn as trace in frames
  /// without a real result.
  void liveUpdate(Stroke stroke, {List<ui.Offset>? display, double? displayWidth}) {
    if (_disposed || _strokeIntent == null) return;
    _holdLiveLane();
    // A trace-only stroke (spot heal) has no session to update.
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
    // Compute the first result of a prepared stroke now, so that it is ready for the next frame.
    // Later points are merged per frame. In the middle of a frame the state cannot change, so queue
    // as usual.
    final phase = SchedulerBinding.instance.schedulerPhase;
    final between = phase == SchedulerPhase.idle || phase == SchedulerPhase.postFrameCallbacks;
    if (between && !_traceFirst && !_liveDecided && !_liveBusy && _liveGroup != null) {
      _liveFrame(first: true);
    } else {
      _queueLiveFrame();
    }
  }

  /// Updates the trace to the latest points, once per frame at its start.
  ///
  /// Separate from [_liveFrame], which does not run without a session or while waiting for one or
  /// for a result; the trace must not stop then. With a session whose readiness is not known yet,
  /// [_liveFrame] decides in the same frame.
  void _queueTrace() {
    if (_traceQueued || (_strokeReal && _tailSlot == null)) return;
    _traceQueued = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _traceQueued = false;
      if (_disposed || _strokeIntent == null || (_strokeReal && _tailSlot == null)) return;
      final display = _liveDisplay, stroke = _lastLiveStroke;
      if (display == null || stroke == null) return;
      if (_strokeReal) {
        // There is a result already: keep the part after it at the brush tip.
        _updateTail();
        return;
      }
      // With a session, draw here only when it was found not ready, or when [_liveFrame] is still
      // busy with the previous stroke or session and will not run in this frame. Otherwise leave it
      // to [_liveFrame].
      if (_liveGroup != null && !_tracePending && (_liveDecided || !_liveBusy)) return;
      if (identical(_liveTrace, display)) return;
      if (_liveTrace == null) _selEvent('trace tq');
      _liveTrace = display;
      debugTraceFrames++;
      debugFeedbackShownPoints = stroke.points.length;
      _set();
    });
  }

  /// Drops the stroke (abandoned while pending, or the pointer was cancelled): removes the live
  /// picture. Nothing was cached.
  void liveCancel() {
    if (_disposed || _strokeIntent == null) return;
    _strokeIntent = null;
    _liveStroke = null;
    _lastLiveStroke = null;
    _liveRetarget.cancel();
    _dropLiveGroup();
    _endLiveTicket();
    _endMaskHold();
    // Hide a mask hint shown only for the stroke.
    _set();
    _armLive();
    _armSelectedCoverage();
    // While painting, neither the whole mask hint nor its tiles were rendered, and the document did
    // not change, so nothing else would start them.
    _runMaskBase();
    if (_fineNow()) _runMaskTiles();
  }

  /// Keeps the trace of [stroke] until the document on screen contains it ([_set]). Removes it when
  /// the document never does (undone, commit failed).
  void _keepTrace(LiveTrace trace, NodeId stroke) {
    final doc = ref.read(debouncedDocumentProvider);
    final kept = _KeptTrace(trace, stroke, doc);
    // Kept only after a failed promotion ([liveCommit]): the document may already contain the
    // stroke.
    kept.seen = doc != null && _docHasStroke(doc, stroke);
    _keptTraces.add(kept);
    // When a commit and its undo are merged by the throttle, the document never changes and its
    // listener is not called. Remove the trace if the stroke is still missing after a while.
    Timer(_kKeptTraceCheck, () {
      if (_disposed || !_keptTraces.contains(kept)) return;
      final d = ref.read(debouncedDocumentProvider);
      if (d == null || !_docHasStroke(d, kept.stroke)) {
        _keptTraces.remove(kept);
        _set();
      }
    });
  }

  /// Pointer up: the stroke is final. Call this before committing it to the document.
  ///
  /// The session puts the last picture into the cache under the keys of the committed document
  /// (promotion). The new document is rendered only after that, so that it hits the cache and the
  /// picture does not change. When the commit is refused, call [liveCancelCommitted] next.
  void liveCommit(Stroke stroke) {
    if (_disposed || _strokeIntent == null) return;
    // A trace follows the result (lagging stroke, or waiting for a block): this part must stay on
    // screen at release, or the whole stroke without a result.
    final tail = _tailSlot;
    final lag = _lagging || tail != null;
    final tempMask = _maskShown != _maskWant;
    // A trace that continues a temporary mask hint disappears together with it.
    final dropTail = tempMask && (tail?.isMask ?? false);
    final lagShown = lag && !dropTail ? _traceNow() : null;
    final lagWhole = lag ? _liveDisplay : null;
    _strokeIntent = null;
    _liveStroke = null;
    _lastLiveStroke = null;
    _liveRetarget.cancel();
    // A mask hint shown only for the stroke is hidden on release.
    if (dropTail) _liveTrace = null;
    if (tempMask) _set();
    final g = _liveGroup;
    // With a prepared session or a result, such a stroke is promoted as usual: `commit` computes
    // the whole stroke once more, and until then the last result and the trace stay
    // ([_promoTraces]). Otherwise it is handled as "keep the trace" below.
    final lagPromote = lag && g != null && _lagPromotable(g, stroke);
    // No real result on screen at release: keep the trace. The same for a stroke that has not
    // reached its first frame, for example a quick tap; [_liveTrace] is set only in that frame, so
    // decide here as the frame would.
    final trace = lagPromote ? null : (_liveTrace ?? _traceBeforeFirstFrame(g, stroke));
    if (g == null && trace == null) {
      // Neither a session nor a trace (no display coordinates): render the committed document as
      // usual.
      _endMaskHold();
      _clearLiveDisplay();
      _endLiveTicket();
      return;
    }
    if (trace != null) {
      // No real result at release: no promotion. The document is rendered as usual, and the trace
      // stays until it contains the stroke.
      _liveGroup = null;
      g?.close();
      _liveTrace = null;
      // Keep the latest points: the last ones may not have reached a frame and are missing in
      // [trace].
      _keepTrace(_liveDisplay ?? trace, stroke.id);
      _endMaskHold();
      _clearLiveDisplay(notify: false);
      _endLiveTicket();
      _selEvent('up');
      _selEvent('liveEnd');
      _set();
      return;
    }
    if (g == null) return; // handled above: without g there is a trace
    _liveGroup = null;
    if (lagPromote) {
      // The trace after the result now waits for the promotion: neither the commit nor the next
      // stroke removes it, only the swap to the promoted images.
      _liveTrace = null;
      if (lagShown != null && lagWhole != null) _promoTraces[g] = (shown: lagShown, whole: lagWhole);
      _set();
    }
    final before = _promoting;
    final done = Completer<void>();
    _promoting = done.future;
    _promotingGroup = g;
    _liveWork++;
    // Hold the lane until the promotion ends, also when an idle stroke had given it up
    // ([_liveIdleCheck]). The next stroke registers its own.
    _holdLiveLane();
    final ticket = _liveTicket;
    _liveTicket = null;
    _liveIdleTimer?.cancel();
    _liveIdleTimer = null;
    _selEvent('up');
    // The stroke in display coordinates, shown instead when the promotion fails because of a
    // rasterization failure.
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
        // Promote both sessions at the same time: each waits for the raster thread before it fills
        // the cache (`LiveSession._verifyAll`), and one after the other would wait twice. When one
        // fails, the other still completes and is used.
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
        // Any rasterization failure decides how it is handled below: the last frame of that session
        // is not kept.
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
          // Done once the picture is swapped. The coverage of the component is stored in the
          // background, and the next stroke waits for it only when it needs it
          // (`LiveSession._storing`).
          adopting = true;
          _adoptPromotion(g, stroke.id, effect, mask);
          debugLastPromotionMs = sw.elapsedMicroseconds / 1000;
        }
      } catch (e, st) {
        // The promotion failed: the committed document is rendered as usual. The session that
        // succeeded is used, and the last frame of the other stays until then ([_adoptPromotion]).
        // After a change of photo, a dispose or an error during the swap, everything is removed.
        debugPrint('[ViewportRender] live promotion failed: ${describeError(e, st)}');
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
          // An image of the session failed to rasterize (`LiveSession._verifyAll`). The last frame
          // of a session without a result may be that very image, and drawing it throws, so do not
          // keep it. Without a result, show the trace until the document on screen contains the
          // stroke.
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
        // The picture is swapped, so give up the live lane: waiting tasks and the next session
        // continue without waiting for the coverage to be stored. That continues in the preview
        // lane, with the session (which decides about a cancel) and the busy count kept until it is
        // done.
        ticket?.end();
        final stores = [?effect?.coverageStored, ?mask?.coverageStored];
        final storing = stores.isEmpty || _disposed ? null : _scheduler.begin(RenderLane.preview);
        void finish() {
          _storingGroups.remove(g);
          g.close();
          _liveWork--;
          // Nothing of this goes to the screen, so lower lanes need not wait.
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
          // The committed document can be rendered now. Its notification probably came earlier and
          // was held back by [_promoting].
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

  /// Whether a lagging stroke can be promoted at release: its session is open and has results or
  /// needs no preparation. The last computation in `LiveSession.commit` then takes a moment, with
  /// the trace on screen.
  ///
  /// Not when the session is still opening or needs preparation, because rendering the commit would
  /// wait for all of it.
  bool _lagPromotable(_LiveGroup g, Stroke stroke) {
    final s = g.effect.ready;
    return s != null && (s.realShown || s.readyFor(stroke));
  }

  /// Whether session [s] cannot give a real result for [stroke] now: still opening, or something it
  /// needs is not prepared.
  bool _sessionPending(LiveSession? s, Stroke stroke) =>
      s == null || (!s.realShown && !LiveSession.debugWaitForCoverage && !s.readyFor(stroke));

  /// The trace to keep when a stroke is released before its first frame, if that frame would have
  /// shown a trace ([_liveFrame]: not ready at pointer down, no session, or one still opening).
  ///
  /// Without this, the stroke would be promoted, and `LiveSession.commit` would first prepare
  /// checkpoints and blocks, with nothing on screen and the committed document waiting. A prepared
  /// session is promoted as usual. Null without display coordinates.
  LiveTrace? _traceBeforeFirstFrame(_LiveGroup? g, Stroke stroke) {
    final display = _liveDisplay;
    if (_strokeReal || display == null) return null;
    // The first frame was judged ready: its real result is being computed, and the promotion waits
    // for it.
    if (_liveDecided && !_tracePending) return null;
    if (g == null || _traceFirst) return display;
    return [g.effect, ?g.mask].any((slot) => _sessionPending(slot.ready, stroke)) ? display : null;
  }

  /// Called when the document did not change after [liveCommit] (read-only, commit refused): takes
  /// the committed picture off the screen again.
  void liveCancelCommitted() {
    if (_disposed) return;
    _dropKeptTraces();
    final wait = _promoting;
    void undo() {
      if (_disposed) return;
      _dropKeptBase();
      // The promoted mask hint shows the committed state too: render it again for the current
      // document.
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

  /// Pointer down or a new point: holds the live lane, registering again when it was given up.
  /// Called for every point, so it does little.
  void _holdLiveLane() {
    _lastLivePoint = monotonicNow();
    if (_liveTicket == null) {
      _liveTicket = _scheduler.begin(RenderLane.live);
      _selEvent('liveHold');
    }
    _liveIdleTimer ??= Timer(liveIdleYield, _liveIdleCheck);
  }

  /// Called by [_liveIdleTimer]: gives up the lane after [liveIdleYield] without a new point,
  /// otherwise waits for the rest of the time. Only affects scheduling; session and picture stay,
  /// and the release commits as usual.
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

  /// For tests: whether the stroke holds the live lane, with the timer running.
  @visibleForTesting
  bool get debugHoldsLiveLane => _liveTicket != null;
  @visibleForTesting
  bool get debugLiveIdleArmed => _liveIdleTimer != null;

  /// For tests: runs the check of [_liveIdleTimer], for use with a fake clock.
  @visibleForTesting
  void debugLiveIdleFire() => _liveIdleCheck();

  /// Another photo: drops the current stroke and releases everything live or kept on screen.
  void _liveReset() {
    _strokeIntent = null;
    _armIntent = null;
    _liveStroke = null;
    _lastLiveStroke = null;
    _liveRetarget.cancel();
    _dropLiveGroup(keepDisplay: true);
    _releaseCheckpoints();
    // Everything on screen belongs to the previous photo, including the last frame of a stroke
    // being promoted.
    _clearLiveDisplay(force: true);
    // A stroke being promoted belongs to the previous photo: neither show its result nor store its
    // coverage.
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
      // The first result was not drawn yet: this frame draws it, and later points come with the
      // next. Computing all again would put both in the GPU queue and delay the first.
      if (_firstWaiting) return _queueLiveFrame();
      _liveFrame();
    });
  }

  /// Computes the whole stroke so far again, after a new session was opened.
  void _replayLive() {
    final last = _lastLiveStroke;
    // A trace-only stroke has no session.
    if (last == null || (_strokeIntent?.traceOnly ?? false)) return;
    _liveStroke = last;
    _queueLiveFrame();
  }

  /// Updates the sessions to the latest stroke in this frame and puts their images on screen.
  /// [first]: computed directly at pointer down ([liveUpdate]) and not started by a frame, so it is
  /// never late.
  Future<void> _liveFrame({bool first = false}) async {
    if (_disposed || _strokeIntent == null || _liveBusy) return;
    final g = _liveGroup;
    final stroke = _liveStroke;
    if (g == null || stroke == null) return;
    _liveBusy = true;
    _liveStroke = null;
    if (debugRecordSelEvents && !_liveDecided) _selEvent('lf0 ready=${g.effect.ready == null ? 0 : 1}');
    // The sessions updated here: their images (null when unchanged) and the stroke they reached.
    final reached = <(_LiveSlot, LiveOverlay?, Stroke)>[];
    try {
      final slots = [g.effect, ?g.mask];
      // A session with a real result whose next update needs another block is not updated in this
      // frame. Decided before the first await, so that the trace continues in this frame.
      final judged = <_LiveSlot>{};
      for (final slot in slots) {
        if (slot.isMask && _skipsMask(g)) continue;
        judged.add(slot);
        _waitIfOutside(g, slot, stroke);
      }
      if (_strokeReal && _tailSlot != null) _updateTail();
      // Whether the session cannot give a real result in this frame.
      bool pendingOf(LiveSession? s) => _sessionPending(s, stroke);
      // The trace first: it is only a polyline drawn by the display layer and needs neither session
      // nor GPU queue.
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
        // Still opening: wait, with the trace on screen.
        final s = slot.ready ?? await slot.session;
        // Both this wait and `update` of the session before take time. After a release or a change
        // of sessions, leave them alone: `commit` computes the whole stroke itself.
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
        // Waiting for a block: keep the result until it is ready.
        if (slot.waiting != null && !slot.blockReady) continue;
        if (pendingOf(s)) {
          pending = true;
          // Prepare only after the frame with this trace has been submitted, so as not to get into
          // the GPU queue before it.
          if (!s.preparing) {
            SchedulerBinding.instance.addPostFrameCallback((_) {
              if (_disposed || !identical(_liveGroup, g)) return;
              s.prepare(stroke).whenComplete(() {
                // Prepared. Frames come from new points, so with a resting pointer the trace would
                // stay and the release would take the "keep the trace" path. Compute the stroke so
                // far once more: this gives the real result, or prepares the next block when the
                // stroke has left this one. Not after an error, which waits for the next point.
                if (_disposed || !identical(_liveGroup, g) || _strokeIntent == null || _strokeReal) return;
                // Limited: a session should never report "not ready" after preparing, but if it
                // does, frames must not spin.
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
        // The block is ready, but the latest point is already outside: update to the stroke it was
        // prepared for, then wait for the next block. Otherwise a fast stroke might get no further
        // result before release.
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
          // The trace has moved on during this frame: keep it until the result catches up, so that
          // no points disappear.
          final tail = _strokeReal && identical(slot, _tailSlot) && onScreen > to.points.length;
          slot.waiting = tail ? to : null;
        }
        if (o == null) continue;
        if (!slot.isMask) {
          debugLiveFrames++;
          // A result that arrives in the microtasks after the start of the frame and before its
          // build is still in time.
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
      // Tiles left from before zooming out ([_evictLater]) must not cover the whole image of the
      // session: release them in this update.
      final evict = !_fineNow() && shown.any((e) => e.onBase) && (state.tiles.isNotEmpty || _maskTiles.isNotEmpty);
      if (!pending && anyShown) {
        // A real result: the trace of the whole stroke is no longer shown.
        if (!_strokeReal) _selEvent('real');
        _strokeReal = true;
        _tracePending = false;
      }
      var tailChanged = false;
      if (_strokeReal) {
        // In the update that shows the result, remove the trace it covers and keep only what was
        // added since ([_tailSlot]).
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
    } catch (e, st) {
      // The live picture failed: drop the session and trace the rest, in the same update, so that
      // something is always on screen. The release renders as usual. Do not open another session,
      // which would probably fail too.
      debugPrint('[ViewportRender] live frame failed: ${describeError(e, st)}');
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
      // The skipped mask hint lacks the latest points and no new ones come (pointer resting):
      // update with the same stroke in the next frame. The result session has no change then and
      // gives nothing.
      if (_maskOwed && _liveStroke == null && identical(_liveGroup, g)) _liveStroke = stroke;
      if (!_disposed && _strokeIntent != null && _liveStroke != null) _queueLiveFrame();
    }
  }

  /// Whether the next [_liveFrame] skips the mask session: only while the result session delivers
  /// real results. It updates in every frame when the effect is neutral, where the hint is the only
  /// feedback, and while the result session waits for a block.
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

  /// Marks [slot] as waiting when it has a real result but the block needed for [stroke] is missing
  /// (`LiveSession.readyForNext`).
  void _waitIfOutside(_LiveGroup g, _LiveSlot slot, Stroke stroke) {
    final s = slot.ready;
    if (s == null || !s.realShown || slot.waiting != null || s.readyForNext(stroke)) return;
    _waitForBlock(g, slot, stroke);
  }

  /// Marks [slot] as waiting: the result stays on screen while its block is prepared in the
  /// background, starting after the frame with this trace has been submitted, for the latest stroke
  /// at that time.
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
        // A resting pointer brings no next frame, so start one. Also after an error: that `update`
        // prepares the block itself and throws again if it still fails.
        if (_idleReplays++ < _kMaxIdleReplays) _replayLive();
      });
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  /// Puts the images of a session on screen and takes ownership of them.
  void _showLive(_LiveSlot slot, LiveOverlay o, {bool notify = true}) {
    if (slot.isMask) {
      _liveMaskLocal = slot.maskLocal;
      // When a new session has another kind of target (tiles or whole image, after the viewport
      // changed), release the images of the old kind.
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

  /// Releases the base kept after release, once normal rendering has replaced it or it is no longer
  /// valid. [notify] updates the state now.
  void _dropKeptBase({bool notify = true}) {
    final k = _keptBase;
    if (k == null) return;
    _keptBase = null;
    _disposeLater(k.image);
    if (notify) _set();
  }

  /// Removes the live picture of a stroke, but not what is kept after release. [notify] updates the
  /// state now.
  ///
  /// During a promotion the images on screen are the last frame of the stroke being promoted, since
  /// the next one has no session yet and shows only a trace. Only the promotion replaces or removes
  /// them ([_adoptPromotion]) and passes [promoted]. Other callers then remove only the trace:
  /// neither the commit nor the next stroke may take the picture back to before the stroke. [force]
  /// removes everything when the photo changes.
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

  /// Drops the prepared or active sessions. [keepDisplay] leaves their picture on screen for new
  /// ones that follow at once.
  void _dropLiveGroup({bool keepDisplay = false}) {
    final g = _liveGroup;
    if (g != null) {
      _liveGroup = null;
      g.close();
    }
    if (!keepDisplay) _clearLiveDisplay();
  }

  /// Puts the promoted images on screen after release. They have the same pixels as the last live
  /// frame. Old images are released a frame later, and the state updates once.
  ///
  /// A session without promoted images ([LivePromotion.promoted] is false because the request no
  /// longer matches, or null after an error or without a session) keeps its last frame on screen
  /// until normal rendering replaces it, or the stroke would disappear for a while. The base goes
  /// to [_keptBase], tiles to `state.tiles` and the mask hint to its own images, all without
  /// content keys, so the next stroke does not build on them and the committed document replaces
  /// them.
  ///
  /// [keepLast] is false after a rasterization failure: such a last frame is removed.
  void _adoptPromotion(_LiveGroup g, NodeId stroke, LivePromotion? effect, LivePromotion? mask, {bool keepLast = true}) {
    // The promoted images replace the trace of a lagging stroke in this update. Without them the
    // picture lacks the end of the stroke: keep the whole trace until the document on screen
    // contains it.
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
          // Drop tiles no longer on screen, as for promoted ones below.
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
      // The mask session has no promoted images: show its last frame without a key until normal
      // rendering replaces it.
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
          // Keep the base until normal rendering, which hits the cache, replaces it.
          _dropKeptBase(notify: false);
          _keptBase = (image: f.image, key: f.key, stroke: stroke);
        }
      } else {
        // Tiles move in with their keys, so the batch of the committed document leaves them alone.
        // Skip those no longer on screen; they are in the cache.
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
    // Promoted mask hint: tiles move in with their keys like result tiles. The whole image is
    // checked as usual and hits the cache.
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
      // Some tiles are not current: not sharp until the batch of the committed document replaces
      // them.
      _contentStale = true;
      _set(tiles: tiles, complete: false);
    } else {
      _set(tiles: tiles);
    }
  }

  /// Prepares the sessions when idle (see above). Not before the picture has settled (tiles
  /// missing, base of another document, dragging); called again when it has.
  void _armLive() {
    if (_disposed || _strokeIntent != null || _promoting != null) return;
    final intent = _armIntent;
    // The brush tool was put away: no longer hold the checkpoints.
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

  /// The result session of [g] matches [spec]: keeps everything when the mask session matches too,
  /// otherwise replaces only that ([_replaceMaskSlot]).
  ///
  /// The placement stays that of the open session, but the mask target becomes that of [intent], or
  /// a session reopened during the stroke would lack the mask hint. Disposes [spec] or passes it
  /// on.
  ///
  /// A session that is kept holds its checkpoints again, which any viewport change releases
  /// ([_liveViewChanged]). One still opening does so itself.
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

  /// Replaces only the mask session of [g] when its tiles are complete or its whole image changed.
  /// Opening a session takes tens of milliseconds on the UI thread, so the matching result session
  /// stays.
  ///
  /// Closes the old one and releases the checkpoints it holds.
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

  /// Shows the mask hint as whole image when the mask session of the stroke uses it while zoomed in
  /// ([_enterMaskWhole]). While that is not decided yet (keys being compared), [_beginLiveSlot]
  /// calls this later.
  void _maskWholeIfWholeSlot(_LiveGroup? g) {
    final s = g?.mask;
    if (s == null || !s.onBase || _strokeIntent == null || !identical(_liveGroup, g) || !_fineNow()) return;
    _enterMaskWhole(keepTiles: true);
  }

  /// At pointer down: uses the prepared sessions when they match, otherwise opens new ones without
  /// queueing.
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

  /// Document, viewport or source changed. While idle, prepares again. While painting, opens new
  /// sessions with the same placement and catches up with the whole stroke.
  void _restartLive() {
    if (_disposed) return;
    final intent = _strokeIntent;
    final had = _liveGroup, hadMask = had?.mask;
    // The last stroke is still being promoted: the sessions of this one open afterwards
    // ([liveStart]) with the latest state.
    final reopen = intent != null && _promoting == null;
    if (reopen) _ensureLiveGroup(intent, keepDisplay: true);
    // Sessions were reopened: a trace may be shown again until they are ready. When both are still
    // the same after a small pan, the result on screen stays valid.
    if (!reopen || had == null || !identical(_liveGroup, had) || !identical(had.mask, hadMask)) {
      _strokeReal = false;
      _liveDecided = false;
      _traceFirst = true;
    }
    if (intent == null) _armLive();
    if (reopen) _replayLive();
  }

  /// The viewport changed: prepares or reopens after it has settled ([kViewSettle]), not on every
  /// step of the gesture. Until then the old sessions continue, and newly visible tiles lack the
  /// stroke.
  void _liveViewChanged() {
    if (_armIntent == null && _strokeIntent == null) return;
    // The held checkpoints belong to the old targets: release them, so that they are evicted
    // normally. After settling, those of the current targets are held again ([_keepOrReplaceMask]).
    _releaseCheckpoints();
    _liveRetarget.run(kViewSettle, _restartLive);
  }

  EditDocument? _unsupportedDoc;
  Object? _unsupportedKey;
  bool _unsupported = false;

  /// Whether a live session is impossible for this stroke (`DocRenderExecutor.liveUnsupported`: a
  /// brush component with edge-aware refinement). It then shows only a trace until release. Asked
  /// once per document and placement.
  bool _liveUnsupported(EditDocument doc, LiveBrushIntent intent) {
    final key = intent.placement.key;
    if (identical(doc, _unsupportedDoc) && key == _unsupportedKey) return _unsupported;
    _unsupportedDoc = doc;
    _unsupportedKey = key;
    return _unsupported = DocRenderExecutor.liveUnsupported(doc, intent.placement.apply) != null;
  }

  /// The tiles in the key of a session: each with its content key, in row order. [ids] is sorted by
  /// distance from the center, which changes with every pan although the same tiles are visible.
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

  /// What is needed to open sessions now: document, source, level and targets, with a clone of each
  /// image that [_LiveSlotSpec.dispose] releases. Null when impossible.
  ///
  /// With [settledOnly] also null while the picture has not settled: dragging a slider, tiles
  /// missing or stale, or a base of another document.
  _LiveSpec? _liveSpec(LiveBrushIntent intent, {required bool settledOnly}) {
    final doc = ref.read(debouncedDocumentProvider);
    final shaders = ref.read(shaderRegistryProvider).value;
    // A trace-only stroke (spot heal) opens no session.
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
    // Whether the source has full-size pixels. They are attached to the same image without changing
    // its identity, but checkpoints and patches depend on them: once they arrive, a new session is
    // needed, or the promotion fails (`LiveSession.commit`).
    bool hasPixels(ui.Image src) => CanonicalSource(src, doc.source).pixels != null;
    _LiveSlotSpec effect;
    final t = _fineNow() ? _target(coarse: false) : null;
    final m = intent.mask;
    // Do not wait for mask hint tiles: whether the mask session uses tiles is decided below, and
    // the whole image does not need them.
    if (t != null) {
      final current = state.complete && identical(_tilesDoc, doc) && !_contentStale && _coarseLod == null;
      if (settledOnly && !current) {
        _specMiss = 'tiles';
        return null;
      }
      final targets = <_LiveTargetSpec>[];
      // Skip images without a key: it is unknown which document they show.
      int? keyOf(TileId id) => state.tiles[id] == null ? null : _keys[id];
      for (final id in t.visible) {
        final k = keyOf(id);
        targets.add(_LiveTargetSpec(t.layer.rectOf(id), id, k == null ? null : state.tiles[id]!.clone(), k));
      }
      // Content keys, not image handles: a prepared session stays valid when another image with the
      // same content takes over (after a promotion or from the cache).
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
        // The promoted base of the last stroke, not yet replaced by normal rendering. Not one
        // without a key, which is only a last frame.
        img = kept.image;
        k = kept.key;
      } else if (base != null && _baseKey != null && fits(base)) {
        img = base;
        k = _baseKey;
        // Wait for the base of the current document, or the session would have to draw everything
        // in its first frame and be prepared again when the base arrives.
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
    // The mask session targets what the viewport shows as mask hint. Images come with their content
    // keys, so that the session does not build on another document. Tiles, when all visible ones
    // are there with keys of this local adjustment and the hint is not in whole-image mode
    // ([_maskWhole]). [_beginLiveSlot] then compares the keys with this document and falls back to
    // the whole image ([_LiveSlotSpec.wholeAlt]) when one differs. Otherwise the whole image
    // ([maskBaseLodFor]), because rendering missing mask tiles would delay the first frame.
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
    // In the preview lane, after visible batches, without waiting any more once the pointer is down
    // ([_LiveGroup.hurry]).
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
        // Opened while painting: opening blocks the UI thread for tens of milliseconds or more, so
        // let the frame with the first trace go first. Wait at most [_kTraceFrameWait], in case no
        // frames come (tests, background).
        await Future.any([SchedulerBinding.instance.endOfFrame, Future<void>.delayed(_kTraceFrameWait)]);
        if (gone()) return null;
      }
      // Mask hint tiles: compare their keys with this document first, without rendering. When one
      // differs (stale after a drag or undo), open on the whole image, because the session would
      // otherwise render that whole tile in its first frame.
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
      // Decided for the whole image while painting: switch the hint on screen to it.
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
      // Hold the checkpoints of all targets in the cache for sessions reopened later, and prepare
      // missing ones when idle.
      _holdCheckpoints(slot, session);
      scheduleMicrotask(_armCheckpoints);
      return session;
    } on DocRenderCancelled {
      return null;
    } catch (e, st) {
      // Not possible, for example because the local adjustment has no mask to show yet: no live
      // picture, normal rendering after release.
      debugPrint('[ViewportRender] live session not prepared: ${describeError(e, st)}');
      return null;
    } finally {
      s.dispose();
      slot.pause = null;
      ticket.end();
      _liveWork--;
    }
  }

  // ---- Session checkpoints ----
  //
  // Checkpoints are the images after `warp` and the output coverage of the other components, for
  // each target. The first frame of a stroke needs them all (`LiveSession.readyToStart`), and a
  // session only looks in the cache.
  // - Missing ones are prepared when idle ([_armCheckpoints]): they may have been evicted, and
  //   prefetched tiles have only final results. After the selected coverage, in the preview lane.
  //   Pointer down does not cancel this but stops the yielding, since that stroke needs them.
  // - Prepared ones are held in the cache ([_holdCheckpoints], `TileCache.holdEntries`), because
  //   sessions are reopened after every stroke and pan. Released when the viewport moves, the brush
  //   tool is put away or the photo changes.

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

  /// For tests: number of checkpoint preparations started before pointer down.
  @visibleForTesting
  int debugCheckpointJobs = 0;

  /// Prepares checkpoints and underlays (`LiveSession.prepareUnderlays`) that the open sessions
  /// lack, when idle (see above).
  ///
  /// Safe to call repeatedly: does nothing while painting, promoting, opening, preparing the
  /// selected coverage or already running. All of these call it again when they end.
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
        // Queue first: after a visible batch, let its frame go. Not once the pointer is down.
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
          // Underlays are rendered last, so that they do not delay readiness. Stops at pointer
          // down.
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
        // Pointer down meanwhile: the stroke waits for this with a trace on screen. Without new
        // points, start a frame to show the real result.
        if (!_disposed && identical(_liveGroup, g) && _strokeIntent != null && !_strokeReal) _replayLive();
        // The mask session was replaced meanwhile ([_replaceMaskSlot]) and could not be prepared
        // while this was busy: run again.
        if (!_disposed && identical(_liveGroup, g) && !g.cancelled && !identical(g.mask, mask0)) {
          scheduleMicrotask(_armCheckpoints);
        }
      }
    }();
  }

  // ---- Prefetch ----

  /// Schedules a prefetch for idle time (no interaction or visible rendering). A change of
  /// viewport, document or source invalidates it.
  void _armPrefetch() {
    if (!debugPrefetch || _disposed) return;
    final gen = ++_prefetchGen;
    _prefetchArmed = gen;
    debugPrefetchArms++;
    _prefetchBusy++;
    () async {
      try {
        // Wait at least this long from now. The scheduler only knows interaction and render tasks:
        // after panning back over cached tiles it is idle all the time, and the prefetch would
        // start before the frame that shows them.
        await Future<void>.delayed(RenderScheduler.kIdleBeforePrefetch);
        // Stop waiting when invalidated. A base covered by tiles is often rendered at this time, in
        // the same lane and not counted as busy: let it finish.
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

  /// Prepares the brush coverage of the selected local adjustment for the area on screen: the
  /// region read by the visible tiles, or the whole layer at fit.
  ///
  /// Runs in the preview lane and is not cancelled by painting, only by a change of viewport,
  /// document or selection. Only a lookup when it is in the cache.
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
    // Not while painting or promoting; called again after the promotion.
    if (_strokeIntent != null || _promoting != null) return;
    // Use the idle level, not the coarser one of a drag: the next stroke needs the coverage there,
    // and a coarser one would be pinned in the cache for nothing.
    final t = _target(coarse: false);
    final lod = t?.lod ?? baseLodFor(doc, dragging: false);
    // Zoomed in, only the visible area: a ring around it would make each preparation almost three
    // times as large. When the stroke leaves it, a block is prepared around the brush tip while the
    // trace is on screen.
    final tiles = (t?.visible ?? DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod).tiles).toList();
    // The brush points at this local adjustment: hold the coverage in the cache
    // ([TileCache.holdCoverage]).
    final hold = _armIntent?.placement.local == selected;
    final cache = ref.read(renderCacheProvider);
    if (!hold) cache.releaseCoverageHold();
    // The mask session reads coverage at the level of the result session when zoomed in, but at
    // that of the whole mask hint at fit: prepare that too when the brush shows a mask hint.
    final m = _armIntent?.mask;
    final maskLod = m != null && m.local == selected && hold && t == null ? maskBaseLodFor(doc) : null;
    if (maskLod == null) cache.releaseCoverageHold(_kMaskHold);
    // The same area is already being prepared: do not restart. When document, hold or mask level
    // differ, let it finish and update afterwards ([_selRerun]).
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
    // For performance scripts: when it resumes after waiting at a checkpoint.
    Future<void>? pause() {
      final w = ticket.pause();
      return w?.then((_) => _selEvent('resume'));
    }

    () async {
      try {
        // Queue first: after a visible batch, let its frame go.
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
        // The whole mask hint is being rendered and reads the same coverage: wait for it instead of
        // rendering it twice.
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
        // Invalidated meanwhile.
        debugSelCancels++;
        _selEvent('cancel');
      } catch (e, st) {
        debugPrint('[ViewportRender] coverage prewarm failed: ${describeError(e, st)}');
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
        // Coverage done: prepare the checkpoints the sessions still lack.
        if (!_disposed && _selBusy == 0) _armCheckpoints();
      }
    }();
  }

  /// Slots for [holdCoverage]: result and mask hint of the viewport.
  static const _kViewHold = #viewportCoverageHold;
  static const _kMaskHold = #maskCoverageHold;


  /// Prefetches in the lowest lane (see the class). Ends at a checkpoint when [gen] is outdated, an
  /// interaction starts or visible rendering is waiting.
  Future<void> _prefetch(int gen) async {
    final shaders = ref.read(shaderRegistryProvider).value;
    if (shaders == null || _rendering || _baseRendering) return;
    final ticket = _scheduler.begin(RenderLane.prefetch);
    bool stop() => _disposed || gen != _prefetchGen || ticket.cancelled || _rendering || _pending;
    var stored = 0;
    debugRingSkipped = false;
    // Prefetched results must not push the tiles on screen out of the cache, which are only marked
    // as used when a batch is rendered: mark them before starting and after each step.
    final cache = ref.read(renderCacheProvider);
    void keepShown() {
      for (final k in _keys.values) {
        cache.touch(CacheKind.finalTile, k);
      }
      // Mask hint tiles on screen count too.
      for (final k in _maskKeys.values) {
        cache.touch(CacheKind.mask, k);
      }
      // So does what was just prepared for the coarser level: after marking the others, it would be
      // the oldest and leave first.
      for (final k in _coarseWarm) {
        cache.touch(k.$1, k.$2);
      }
    }

    try {
      // Queue first: when a visible batch or the base has just ended, let its frame go before the
      // preparation starts.
      await ticket.turn();
      if (stop()) return;
      final ex = _executorFor(shaders);
      final t = _target();
      // At fit nothing is outside the viewport.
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
      // Source regions within one viewport size around the viewport, so that panning need not
      // upload them.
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
      // Intermediate results of the visible area at the coarser level for dragging, with the
      // request of a drag, so that the keys match.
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
          // When viewport or document changed meanwhile, these keys belong to the old viewport: do
          // not write them back after [_onViewChanged] has cleared them.
          if (gen == _prefetchGen) _coarseWarm = warm.keys;
          debugCoarsePrewarm = (tiles: warm.rendered, ms: sw.elapsedMilliseconds);
          keepShown();
          if (stop()) return;
        }
      }
      // The ring of tiles around the viewport, one side per batch, so that each shares one
      // canonical region and coverage. The side ahead of the pan comes first and has one more row.
      // After each side the time per tile is measured. When it is too expensive, stop, and later
      // try one side again. A side that is all in the cache measures nothing, so go on with the
      // next.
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
          // See [ringEstimateAfter] for how interrupted and almost cached sides count.
          if (_noteRingCost(stats, strip.length, interrupted: !finished) && closed) probed = true;
        }
        keepShown();
      }
    } on DocRenderCancelled {
      // Yielded: finished parts stay in the cache.
    } catch (e, st) {
      debugPrint('[ViewportRender] prefetch failed: ${describeError(e, st)}');
    } finally {
      ticket.end();
      debugPrefetched = stored;
    }
  }
}

/// Tiles to prefetch: a ring around [visible] in batches per side (top, bottom, left, right;
/// corners belong to top and bottom).
///
/// The side in the direction [panDir] (output space, zero when not panning) comes first and has one
/// more row. Empty for a layer with a single tile or without visible tiles.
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
  // One more row on the sides with a clear component of the direction.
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

/// Trace of a stroke: a polyline in display coordinates (those of the preview content), drawn by
/// `LiveTraceLayer`.
///
/// [points] is a view of the sampler that no longer changes, [width] the brush diameter in display
/// coordinates.
@immutable
class LiveTrace {
  final List<ui.Offset> points;
  final double width;

  /// Width factor for each of [points] when pressure controls the size: diameter at point i =
  /// [width] × factor. Null for a constant width.
  final List<double>? scale;

  /// Whether it erases, which is drawn differently.
  final bool erase;

  /// Color including opacity, null for that of the mask hint (`kTraceColor`).
  final ui.Color? color;

  /// First point to draw. The part before it is in the real result on screen
  /// (`LiveBrushIntent.lags`).
  final int from;

  const LiveTrace(this.points, this.width, {this.erase = false, this.color, this.from = 0, this.scale});

  /// The same trace from point [from] on.
  LiveTrace startingAt(int from) => LiveTrace(points, width, erase: erase, color: color, from: from, scale: scale);

  static final _scaleLut = Expando<Float64List>('traceScale');

  /// Width factors of a stroke whose size is controlled by pressure, from its mapping and the
  /// pressure of its points (a view, no copy). Null for others.
  static List<double>? scaleOf(Stroke stroke) {
    final map = stroke.pressure;
    if (!map.size) return null;
    final lut = _scaleLut[map] ??= Float64List.fromList([for (var p = 0; p < 256; p++) map.sizeScale(p / 255)]);
    return _PressureScale(lut, stroke.points.pressure);
  }
}

/// Read-only list of factors: the pressure (0–255) of each point looked up in a table of 256.
final class _PressureScale extends ListBase<double> {
  _PressureScale(this._lut, this._pressure);
  final Float64List _lut;
  final Uint8List _pressure;

  @override
  int get length => _pressure.length;

  @override
  set length(int _) => throw UnsupportedError('read-only');

  @override
  double operator [](int i) => _lut[_pressure[i]];

  @override
  void operator []=(int i, double v) => throw UnsupportedError('read-only');
}

/// Trace of a stroke released without a real result ([ViewportRenderNotifier._keptTraces]).
class _KeptTrace {
  final LiveTrace trace;
  final NodeId stroke;

  /// The throttled document before the commit. A later one without the stroke means it was undone
  /// or the commit failed.
  final EditDocument? before;
  bool seen = false;
  _KeptTrace(this.trace, this.stroke, this.before);
}

/// Longest wait for the frame with the first trace before opening a session while painting
/// ([ViewportRenderNotifier._beginLiveSlot]).
const _kTraceFrameWait = Duration(milliseconds: 50);

/// Delay before checking whether the document contains the stroke of a kept trace
/// ([ViewportRenderNotifier.liveCommit]).
const _kKeptTraceCheck = Duration(seconds: 1);
