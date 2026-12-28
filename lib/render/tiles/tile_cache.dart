import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../utils/mobile.dart';
import '../../utils/monotonic.dart';
import '../../utils/system_memory.dart';
import 'tile_id.dart';

/// Kinds of cache entries. Keys are content keys (`tile_key.dart`): equal keys within a kind mean
/// equal pixels.
enum CacheKind {
  /// Final result of a tile or the whole output layer at a tap.
  finalTile,

  /// After `GeometryWarp`: the canonical layer (source, denoise, retouch) sampled on a rectangle of
  /// the output layer.
  warped,

  /// Images for masks on a rectangle of the output layer: the output-space coverage of a textured
  /// component (brush, raster; `TileKeyer.covOKey`) or the result of a mask view
  /// (`TileKeyer.maskKey`). The mask of an effect is not an image.
  mask,

  /// The whole canonical layer after denoise and retouch, from whole-layer renders.
  retouched,

  /// Stroke patch of a retouch layer (`RetouchUnit.key`).
  patch,

  /// Heal membrane (`RetouchUnit.membraneKey`), one image each for color and weight.
  membrane,

  /// Coverage of a brush component on a region of the canonical layer (stored by region, see
  /// [TileCache.findCoverage]).
  coverage,

  /// Canonical level of the source, reduced from the given source.
  sourceLevel,

  /// Denoised base on a region of the canonical layer (stored by region, see
  /// [TileCache.findRegion]).
  denoised,

  /// Snapshot picture for history restore, its sub-document up to the local adjustments, on a
  /// region of the output layer (stored by region, see [TileCache.findRegion]).
  snapshot,
}

/// Eviction order: lower values go first.
enum CachePriority {
  /// Results during a slider drag, outdated by the next step and never an undo state.
  transient,

  /// Large entries that are cheap to lose:
  /// - Coverage of brush components that are not being painted. Once the mask exists it only serves
  ///   to continue painting later.
  /// - Source regions other than the recently used ones ([TileCache.sourceRegionShare]), which are
  ///   cheap to upload again.
  /// - Intermediates of snapshot sub-graphs for history restore (source regions, denoised blocks,
  ///   patches, membranes, `warp` results). Not all are cheap, but they are not needed while the
  ///   snapshot picture is cached.
  bulk,

  /// Prefetched entries that nobody has seen yet: the next finer source level
  /// (`DocRenderExecutor.prewarmFinerLevel`) and tiles around the viewport
  /// (`DocRenderRequest.prefetch`). They and their sources become [normal] when a normal render
  /// uses them ([TileCache.get]) or they are shown ([TileCache.touch] with `keep`).
  prefetch,

  normal,

  /// Coverage of the brush component being painted ([TileCache.putCoverage]), limited by
  /// [TileCache.coveragePinShare]. The next stroke needs it although mask hits never mark it as
  /// recently used.
  pinned,
}

/// Returns the available memory, for the hard limit on Android. Tests replace it.
typedef AvailableMemory = int? Function();

/// A cached region of brush coverage: the pixel rectangle [rect] of the canonical layer with
/// [strokes], those that touch it, in document order. [lineage] identifies the brush component,
/// only for tidying up old versions and contained regions; it is not part of the content key.
final class CoverageRegion {
  final int key;
  final int frameKey;
  final int lineage;
  final TileRect rect;
  final List<Stroke> strokes;

  /// With a color gate: key of what the region also depends on (the tolerance and the canonical
  /// content there). Otherwise 0.
  final int gate;

  /// With a color gate: keys of the reference colors of [strokes]. Otherwise null.
  final List<int>? refs;

