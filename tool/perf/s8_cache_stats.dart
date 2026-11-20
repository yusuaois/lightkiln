// 性能脚本（s8_perf_main.dart）读这张图的渲染缓存的占用。
//
// 渲染缓存是阶段 6 子步骤 g 才有的：在更早的代码树里跑同一份 s8_perf_main.dart 作基线时，把这个文件换成
// 只有 `Map<String, Object?>? cacheStats(ProviderContainer c) => null;` 的一份。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/state/providers.dart';

/// 对照用的开关（`--dart-define=S8_NO_YIELD=true`：整图预览不让超清先画）。基线的替身里是空函数
void applyPerfSwitches() {
  // ignore: invalid_use_of_visible_for_testing_member
  if (const bool.fromEnvironment('S8_NO_YIELD')) HiResRenderNotifier.debugPreviewYields = false;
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
    'cacheEvictions': cache.evictions,
    'cacheRefusedByMemory': cache.refusedByMemory,
    'cacheClearedByMemory': cache.clearedByMemory,
  };
}
