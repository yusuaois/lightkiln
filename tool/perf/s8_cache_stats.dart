// Parts of the perf script (s8_perf_main.dart) that depend on the version of the code: cache usage,
// switches for comparison, and the state of the viewport tiles.
//
// To run the same s8_perf_main.dart on an older version as a baseline, replace this file to match
// that version:
// - Without a render cache, `cacheStats` returns null and `applyPerfSwitches` is empty.
// - Where `hiResRenderProvider` holds the tile state, `tileState` and `listenTiles` read it from
//   there.
// - Without the coarser level while dragging a slider and the automatic prefetch limit,
//   `viewportPerf` returns an empty map, and `hookHistogram` needs the same hook in
//   histogram_panel.dart or stays empty.
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/histogram_panel.dart';

/// Applies the switches for comparison. [cfg] is the runtime configuration (`S8_WORK/config.json`),
/// whose values take precedence over compile-time ones.
///
/// - `--dart-define=S8_NO_YIELD=true` / `"noYield": true`: the whole-image preview does not let
///   sharp tiles render first.
/// - `--dart-define=S8_CACHE_MB=384` / `"cacheMB": 384`: budget of the render cache (default by
///   platform).
/// - `--dart-define=S8_AHD=true` / `false`, `"ahd": true`: whether to switch to AHD in the
///   background after opening a RAW (default by platform).
void applyPerfSwitches([Map<String, Object?> cfg = const {}]) {
  final noYield = (cfg['noYield'] as bool?) ?? const bool.fromEnvironment('S8_NO_YIELD');
  // ignore: invalid_use_of_visible_for_testing_member
  if (noYield) ViewportRenderNotifier.debugPreviewYields = false;
  // `"finest": 1`: tiles are at most as fine as this level.
  //
  // ignore: invalid_use_of_visible_for_testing_member
  if (cfg['finest'] is int) ViewportRenderNotifier.debugFinestLod = cfg['finest'] as int;
  // `"prefetch": false`: turns prefetch off, for comparison.
  //
  // ignore: invalid_use_of_visible_for_testing_member
  if (cfg['prefetch'] is bool) ViewportRenderNotifier.debugPrefetch = cfg['prefetch'] as bool;
  // `"dragCoarse": true / false`: tiles are one level coarser while dragging a slider (default by
  // platform: on for Android).
  if (cfg['dragCoarse'] is bool) ViewportRenderNotifier.dragCoarserTiles = cfg['dragCoarse'] as bool;
  // `"ringMaxTileMs": 40`: does not prefetch the ring around the viewport when a new tile takes
  // longer than this (-1 = no limit).
  if (cfg['ringMaxTileMs'] is num) {
    final v = (cfg['ringMaxTileMs'] as num).toDouble();
    ViewportRenderNotifier.prefetchMaxTileMs = v < 0 ? double.infinity : v;
  }
  final mb = (cfg['cacheMB'] as int?) ?? const int.fromEnvironment('S8_CACHE_MB');
  // ignore: invalid_use_of_visible_for_testing_member
  if (mb > 0) TileCache.debugDefaultBudgetBytes = mb << 20;
  // GPU pacing per frame: `"pace": false` turns it off, `"backlogMs": 24` is the largest backlog.
  //
  // ignore: invalid_use_of_visible_for_testing_member
  if (cfg['pace'] is bool) GpuPacer.debugEnabled = cfg['pace'] as bool;
  if (cfg['backlogMs'] is num) GpuPacer.backlogMs = (cfg['backlogMs'] as num).toDouble();
  final ahd = (cfg['ahd'] as bool?) ?? (const bool.hasEnvironment('S8_AHD') ? const bool.fromEnvironment('S8_AHD') : null);
  if (ahd != null) upgradeRawToAhd = ahd;
}

/// Tiles above the base in the viewport, whether all visible tiles are up to date, and the levels
/// that have tiles.
({Map<Object, Object> tiles, bool complete, List<int> levels}) tileState(ProviderContainer c) {
  final s = c.read(viewportRenderProvider);
  return (tiles: s.tiles, complete: s.complete, levels: s.levels.toList());
}

/// Calls [onTiles] whenever the tile table changes, not for updates of the base. Returns a function
/// that stops listening.
void Function() listenTiles(ProviderContainer c, void Function(Map<Object, Object> tiles) onTiles) {
  final sub = c.listen(viewportRenderProvider.select((s) => s.tiles), (_, next) => onTiles(next));
  return sub.close;
}