  /// Whether this region lies below a stroke that is being dragged and holds only the strokes
  /// before it. The last one used is kept when a region that contains it is stored.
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

/// Render cache with a byte budget, one per source, shared by the executors of all purposes
/// (preview, tiles, histogram, mask view, thumbnails, color picker).
///
/// Content addressed: `TileKeyer` derives 64-bit keys from document content, source identity, LOD
/// and rectangle, and equal keys mean bit-identical results. Undo, reverted edits and panning back
/// therefore hit without any invalidation. Outdated entries are no longer requested and get
/// evicted.
///
/// Ownership: the cache owns the images given to [put], and [get] returns a clone for the caller to
/// dispose. Eviction disposes only the handle of the cache, so a render pins entries by taking them
/// at its start. Images must be detached first (`detachImage`).
///
/// Budget: nominal bytes (8-bit RGBA), by platform and device memory ([mobileBudgetFor]). Phones and
/// tablets have two hard limits on available memory: below [stopBelowBytes] the cache no longer
/// grows, below [clearBelowBytes] it is cleared.
///
/// Eviction order: first by [CachePriority]. Within a priority, intermediates of tiles (`warp`
/// results, masks) outside the viewport ([setFocus]) go first, the farthest first. All others
/// (final tiles, entries in the viewport, entries without a position) go by last use, then by
/// distance. This gives up intermediates before the final tiles of the place just left, so panning
/// back still hits.
///
/// Sources ([link]): a hit also marks the entries it was computed from as used, recursively: a
/// final result its `warp` result and masks, a `warp` result its canonical entries. Without this,
/// tiles that keep hitting would let the entries behind them expire, which the next edit needs.
///
/// Brush coverage ([putCoverage]) is not a source of masks, because it is needed only when the
/// strokes change. The component being painted is evicted last ([CachePriority.pinned], up to 1 /
/// [coveragePinShare] of the budget), others first ([CachePriority.bulk]). Evicting all coverage
/// first would redraw every stroke from scratch once the cache is full; treating it as normal would
/// crowd out tiles and masks.
final class TileCache {
  static int get defaultBudgetBytes =>
      debugDefaultBudgetBytes ??
      switch (defaultTargetPlatform) {
        TargetPlatform.android || TargetPlatform.iOS => _mobileBudget,
        _ => 768 << 20,
      };

  /// Budgets for phones and tablets by device, chosen by [mobileBudgetFor]. On Android, offscreen
  /// images take twice their nominal size. The hard limits on available memory
  /// ([androidStopBelowBytes], [androidClearBelowBytes], [iosStopBelowBytes], [iosClearBelowBytes])
  /// are the same for all devices of a system.
  /// - Below a nominal 8 GB of memory: 192 MB.
  /// - From 8 GB: 384 MB.
  /// - From 12 GB with a screen of at least [mobileWideScreenPixels]: 768 MB. On such a screen the
  ///   base at fit is one level finer, reads canonical L0 for documents that resample, and shows
  ///   more tiles, so entries for the whole layer would not fit in 384 MB.
  static const int mobileBudgetBytes = 192 << 20;
  static const int mobileLargeBudgetBytes = 384 << 20;
  static const int mobileWideBudgetBytes = 768 << 20;

  /// Threshold for a nominal 8 GB or more. `MemTotal` reports less than the nominal size (7.2–7.7
  /// GB for 8 GB, 5.4–5.7 GB for 6 GB), so the line is at 7 GB.
  static const int mobileLargeMemoryBytes = 7 << 30;

  /// Threshold for a nominal 12 GB or more, which devices report as 10.9–11.3 GiB: 10.5 GiB.
  static const int mobileWideMemoryBytes = 21 << 29;

  /// Smallest physical pixel count of a large screen. Tablets have about 5 MP, phones about 3 MP.
  static const int mobileWideScreenPixels = 4000000;

  /// Returns the budget of a phone or tablet with [totalBytes] of memory (null when unreadable) and
  /// [screenPixels] physical pixels (null when unknown, which counts as small).
  static int mobileBudgetFor(int? totalBytes, {int? screenPixels}) {
    if (totalBytes == null || totalBytes < mobileLargeMemoryBytes) return mobileBudgetBytes;
    final wide =
        totalBytes >= mobileWideMemoryBytes && screenPixels != null && screenPixels >= mobileWideScreenPixels;
    return wide ? mobileWideBudgetBytes : mobileLargeBudgetBytes;
  }

