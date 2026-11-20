// 性能脚本（s8_perf_main.dart）读这张图的渲染缓存的占用。
//
// 渲染缓存是阶段 6 子步骤 g 才有的：在更早的代码树里跑同一份 s8_perf_main.dart 作基线时，把这个文件换成
// 只有 `Map<String, Object?>? cacheStats(ProviderContainer c) => null;` 的一份。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/state/providers.dart';

/// 对照用的开关。基线的替身里是空函数
/// - `--dart-define=S8_NO_YIELD=true`：整图预览不让超清先画
/// - `--dart-define=S8_CACHE_MB=384`：渲染缓存的预算（默认按平台：电脑 768、手机 192）
/// - `--dart-define=S8_AHD=true` / `false`：RAW 打开后要不要在后台换成 AHD（默认按平台：手机不换）
void applyPerfSwitches() {
  // ignore: invalid_use_of_visible_for_testing_member
  if (const bool.fromEnvironment('S8_NO_YIELD')) HiResRenderNotifier.debugPreviewYields = false;
  const mb = int.fromEnvironment('S8_CACHE_MB');
  // ignore: invalid_use_of_visible_for_testing_member
  if (mb > 0) TileCache.debugDefaultBudgetBytes = mb << 20;
  if (const bool.hasEnvironment('S8_AHD')) upgradeRawToAhd = const bool.fromEnvironment('S8_AHD');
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
    'cacheEvictions': cache.evictions,
    'cacheRefusedByMemory': cache.refusedByMemory,
    'cacheClearedByMemory': cache.clearedByMemory,
    // 源图现在是哪种去马赛克、有没有全尺寸的像素（PPG 先到，AHD 在后台解完替换）
    'sourceDemosaic': c.read(imageNotifierProvider).value?.demosaic,
    'sourceHasPixels': c.read(imageNotifierProvider).value?.pixels != null,
  };
}

Map<String, int> _histogram(List<CachePriority> v) {
  final out = <String, int>{};
  for (final p in v) {
    out[p.name] = (out[p.name] ?? 0) + 1;
  }
  return out;
}