/// Scheduling values measured by the viewport: time to draw a new tile, which turns prefetch off
/// automatically, whether the last prefetch skipped the ring, the number of tiles drawn, and every
/// measured value (source fill = newly visible tiles, ring = prefetch).
Map<String, Object?> viewportPerf(ProviderContainer c) {
  final n = c.read(viewportRenderProvider.notifier);
  double? r(double? v) => v == null ? null : double.parse(v.toStringAsFixed(1));
  return {
    'tileMs': r(n.prefetchTileMs),
    'ringMaxTileMs': ViewportRenderNotifier.prefetchMaxTileMs.isFinite ? ViewportRenderNotifier.prefetchMaxTileMs : null,
    // ignore: invalid_use_of_visible_for_testing_member
    'ringSkipped': n.debugRingSkipped,
    // ignore: invalid_use_of_visible_for_testing_member
    'prefetched': n.debugPrefetched,
    // ignore: invalid_use_of_visible_for_testing_member
    'tileCosts': [for (final t in n.debugTileCosts) '${t.from} ${t.tiles}×${r(t.ms)}'],
    // Tiles whose intermediate results for the coarser level were prepared in the last idle period,
    // and the time it took.
    //
    // ignore: invalid_use_of_visible_for_testing_member
    'coarsePrewarm': '${n.debugCoarsePrewarm.tiles} tiles / ${n.debugCoarsePrewarm.ms} ms',
    'dragCoarse': ViewportRenderNotifier.dragCoarserTiles,
  };
}

/// Calls [onComputed] whenever the histogram of a document is computed and swapped in.
void hookHistogram(void Function(Object doc) onComputed) {
  // ignore: invalid_use_of_visible_for_testing_member
  LiveHistogramPanel.debugOnComputed = onComputed;
}

Map<String, Object?>? cacheStats(ProviderContainer c) {
  final cache = c.read(renderCacheProvider);
  double mb(int bytes) => double.parse((bytes / (1 << 20)).toStringAsFixed(1));
  return {
    'cacheMB': mb(cache.bytes),
    'cacheEntries': cache.length,
    'cacheBudgetMB': mb(cache.budgetBytes),
    'cacheByKindMB': {
      for (final k in CacheKind.values)
        if (cache.countOf(k) > 0) k.name: mb(cache.bytesOf(k)),
    },
    'cacheHits': {for (final e in cache.hits.entries) e.key.name: e.value},
    'cacheMisses': {for (final e in cache.misses.entries) e.key.name: e.value},
    'cachePuts': {for (final e in cache.puts.entries) e.key.name: e.value},
    // Entries per priority (coverage, source), to check the order of eviction.
    //
    // ignore: invalid_use_of_visible_for_testing_member
    'cacheCoveragePrio': _histogram(cache.prioritiesOf(CacheKind.coverage)),
    // ignore: invalid_use_of_visible_for_testing_member
    'cacheSourcePrio': _histogram(cache.prioritiesOf(CacheKind.sourceLevel)),
    // Entries and bytes per priority over all kinds, prefetches refused, and number of mask entries
    // (coverage in output space and tiles of the mask hint).
    ..._byPriority(cache),
    'cacheRefusedPrefetch': cache.refusedPrefetch,
    'cacheMaskEntries': cache.countOf(CacheKind.mask),
    // GPU pacing: number of marks, number of waits, total and longest wait, and the longest time
    // from submission to completion (ms).
    'paceMarks': GpuPacer.debugMarks,
    'paceWaits': GpuPacer.debugWaits,
    'paceWaitedMs': GpuPacer.debugWaitedMs.round(),
    'paceMaxWaitMs': GpuPacer.debugMaxWaitMs.round(),
    'paceMaxSliceMs': GpuPacer.debugMaxSliceMs.round(),
    'cacheEvictions': cache.evictions,
    'cacheRefusedByMemory': cache.refusedByMemory,
    'cacheClearedByMemory': cache.clearedByMemory,
    // Current demosaic of the source, and whether it has full-size pixels (PPG arrives first, AHD
    // replaces it when decoded in the background).
    'sourceDemosaic': c.read(imageNotifierProvider).value?.demosaic,
    'sourceHasPixels': c.read(imageNotifierProvider).value?.pixels != null,
  };
}

Map<String, Object?> _byPriority(TileCache cache) {
  final n = <String, int>{}, bytes = <String, int>{};
  for (final k in CacheKind.values) {
    // ignore: invalid_use_of_visible_for_testing_member
    for (final e in cache.sizesOf(k)) {
      n[e.priority.name] = (n[e.priority.name] ?? 0) + 1;
      bytes[e.priority.name] = (bytes[e.priority.name] ?? 0) + e.bytes;
    }
  }
  return {
    'cachePrioEntries': n,
    'cachePrioMB': {for (final e in bytes.entries) e.key: double.parse((e.value / (1 << 20)).toStringAsFixed(1))},
  };
}

Map<String, int> _histogram(List<CachePriority> v) {
  final out = <String, int>{};
  for (final p in v) {
    out[p.name] = (out[p.name] ?? 0) + 1;
  }
  return out;
}