  /// Returns the physical pixel count of the largest display, or null when the engine has not
  /// reported any.
  ///
  /// Uses the display and not the window, because a window in split screen can become full screen
  /// at any time. A foldable reports the display in use at that moment.
  static int? screenPixels() {
    var best = 0;
    for (final d in ui.PlatformDispatcher.instance.displays) {
      final n = (d.size.width * d.size.height).round();
      if (n > best) best = n;
    }
    return best > 0 ? best : null;
  }

  /// Reads the device memory only on a real phone or tablet. In flutter_test `defaultTargetPlatform`
  /// is also android and uses the smallest budget.
  static final int? _mobileTotal = isMobile ? SystemMemory.totalBytes() : null;
  static int? _mobileBudgetMemo;

  /// Budget of this device, determined **when the cache is created**, at the first render, when the
  /// display is known. If it is not known yet, assumes a small screen without memoizing it.
  static int get _mobileBudget {
    if (!isMobile) return mobileBudgetBytes;
    final memo = _mobileBudgetMemo;
    if (memo != null) return memo;
    final screen = screenPixels();
    final budget = mobileBudgetFor(_mobileTotal, screenPixels: screen);
    if (screen != null) _mobileBudgetMemo = budget;
    return budget;
  }

  /// For tests and measurements: replaces the default budget of caches created afterwards. Null
  /// follows the platform.
  @visibleForTesting
  static int? debugDefaultBudgetBytes;

  /// Available memory below which the cache stops growing, or is cleared. Not set on a computer.
  ///
  /// On Android it is the memory of the whole system, on iOS what the app itself may still take
  /// ([SystemMemory.availableBytes]). Both leave room to decode a large RAW file.
  static const int androidStopBelowBytes = 2000 << 20;
  static const int androidClearBelowBytes = 1500 << 20;
  static const int iosStopBelowBytes = 1000 << 20;
  static const int iosClearBelowBytes = 700 << 20;

  final int budgetBytes;
  final int? stopBelowBytes;
  final int? clearBelowBytes;
  final AvailableMemory _available;

  /// Divisor of the budget that gives the size up to which the cache may always grow while
  /// available memory is between [clearBelowBytes] and [stopBelowBytes]. Beyond it, each new entry
  /// must first free its own size.
  ///
  /// Without this floor the limit would be the current size, and because every photo change clears
  /// the cache, an empty cache would refuse all entries.
  static const int stopFloorShare = 4;

  /// Largest size of an entry as a fraction of the budget. A larger one would push out everything
  /// else.
  static const double maxEntryFraction = 0.25;

  /// Interval for reading the available memory, which takes about 0.1 ms.
  static const Duration memoryCheckInterval = Duration(milliseconds: 250);

  TileCache({
    int? budgetBytes,
    int? stopBelowBytes,
    int? clearBelowBytes,
    AvailableMemory? availableMemory,
  }) : budgetBytes = budgetBytes ?? defaultBudgetBytes,
       stopBelowBytes =
           stopBelowBytes ?? (Platform.isAndroid ? androidStopBelowBytes : Platform.isIOS ? iosStopBelowBytes : null),
       clearBelowBytes =
           clearBelowBytes ?? (Platform.isAndroid ? androidClearBelowBytes : Platform.isIOS ? iosClearBelowBytes : null),
       _available = availableMemory ?? SystemMemory.availableBytes;

  final _map = <(CacheKind, int), _Entry>{};
  int _bytes = 0;
  int _clock = 0;
  ui.Rect? _focus;

  /// Extra data of coverage and region entries by key, for lookups by region.
  final _coverage = <int, CoverageRegion>{};
  final _regions = <int, _RegionMeta>{};

  int get bytes => _bytes;
  int get length => _map.length;

  // ---- Statistics for tests and the performance script ----

  final hits = <CacheKind, int>{};
  final misses = <CacheKind, int>{};
  final puts = <CacheKind, int>{};
  int evictions = 0;

  /// How often the hard memory limits refused a [put] or cleared the cache.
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

  /// Sets the viewport in output L0 pixels, so that distant tiles are evicted first. Null means
  /// unknown, which leaves only last use.
  void setFocus(ui.Rect? outputL0) => _focus = outputL0;

