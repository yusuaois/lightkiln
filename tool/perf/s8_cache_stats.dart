// 性能脚本（s8_perf_main.dart）里随代码树不同的部分：渲染缓存的占用、对照用的开关、视口里 tile 的状态。
//
// 在更早的代码树里跑同一份 s8_perf_main.dart 作基线时，把这个文件换成那棵树的写法：
// - 阶段 6 子步骤 g 之前没有渲染缓存：`cacheStats` 返回 null、`applyPerfSwitches` 是空函数；
// - 子步骤 h 之前 tile 的状态在 `hiResRenderProvider`（`tileState` / `listenTiles` 照下面的样子读它）；
// - 子步骤 h 的收尾之前没有「拖滑块时粗一层」「预加载按 tile 耗时自动关」：`viewportPerf` 返回空表，
//   `hookHistogram` 要在那棵树的 histogram_panel.dart 里补同名的钩子（或者留成空函数：那一列就是空的）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/histogram_panel.dart';

/// 对照用的开关。基线的替身里是空函数。[cfg] 是运行时配置（`S8_WORK/config.json`），里面的值盖过编译时的
/// - `--dart-define=S8_NO_YIELD=true` / `"noYield": true`：整图预览不让超清先画
/// - `--dart-define=S8_CACHE_MB=384` / `"cacheMB": 384`：渲染缓存的预算（默认按平台）
/// - `--dart-define=S8_AHD=true` / `false`、`"ahd": true`：RAW 打开后要不要在后台换成 AHD（默认按平台：手机不换）
void applyPerfSwitches([Map<String, Object?> cfg = const {}]) {
  final noYield = (cfg['noYield'] as bool?) ?? const bool.fromEnvironment('S8_NO_YIELD');
  // ignore: invalid_use_of_visible_for_testing_member
  if (noYield) ViewportRenderNotifier.debugPreviewYields = false;
  // `"finest": 1`：tile 最细只到这一层（与 6h 之前 Android 只到 L1 的数字对照）
  // ignore: invalid_use_of_visible_for_testing_member
  if (cfg['finest'] is int) ViewportRenderNotifier.debugFinestLod = cfg['finest'] as int;
  // `"prefetch": false`：关掉预加载（对照）
  // ignore: invalid_use_of_visible_for_testing_member
  if (cfg['prefetch'] is bool) ViewportRenderNotifier.debugPrefetch = cfg['prefetch'] as bool;
  // `"dragCoarse": true / false`：拖滑块途中 tile 粗一层（默认按平台：Android 开）
  if (cfg['dragCoarse'] is bool) ViewportRenderNotifier.dragCoarserTiles = cfg['dragCoarse'] as bool;
  // `"ringMaxTileMs": 40`：新画一个 tile 超过这么久就不预加载视口外那一圈（-1 = 不设上限）
  if (cfg['ringMaxTileMs'] is num) {
    final v = (cfg['ringMaxTileMs'] as num).toDouble();
    ViewportRenderNotifier.prefetchMaxTileMs = v < 0 ? double.infinity : v;
  }
  final mb = (cfg['cacheMB'] as int?) ?? const int.fromEnvironment('S8_CACHE_MB');
  // ignore: invalid_use_of_visible_for_testing_member
  if (mb > 0) TileCache.debugDefaultBudgetBytes = mb << 20;
  // 按帧限量（阶段 6 子步骤 h）：`"pace": false` 关掉，`"backlogMs": 24` 积压的上限
  // ignore: invalid_use_of_visible_for_testing_member
  if (cfg['pace'] is bool) GpuPacer.debugEnabled = cfg['pace'] as bool;
  if (cfg['backlogMs'] is num) GpuPacer.backlogMs = (cfg['backlogMs'] as num).toDouble();
  final ahd = (cfg['ahd'] as bool?) ?? (const bool.hasEnvironment('S8_AHD') ? const bool.fromEnvironment('S8_AHD') : null);
  if (ahd != null) upgradeRawToAhd = ahd;
}

/// 视口里盖在基层上面的 tile、可见的 tile 是不是都是当前内容、有 tile 的层级
({Map<Object, Object> tiles, bool complete, List<int> levels}) tileState(ProviderContainer c) {
  final s = c.read(viewportRenderProvider);
  return (tiles: s.tiles, complete: s.complete, levels: s.levels.toList());
}

/// tile 的表每换一次调用 [onTiles]（基层更新不算）。返回取消监听的函数
void Function() listenTiles(ProviderContainer c, void Function(Map<Object, Object> tiles) onTiles) {
  final sub = c.listen(viewportRenderProvider.select((s) => s.tiles), (_, next) => onTiles(next));
  return sub.close;
}

/// 视口的调度量到的东西：新画一个 tile 的耗时（预加载自动关的依据）、最近一次预加载是不是跳过了那一圈、
/// 画了几个；每次量到的值（来源 fill = 补画新露出来的 tile，ring = 预加载的一侧）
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
    // 最近一次空闲时为「拖滑块时粗一层」备了几个 tile 的中间结果、用了多久
    // ignore: invalid_use_of_visible_for_testing_member
    'coarsePrewarm': '${n.debugCoarsePrewarm.tiles} 个 / ${n.debugCoarsePrewarm.ms} ms',
    'dragCoarse': ViewportRenderNotifier.dragCoarserTiles,
  };
}

/// 直方图每按一份文档算完、换上去时调用 [onComputed]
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
    // 各优先级的条目数（覆盖率、源图）：淘汰顺序是不是按预期在走
    // ignore: invalid_use_of_visible_for_testing_member
    'cacheCoveragePrio': _histogram(cache.prioritiesOf(CacheKind.coverage)),
    // ignore: invalid_use_of_visible_for_testing_member
    'cacheSourcePrio': _histogram(cache.prioritiesOf(CacheKind.sourceLevel)),
    // 7d 开头的 b：各档（优先级）的条目数和字节数（全部种类合起来）、预加载被拒的次数、蒙版（输出空间的覆盖率和
    // 蒙版提示的 tile）的条目数
    ..._byPriority(cache),
    'cacheRefusedPrefetch': cache.refusedPrefetch,
    'cacheMaskEntries': cache.countOf(CacheKind.mask),
    // 按帧限量：标记数、等了几次、一共 / 最长等了多久、最长的一段从提交到做完用了多久（毫秒）
    'paceMarks': GpuPacer.debugMarks,
    'paceWaits': GpuPacer.debugWaits,
    'paceWaitedMs': GpuPacer.debugWaitedMs.round(),
    'paceMaxWaitMs': GpuPacer.debugMaxWaitMs.round(),
    'paceMaxSliceMs': GpuPacer.debugMaxSliceMs.round(),
    'cacheEvictions': cache.evictions,
    'cacheRefusedByMemory': cache.refusedByMemory,
    'cacheClearedByMemory': cache.clearedByMemory,
    // 源图现在是哪种去马赛克、有没有全尺寸的像素（PPG 先到，AHD 在后台解完替换）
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