  bool contains(CacheKind kind, int key) => _map.containsKey((kind, key));

  /// Whether an image of [width]×[height] can be stored at all ([maxEntryFraction]). Ask before
  /// computing what [put] would refuse.
  bool canHold(int width, int height) => width * height * 4 <= budgetBytes * maxEntryFraction;

  /// Returns a clone on a hit, which the caller disposes, and marks the entry as used.
  ///
  /// Pass [keep] when the render is not transient ([CachePriority.normal]). It raises a hit entry
  /// and its sources from [CachePriority.transient]. Drafts and drag steps store everything as
  /// transient, including results that do not depend on the slider (retouched layer, `warp`
  /// results, masks), and the normal render afterwards needs exactly those.
  ///
  /// [guest] is for work that prepares ahead (`DocRenderExecutor.prewarmIntermediates`): marks the
  /// entry as used without changing any priority, because nobody has seen it yet.
  ui.Image? get(CacheKind kind, int key, {CachePriority? keep, bool guest = false}) {
    final e = _map[(kind, key)];
    if (e == null) {
      misses[kind] = missesOf(kind) + 1;
      return null;
    }
    _touch(e, ++_clock, guest ? null : keep);
    // A prefetched entry was used, so evict it like a normal one from now on. Use by another
    // prefetch or by preparation does not count.
    if (!guest && e.priority == CachePriority.prefetch && keep != CachePriority.prefetch) {
      e.priority = CachePriority.normal;
    }
    hits[kind] = hitsOf(kind) + 1;
    return e.image.clone();
  }

  /// Returns the current priority of an entry, or null when it is not cached. For tests.
  @visibleForTesting
  CachePriority? priorityOf(CacheKind kind, int key) => _map[(kind, key)]?.priority;

  /// For tests: the cached images with their kinds. These are handles of the cache; do not dispose
  /// them.
  @visibleForTesting
  List<(CacheKind, ui.Image)> get debugImages => [for (final e in _map.values) (e.kind, e.image)];

  /// For tests and measurements: all entries with kind, key, priority, position in output L0, last
  /// use and bytes. Entries stored by region also have their [region] in the layer and
  /// [forSnapshot], which marks those stored by a snapshot sub-graph and not yet used by the
  /// current document (see [putRegion]).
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

  /// Returns the current priorities of all entries of [kind]. For tests.
  @visibleForTesting
  List<CachePriority> prioritiesOf(CacheKind kind) => [
    for (final e in _map.values)
      if (e.kind == kind) e.priority,
  ];

  /// For tests and measurements: returns size, bytes and priority of all entries of [kind], and
  /// whether they are stored by region ([putRegion]).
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

  /// Marks an entry and its sources as used without returning the image, for content that the
  /// caller already holds, such as a visible tile. [keep] works as in [get].
  void touch(CacheKind kind, int key, {CachePriority? keep}) {
    final e = _map[(kind, key)];
    if (e != null) _touch(e, ++_clock, keep);
  }

  /// Records [deps] as the sources of [entries] (see the class comment). [deps] may contain the
  /// entries themselves and keys no longer cached. Entries stored by the same render share one
  /// list.
  void link(Iterable<(CacheKind, int)> entries, List<(CacheKind, int)> deps) {
    if (deps.isEmpty) return;
    for (final k in entries) {
      _map[k]?.deps = deps;
    }
  }

  void _touch(_Entry e, int t, [CachePriority? keep]) {
    e.lastUse = t;
    // A transient or prefetched entry was used by a normal render: raise it and its sources to that
    // priority.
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

  /// Stores [image] and takes ownership. [at] is its position in output L0 pixels, for entries of
  /// tiles, which are evicted by distance from the viewport.
  ///
  /// If the key already exists, keeps the old image, which has the same content, and disposes
  /// [image]. Returns false when it was not stored (too large, or refused by the hard memory
  /// limits); [image] is disposed then too.
  ///
  /// [guest] is for work that prepares ahead (`DocRenderExecutor.prewarmIntermediates`). It never
  /// evicts **brush coverage** to make room, because redrawing that can mean hundreds of strokes,
  /// and it does not raise prefetched entries.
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
      // Keep the higher priority: a result computed during a drag and requested again afterwards is
      // no longer transient.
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
      // No more growth: free as much as this entry needs first. The cache may always grow to 1 /
      // [stopFloorShare] of the budget.
      if (stopBelow != null && avail < stopBelow) {
        final floor = budgetBytes ~/ stopFloorShare;
        final now = limit < _bytes ? limit : _bytes;
        limit = now > floor ? now : floor;
      }
    }
    // Prefetched entries use only free space and their own share ([prefetchShare]). Beyond it they
    // no longer evict anything that has been seen.
    final overShare =
        priority == CachePriority.prefetch && _bytesAt(CachePriority.prefetch) + size > budgetBytes ~/ prefetchShare;
    final isPrefetch = priority == CachePriority.prefetch;
    // While transient entries are within their share ([transientShare]), other entries make room,
    // except brush coverage. If that is not enough, or beyond the share, the least recently used
    // transient entries go.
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
    // Checkpoints held while the brush tool is over the photo ([holdEntries]) are stored at the
    // priority that is evicted last.
    final kept = _heldEntries.isNotEmpty && _entryHeld(k) ? CachePriority.pinned : priority;
    _map[k] = _Entry(kind, key, image, size, kept, at, ++_clock);
    _bytes += size;
    puts[kind] = putsOf(kind) + 1;
    return true;
  }

  /// Divisor of the budget that gives the share of transient entries. Up to it, a new one evicts
  /// other entries (except brush coverage) and not older transient ones; beyond it, the least
  /// recently used transient entries go.
  ///
  /// During a drag, intermediates that do not depend on the slider (`warp` results, masks) are
  /// needed again in the next step. Without this share a full cache would evict them within the
  /// same step, since transient entries go first, and every step would start from scratch. With it,
  /// the final tiles of earlier steps go instead.
  static const int transientShare = 8;

  /// Frees space until the total plus [size] is at most [limit]. Returns false if that is
  /// impossible, which can only happen with the hard memory limits, [keepHigher] or [keepCoverage].
  /// - [keepHigher]: does not evict entries of higher priority (prefetches beyond their share).
  /// - [spare]: evicts entries of this priority only when nothing else is left. For prefetches
  ///   within their share, so that they replace old normal entries and not each other.
  /// - [keepCoverage]: does not evict brush coverage. For prefetches: coverage is evicted early as
  ///   `bulk`, but the next stroke builds on it and redrawing it can mean hundreds of strokes.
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
        if (!_map.containsKey((e.kind, e.key))) continue; // evicted in the previous pass
        // Under a hard memory limit, do not evict entries of higher priority for this one.
        if (hard && e.priority.index > priority.index) continue;
        if (pass == 0 && e.priority == spare) continue;
        if (keepCoverage && e.kind == CacheKind.coverage) continue;
        _remove(e);
        evictions++;
      }
    }
    return _bytes + size <= limit || (!hard && !keepCoverage);
  }

  /// Divisor of the budget that gives the share of prefetched entries ([CachePriority.prefetch]).
  /// Up to it, a new one may evict the least recently used normal entries; beyond it, only free
  /// space and other prefetched or lower entries are used. Without this limit, prefetching around
  /// each viewport would gradually push out tiles that have been seen.
  static const int prefetchShare = 8;

  /// How often a guest entry (prefetch, preparation) was refused, because the prefetch share was
  /// used up or only brush coverage could be evicted.
  int refusedPrefetch = 0;

  int _bytesAt(CachePriority p) {
    var n = 0;
    for (final e in _map.values) {
      if (e.priority == p) n += e.bytes;
    }
    return n;
  }

  /// Compares entries by eviction order: lower priority first, then intermediates outside the
  /// viewport from the farthest, then the least recently used, and the farther one for equal use.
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
    // Used at the same time, as an entry and its sources are: evict the one stored later, which is
    // the result. It is cheap to recompute while its sources exist.
    return b.seq.compareTo(a.seq);
  }

  /// Whether an entry is an intermediate (`warp` result, mask) outside the viewport.
  ///
  /// These go first: panning back needs only the final tile, while the intermediates behind it take
  /// several times its size and are needed only for later edits. Final tiles outside the viewport
  /// compete by last use with all other entries, because some of those without a position have not
  /// been used for a long time.
  static bool _farIntermediate(_Entry e, int farness) => farness > 0 && e.kind != CacheKind.finalTile;

  /// Returns the distance from the viewport divided by its long edge, in steps of 1 / 4. 0 means
  /// that they touch, or that a position is unknown.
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

  /// Reduces the total to [bytes]. The owner calls this when memory is short.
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

  // ---- Auto Mask: pixels of the level for reference colors ----

  final _refLevels = <int, Uint8List>{};

  /// Number of [refLevelBytes] results to keep, each below 3 MB and outside the budget: for the
  /// current document, for snapshots with another canonical layer, and separately during drags with
  /// denoise.
  static const refLevelsKept = 4;

  /// Returns the RGBA8 pixels of the reference color level (`autoMaskRefLevel`) by its content key,
  /// or null.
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

  /// Clears one kind of entries.
  void clearKind(CacheKind kind) {
    for (final e in _map.values.where((e) => e.kind == kind).toList()) {
      _remove(e);
    }
  }

  // ---- Brush coverage: stored by region, looked up by content ----

  /// Returns the cached coverage regions of component [lineage] on the canonical layer [frameKey],
  /// which identifies its size and range. The executor decides which ones to use
  /// (`_Run._coverageFromCache`) and takes images with [get] ([CacheKind.coverage],
  /// [CoverageRegion.key]).
  List<CoverageRegion> coverageRegions(int frameKey, int lineage) => [
    for (final m in _coverage.values)
      if (m.frameKey == frameKey && m.lineage == lineage) m,
  ];

  /// Number of coverage versions kept for the same rectangle: the [coverageRecent] latest and
  /// [coverageAnchors] anchors, whose stroke count is a multiple of [coverageAnchorStep]. Undo to a
  /// state that was never rendered continues from the longest matching prefix and draws at most
  /// `coverageAnchorStep − 1` strokes.
  static const int coverageRecent = 2;
  static const int coverageAnchors = 2;
  static const int coverageAnchorStep = 16;

  /// Stores coverage and takes ownership of [image]: [rect] with [strokes], those that touch it, in
  /// document order. [key] is its content key.
  ///
  /// Removes smaller regions of the **same component** ([lineage]) on the same layer that it
  /// contains, and keeps only a few versions of the same rectangle ([coverageRecent],
  /// [coverageAnchors], together at most 1 / [coverageVersionShare] of the budget). Regions of
  /// other components stay, because brushes of several local adjustments often cover the same
  /// rectangle. For [under], see [CoverageRegion.under].
  ///
  /// [total] is the current stroke count of the component. A change since the last call means that
  /// the user is painting it (or undoing): its regions are then evicted last
  /// ([CachePriority.pinned]), and those of other components drop to [CachePriority.bulk].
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
    _lineageTotals[lineage] = total; // move to the end, so that the most recent come last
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
    // Versions of the same rectangle, most recently used first. Drop those beyond the limit; the
    // one just stored is first and always stays.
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

  /// Divisor of the budget that limits all versions of the same rectangle together. Undoing a
  /// stroke needs an earlier version of the coverage, otherwise it is redrawn from scratch.
  static const int coverageVersionShare = 4;

  /// Whether the coverage of [rect] and the region [under] below it ([CoverageRegion.under]) can
  /// both stay: together they must fit the limit for versions.
  bool keepsUnder(TileRect rect, TileRect under) =>
      4 * (rect.area + under.area) <= budgetBytes ~/ coverageVersionShare;

  /// Last known stroke count of each brush component (`total` of [putCoverage]), and the components
  /// being painted: the one actually painted, or all brush components of the selected local
  /// adjustment ([markPainting]).
  final _lineageTotals = <int, int>{};
  Set<int> _activeLineages = const {};

  /// Divisor of the budget that limits the regions of components being painted that are kept as
  /// [CachePriority.pinned], most recently used first. The rest count as normal. A component can
  /// have regions on several levels and places, which would otherwise push out everything else.
  static const int coveragePinShare = 4;

  /// Marks the components [lineages] as being painted, because the user selected their local
  /// adjustment.
  ///
  /// Their regions are evicted last and those of other components drop to [CachePriority.bulk].
  /// When another component is painted later, [putCoverage] switches by the stroke counts. **Pass
  /// all brush components of a local adjustment together**, since each call replaces the previous
  /// set.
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
        // Pinned although neither being painted nor held: [holdCoverage] pinned it, another
        // component became the painted one (undo or redo), and the hold has ended. Treat it like
        // any component that is not being painted.
        e.priority = CachePriority.bulk;
      }
    }
    mine.sort((a, b) => b.lastUse.compareTo(a.lastUse));
    final cap = budgetBytes ~/ coveragePinShare;
    var bytes = 0;
    for (final e in mine) {
      // Latest version of the held component on the range that the viewport needs. Does not count
      // toward the limit ([holdCoverage]).
      if (held.contains(e.key)) {
        e.priority = CachePriority.pinned;
        continue;
      }
      bytes += e.bytes;
      e.priority = bytes <= cap ? CachePriority.pinned : CachePriority.normal;
    }
  }

  // ---- Coverage held while the brush tool is over the photo ----

  /// Held ranges by slot (one each for the effect and the mask overlay): coverage layer, rectangle
  /// on the canonical pixel grid, and components.
  final _holds = <Object, ({int frameKey, TileRect rect, Set<int> lineages})>{};

  /// Key of the region currently held for each slot and component. It stays held when the range
  /// changes until a region that contains the new range exists ([_heldKeys]).
  final _holdLast = <(Object, int), int>{};

  /// Holds coverage for the brush components [lineages] of the local adjustment that the brush tool
  /// points at.
  ///
  /// On the coverage layer [frameKey], keeps the most recently used region that **contains
  /// [rect]**, the range the viewport needs, as [CachePriority.pinned], outside the limit of
  /// [coveragePinShare]. One region per slot and component. Other versions and regions follow the
  /// normal rules.
  ///
  /// After a pan, the held region stays while it still touches the new range and no region contains
  /// that range yet, because the next stroke and the preparation of the new range continue from it.
  ///
  /// Without this the committed coverage could be missing at pointer down, and hundreds of strokes
  /// would have to be rasterized before the first real result. Entries above [maxEntryFraction]
  /// still cannot be stored or held. Calling it again with the same [slot] replaces the range;
  /// [releaseCoverageHold] ends it.
  void holdCoverage(Object slot, {required int frameKey, required TileRect rect, required Iterable<int> lineages}) {
    final set = lineages.toSet();
    _holds[slot] = (frameKey: frameKey, rect: rect, lineages: set);
    _holdLast.removeWhere((k, _) => k.$1 == slot && !set.contains(k.$2));
    _capPinned();
  }

  /// Ends [holdCoverage] for [slot], or for all when null.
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

  /// For tests: keys of the entries that [holdCoverage] currently holds.
  @visibleForTesting
  Set<int> get debugHeldCoverage => _heldKeys();

  /// For measurements: total bytes of the entries that [holdCoverage] currently holds.
  int get heldCoverageBytes {
    var n = 0;
    for (final k in _heldKeys()) {
      n += _map[(CacheKind.coverage, k)]?.bytes ?? 0;
    }
    return n;
  }

  /// Returns the keys of the held entries, at most one per slot and component, see [holdCoverage].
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
        // No region contains the current range yet: keep holding the previous one while it exists
        // and touches the range.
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

  // ---- Checkpoints of live sessions held while the brush tool is over the photo ----

  /// Held entries by slot (one each for the effect and the mask overlay). These are keys and not
  /// entries, so they also apply to entries stored later.
  final _heldEntries = <Object, Set<(CacheKind, int)>>{};

  /// Holds [keys], the checkpoints of a live session (images after the `warp`, output-space
  /// coverage of other components), as [CachePriority.pinned]. Also applies to entries stored
  /// later.
  ///
  /// Tiles rarely use these entries, so a full cache would evict them, but a session reopened after
  /// a stroke or a pan takes them only from the cache and would otherwise compute them after
  /// pointer down. All other entries make room instead.
  ///
  /// Calling it again with the same [slot] replaces the set, and entries no longer in it become
  /// normal; [releaseEntryHold] ends it. The hard memory limits still apply.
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

  /// Ends [holdEntries] for [slot], or for all when null.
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

  /// Returns [keys] to normal priority unless another slot still holds them.
  void _unhold(Set<(CacheKind, int)> keys) {
    for (final k in keys) {
      final e = _map[k];
      if (e != null && e.priority == CachePriority.pinned && !_entryHeld(k)) e.priority = CachePriority.normal;
    }
  }

  /// Bytes of the cached entries that [holdEntries] holds, for measurements, and their keys, for
  /// tests.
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

  // ---- Per-pixel layers (denoised base, source levels, snapshot pictures): stored by region, looked up by containment ----

  static bool _byRegion(CacheKind kind) =>
      kind == CacheKind.denoised || kind == CacheKind.sourceLevel || kind == CacheKind.snapshot;

  /// Returns the part of layer [layerKey] that contains [need], with its rectangle in the layer, or
  /// null. The caller disposes the image.
  ///
  /// A layer is a deterministic function of the pixel, such as a source denoised on some level.
  /// [keep] and [guest] work as in [get]. [forSnapshot] is for snapshot sub-graphs of history
  /// restore; when false, the region no longer counts as one of those ([putRegion]).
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

  /// Returns the key of the region that [findRegion] would return, without marking it as used, or
  /// null.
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

  /// Whether any region of layer [layerKey] is cached.
  bool hasRegionOf(CacheKind kind, int layerKey) =>
      _regions.values.any((m) => m.kind == kind && m.layerKey == layerKey);

  /// Stores a region of layer [layerKey], takes ownership of [image] and removes older regions that
  /// it contains. [at] works as in [put].
  ///
  /// [forSnapshot] marks regions stored by a snapshot sub-graph of history restore. For source
  /// regions ([CacheKind.sourceLevel]) they are always [CachePriority.bulk] and do not count toward
  /// [sourceRegionShare] ([_capSourceRegions]) until the current document uses them ([findRegion]).
  /// A region that replaces one of the current document counts as its own.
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

  /// Divisor of the budget that limits the source regions uploaded from memory and kept at normal
  /// priority, most recently used first; the latest one always stays. Others drop to
  /// [CachePriority.bulk].
  ///
  /// They are cheap to upload again but large, and once the viewport has moved on only retouch or
  /// geometry edits need them. Otherwise a few pans would push out the `warp` results and the
  /// retouched layer of the preview.
  static const int sourceRegionShare = 8;

  void _capSourceRegions() {
    final mine = <_Entry>[];
    for (final m in _regions.values) {
      if (m.kind != CacheKind.sourceLevel) continue;
      final e = _map[(m.kind, m.key)]!;
      // Stored by a snapshot sub-graph and not used by the current document: does not count toward
      // this share.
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

  // ---- Hard memory limits ----

  int? _lastAvailable;

  /// Time of the last memory reading on the monotonic clock ([monotonicNow]), or null. If the
  /// system time were set back, the cache would go on using an old reading and miss a shortage.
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

  /// Makes the next [put] read the available memory again. For tests.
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

  /// Order of insertion. Within a render, intermediates come before the results computed from them.
  final int seq;

  /// Entries that it was computed from ([TileCache.link]).
  List<(CacheKind, int)>? deps;

  _Entry(this.kind, this.key, this.image, this.bytes, this.priority, this.at, this.lastUse) : seq = lastUse;
}

final class _RegionMeta {
  final CacheKind kind;
  final int key;
  final int layerKey;
  final TileRect rect;

  /// Whether a snapshot sub-graph of history restore stored it and the current document has not
  /// used it yet ([TileCache.putRegion]).
  bool forSnapshot;

  _RegionMeta(this.kind, this.key, this.layerKey, this.rect, {this.forSnapshot = false});
}
