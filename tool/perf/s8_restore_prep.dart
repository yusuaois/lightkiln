// 文档里真放一个恢复历史画面（`"restorePrep": true` 时代替原来的场景）：合成文档 D0 清晰地显示着、视口和调度器都
// 空闲、缓存是热的时候，用视口的执行器和缓存渲染 D1 = D0 加一个盖满整幅、引用快照 a / b / c 的恢复历史画面（适应
// 窗口是基层的 render()，1:1 是可见的 tile，整批一起交；视口本身仍显示 D0），等空闲，再渲染对照 = D0 加一个同样
// 蒙版的曝光局部调整。每次记到 GPU 做完的时间、缓存里多出来的和被挤掉的条目（种类 × 档 × 字节）、检查点之间最长
// 的一段在做什么、准备子执行状态用的时间。每格 3 次（1:1 那一组用另一组内容），每次之前等视口和调度器都空闲。
// `"restoreCold": "0,500"`（默认）：这些 N 上另用新的执行器和空的缓存（同样的预算）把 D0、D1（快照 a / b；适应窗口
// 盖满和 10 % 的圆，1:1 盖满）各冷算 3 次。
// `"restoreKinds"`（默认 `a,b,c`）、`"restoreViews"`（默认 `fit,1to1`）只量其中几项。
// `"restoreKeepHigher": true`：快照子图的放入带 `keepHigher`（执行器的测试开关，默认关）。
// `"restoreAgain": true`：每格第一次的 D1 之后紧接着再渲染一次只把快照的曝光多加 0.005 的 D1——快照的画面要重算，
// 子图在两次之间共用的条目（降噪、补丁、warp、覆盖率）存下了就能用上。
part of 's8_perf_main.dart';

final bool _restorePrep = (_cfg['restorePrep'] as bool?) ?? false;
Set<String> _cfgSet(String key, String def) =>
    ((_cfg[key] as String?) ?? def).split(',').where((e) => e.isNotEmpty).toSet();
final Set<String> _restoreCold = _cfgSet('restoreCold', '0,500');
final Set<String> _restoreKinds = _cfgSet('restoreKinds', 'a,b,c');
final Set<String> _restoreViews = _cfgSet('restoreViews', 'fit,1to1');
final bool _restoreKeepHigher = (_cfg['restoreKeepHigher'] as bool?) ?? false;
final bool _restoreAgain = (_cfg['restoreAgain'] as bool?) ?? false;

/// 带 `keepHigher` 的放入没有存的次数（没有这个计数的版本上为 null）
int? _refusedKeepHigher(TileCache cache) {
  try {
    return (cache as dynamic).refusedKeepHigher as int;
  } on NoSuchMethodError {
    return null;
  }
}

typedef _Ent = ({CachePriority priority, int bytes, bool forSnapshot});

/// 缓存里现在的条目：（种类，键）→ 档、字节、是不是快照子图放的源图区域。按 dynamic 取：没有 `debugEntries` 的版本上
/// 这个文件也要能编译（这个场景在那里不跑）
Map<(CacheKind, int), _Ent> _entriesOf(TileCache cache) => {
  for (final dynamic e in (cache as dynamic).debugEntries as List)
    (e.kind as CacheKind, e.key as int): (
      priority: e.priority as CachePriority,
      bytes: e.bytes as int,
      forSnapshot: e.forSnapshot as bool,
    ),
};

int _bytesOf(Iterable<MapEntry<(CacheKind, int), _Ent>> es) => es.fold(0, (a, e) => a + e.value.bytes);

/// 按「种类/档」加起来的 MB；快照子图放的源图区域在档后面加 `*`
Map<String, double> _byKindTier(Iterable<MapEntry<(CacheKind, int), _Ent>> es) {
  final m = <String, int>{};
  for (final e in es) {
    final mark = e.key.$1 == CacheKind.sourceLevel && e.value.forSnapshot ? '*' : '';
    final k = '${e.key.$1.name}/${e.value.priority.name}$mark';
    m[k] = (m[k] ?? 0) + e.value.bytes;
  }
  return {for (final e in m.entries) e.key: _mb(e.value)};
}

/// 检查点和执行的节点（`DocRenderExecutor.debugStepTrace`）：只在 [_stepTracing] 时记
final _stepEvents = <(int, String, String?)>[];
var _stepTracing = false;

/// 准备子执行状态的时间（`DocRenderExecutor.debugSubRunsTrace`）：同步的、全部的微秒，子执行状态个数，读没读快照的画面
final _subPrep = <(int, int, int, bool)>[];

bool _installRestoreHooks() => installExecTrace(
  step: (us, what, snap) {
    if (_stepTracing) _stepEvents.add((us, what, snap));
  },
  subRuns: (sync, total, subs, used) => _subPrep.add((sync, total, subs, used)),
  subKeepHigher: _restoreKeepHigher,
);

/// [t0, tEnd] 里相邻两个检查点（最外层的 `step`）之间的各段：最长的一段，和超过 200 ms 的各段（最多 5 段），各自
/// 做了什么——执行的节点种类、段首段尾的检查点是不是子执行状态的（快照 id）、提交的 pass 数和最大的那个的大小
Map<String, Object?> _stepGaps(int t0, int tEnd, int pass0) {
  final ev = _stepEvents;
  final idx = [
    for (var i = 0; i < ev.length; i++)
      if (ev[i].$2 == 'step' && ev[i].$1 <= tEnd) i,
  ];
  final gaps = <(int, int, int, int)>[]; // 起、止（微秒），事件下标起、止（不含）
  for (var k = 0; k <= idx.length; k++) {
    final a = k == 0 ? t0 : ev[idx[k - 1]].$1;
    final b = k == idx.length ? tEnd : ev[idx[k]].$1;
    gaps.add((a, b, k == 0 ? 0 : idx[k - 1] + 1, k == idx.length ? ev.length : idx[k]));
  }
  Map<String, Object?> describe((int, int, int, int) g) {
    final nodes = <String, int>{};
    for (var i = g.$3; i < g.$4; i++) {
      final w = ev[i].$2;
      if (w != 'sub' && w != 'step') nodes[w] = (nodes[w] ?? 0) + 1;
    }
    String? subAt(int stepIdx) => stepIdx > 0 && ev[stepIdx - 1].$2 == 'sub' ? ev[stepIdx - 1].$3 : null;
    var passes = 0, maxPx = 0;
    var maxPass = '';
    for (final p in _passes.skip(pass0)) {
      if (p.$1 == 'wait' || p.$1.startsWith('strokes') || p.$2 < g.$1 || p.$2 >= g.$2) continue;
      passes++;
      if (p.$4 * p.$5 > maxPx) {
        maxPx = p.$4 * p.$5;
        maxPass = '${p.$4}x${p.$5}';
      }
    }
    return {
      'ms': _r((g.$2 - g.$1) / 1000),
      'nodes': nodes,
      'subAtStart': g.$3 > 0 ? subAt(g.$3 - 1) : null,
      'subAtEnd': g.$4 < ev.length && ev[g.$4].$2 == 'step' ? subAt(g.$4) : null,
      'passes': passes,
      'maxPass': maxPass,
    };
  }

  final sorted = [...gaps]..sort((x, y) => (y.$2 - y.$1).compareTo(x.$2 - x.$1));
  return {
    'steps': idx.length,
    'maxStepMs': sorted.isEmpty ? null : _r((sorted.first.$2 - sorted.first.$1) / 1000),
    'maxStep': sorted.isEmpty ? null : describe(sorted.first),
    'over200': [
      for (final g in sorted.take(5))
        if (g.$2 - g.$1 > 200000) describe(g),
    ],
  };
}

/// 用 [ex] 把 [doc] 在输出层 [lod] 上渲染一遍（[tiles] 为 null 时整层，否则这些 tile 整批一起交），读回一个像素
Future<Map<String, Object?>> _restoreRender(
  DocRenderExecutor ex,
  EditDocument doc,
  ui.Image src,
  int lod,
  List<TileId>? tiles,
) async {
  final p0 = _passes.length;
  final sp0 = _subPrep.length;
  _stepEvents.clear();
  _stepTracing = true;
  final t0 = _now();
  final req = DocRenderRequest(
    document: doc,
    purpose: DocPurpose.viewport,
    source: CanonicalSource(src, doc.source),
    outputLod: lod,
  );
  var tSubmit = t0;
  final stats = TileBatchStats();
  try {
    if (tiles == null) {
      final r = await ex.render(req);
      tSubmit = _now();
      try {
        await _readOnePixel(r.image);
      } finally {
        r.dispose();
      }
    } else {
      final images = <ui.Image>[];
      try {
        await ex.renderTiles(req, tiles, (_, img) => images.add(img), together: () => true, stats: stats);
        tSubmit = _now();
        if (images.isNotEmpty) await _readOnePixel(images.last);
      } finally {
        for (final i in images) {
          i.dispose();
        }
      }
    }
  } finally {
    _stepTracing = false;
  }
  final us = _now() - t0;
  final ps = [
    for (final p in _passes.skip(p0))
      if (p.$1 != 'wait') p,
  ];
  return {
    'ms': _r(us / 1000),
    'submitMs': _r((tSubmit - t0) / 1000),
    'passes': ps.where((p) => !p.$1.startsWith('strokes')).length,
    if (tiles != null) 'tilesRendered': stats.rendered,
    if (tiles != null) 'tileHits': stats.hits,
    ..._stepGaps(t0, tSubmit, p0),
    'subPrep': [
      for (final s in _subPrep.skip(sp0)) [s.$1, s.$2, s.$3, s.$4],
    ],
  };
}

Future<void> runRestorePrep(String label) async {
  final first = _viewer();
  final shaders = c.read(shaderRegistryProvider).value;
  if (first == null || shaders == null) {
    out({'n': label, 'scenario': 'restore_prep', 'error': 'viewer or shaders not ready'});
    return;
  }
  final traced = _installRestoreHooks();
  final vpn = c.read(viewportRenderProvider.notifier);
  final cache = c.read(renderCacheProvider);
  // 这个场景自己放进缓存的条目：之后的视图里不算作当前文档的
  final ours = <(CacheKind, int)>{};
  for (final (vi, view) in [(0, 'fit'), (1, '1to1')]) {
    if (!_restoreViews.contains(view)) continue;
    // 每个视图重新找一次控制器：画面重建过的话，开头找到的那一个已经不在树上，改它的值画面不动
    final viewer = _viewer();
    if (viewer == null) {
      out({'n': label, 'scenario': 'restore_prep', 'view': view, 'error': 'no viewer'});
      continue;
    }
    final (tc, vp) = viewer;
    final tv = _now();
    final zoom = view == 'fit' ? 1.0 : _oneToOne();
    final target = view == 'fit' ? Matrix4.identity() : _zoomAbout(vp, zoom);
    tc.value = target;
    await frames(2);
    final adoptedMs = await waitFor(() => c.read(viewportTransformProvider) == target, timeoutMs: 5000);
    final sharp = await waitFor(
      view == 'fit' ? () => c.read(viewportRenderProvider).tiles.isEmpty : _hiResReady,
      timeoutMs: 120000,
    );
    final sharpMs = ((_now() - tv) / 1000).round();
    await sleep(3000);
    final idleMs = await _waitRenderIdle(timeoutMs: 60000);
    final doc = c.read(debouncedDocumentProvider)!;
    // ignore: invalid_use_of_visible_for_testing_member
    final ex = vpn.debugExecutor ?? DocRenderExecutor(shaders, cache: cache);
    final List<TileId>? tiles;
    final int lod;
    final ui.Image? src;
    var shownTiles = 0;
    if (view == 'fit') {
      tiles = null;
      // ignore: invalid_use_of_visible_for_testing_member
      lod = vpn.baseLodFor(doc, dragging: false);
      src = c.read(previewSourceProvider);
    } else {
      final shown = c.read(viewportRenderProvider).tiles.keys.toList();
      lod = shown.isEmpty ? 0 : shown.map((t) => t.lod).reduce(math.min);
      final outSize = doc.chain.outputSize;
      tiles = visibleTiles(
        layer: DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod),
        fullOutSize: Size(outSize.width.toDouble(), outSize.height.toDouble()),
        displaySize: c.read(hiResDisplaySizeProvider)!,
        viewportSize: c.read(hiResViewportSizeProvider),
        viewerMatrix: c.read(viewportTransformProvider),
      );
      shownTiles = shown.where(tiles.contains).length;
      src = c.read(hiResSourceProvider);
    }
    if (src == null) {
      out({'n': label, 'scenario': 'restore_prep', 'view': view, 'error': 'no source'});
      continue;
    }
    final dynamic shownKeys = (vpn as dynamic).debugShownKeys;
    final onScreen = <int>{...(shownKeys.tiles as Map<TileId, int>).values, ?(shownKeys.base as int?)};
    final baseline = _entriesOf(cache)..removeWhere((k, _) => ours.contains(k));
    out({
      'n': label,
      'event': 'restore_prep_view',
      'view': view,
      'lod': lod,
      'zoom': _r(zoom),
      'viewerSame': identical(tc, first.$1),
      'transformAdoptedMs': adoptedMs,
      'transformScale': _r(c.read(viewportTransformProvider).getMaxScaleOnAxis()),
      'sharpMs': sharp == null ? null : sharpMs,
      'idleWaitMs': idleMs,
      'tiles': tiles?.length,
      'shownTiles': shownTiles,
      'shownKeys': onScreen.length,
      'src': '${src.width}x${src.height}',
      'cacheMB': _mb(cache.bytes),
      'budgetMB': _mb(cache.budgetBytes),
      'entries': cache.length,
      'baselineMB': _mb(_bytesOf(baseline.entries)),
      'baselineByKindTierMB': _byKindTier(baseline.entries),
      'execTrace': traced,
      'timer1ms': await timerProbe(),
    });

    /// 渲染 [d] 一次：时间、检查点、多出来的和挤掉的条目
    Future<Map<String, Object?>> measure(EditDocument d) async {
      final idle = await _waitRenderIdle();
      final before = _entriesOf(cache);
      final ev0 = cache.evictions;
      final kh0 = _refusedKeepHigher(cache);
      final res = await _restoreRender(ex, d, src!, lod, tiles);
      // ignore: invalid_use_of_visible_for_testing_member
      final idleAfter = vpn.debugIdle && c.read(renderSchedulerProvider).debugActiveTasks == 0;
      final after = _entriesOf(cache);
      final added = [
        for (final e in after.entries)
          if (!before.containsKey(e.key)) e,
      ];
      ours.addAll([for (final e in added) e.key]);
      final gone = [
        for (final e in before.entries)
          if (!after.containsKey(e.key)) e,
      ];
      Iterable<MapEntry<(CacheKind, int), _Ent>> addedWhere(bool Function(CacheKind k, _Ent e) f) =>
          added.where((e) => f(e.key.$1, e.value));
      final layer = addedWhere((k, _) => k == CacheKind.snapshot);
      final subSrc = addedWhere((k, e) => k == CacheKind.sourceLevel && e.forSnapshot);
      final curSrc = addedWhere((k, e) => k == CacheKind.sourceLevel && !e.forSnapshot);
      final ownFinal = addedWhere((k, _) => k == CacheKind.finalTile);
      final subNew = addedWhere(
        (k, e) =>
            k != CacheKind.snapshot &&
            k != CacheKind.sourceLevel &&
            k != CacheKind.finalTile &&
            e.priority == CachePriority.bulk,
      );
      final otherNew = addedWhere(
        (k, e) =>
            k != CacheKind.snapshot &&
            k != CacheKind.sourceLevel &&
            k != CacheKind.finalTile &&
            e.priority != CachePriority.bulk,
      );
      return {
        ...res,
        'idleWaitMs': idle,
        'idleAfter': idleAfter,
        'layerMB': _mb(_bytesOf(layer)),
        'subNewMB': _mb(_bytesOf(subNew)),
        'subSrcMB': _mb(_bytesOf(subSrc)),
        'curSrcNewMB': _mb(_bytesOf(curSrc)),
        'ownFinalMB': _mb(_bytesOf(ownFinal)),
        'otherNewMB': _mb(_bytesOf(otherNew)),
        'addedMB': _mb(_bytesOf(added)),
        'addedByKindTierMB': _byKindTier(added),
        'goneMB': _mb(_bytesOf(gone)),
        'goneByKindTierMB': _byKindTier(gone),
        'goneShownFinalMB': _mb(
          _bytesOf(gone.where((e) => e.key.$1 == CacheKind.finalTile && onScreen.contains(e.key.$2))),
        ),
        'goneCurSrcMB': _mb(
          _bytesOf(
            gone.where((e) => e.key.$1 == CacheKind.sourceLevel && !e.value.forSnapshot && baseline.containsKey(e.key)),
          ),
        ),
        'goneBaselineMB': _mb(_bytesOf(gone.where((e) => baseline.containsKey(e.key)))),
        'evictions': cache.evictions - ev0,
        if (kh0 != null) 'refusedKeepHigher': _refusedKeepHigher(cache)! - kh0,
        'cacheMB': _mb(cache.bytes),
        'budgetMB': _mb(cache.budgetBytes),
      };
    }

    // 对照的蒙版先算一次（结果不要）
    await measure(withExposureLocal(doc, 0.4, 'warm$vi'));
    for (final kind in SyntheticSnapshotKind.values) {
      if (!_restoreKinds.contains(kind.name)) continue;
      for (var r = 0; r < 3; r++) {
        final rep = vi * 3 + r;
        final snap = syntheticSnapshot(doc, kind, rep);
        final d1 = withHistoryRestore(doc, snap, 'h_${kind.name}$rep');
        final ctl = withExposureLocal(doc, 0.5 + 0.01 * (kind.index * 10 + rep), '${kind.name}$rep');
        final again = withHistoryRestore(
          doc,
          HistorySnapshot(
            label: snap.label,
            at: snap.at,
            fromRevision: snap.fromRevision,
            develop: snap.develop.copyWith(exposure: snap.develop.exposure + 0.005),
            retouch: snap.retouch,
            locals: snap.locals,
          ),
          'h_${kind.name}$rep',
        );
        for (final (what, d) in [('d1', d1), if (_restoreAgain && r == 0) ('again', again), ('ctl', ctl)]) {
          out({
            'n': label,
            'scenario': 'restore_prep',
            'view': view,
            'kind': kind.name,
            'rep': r,
            'what': what,
            ...await measure(d),
          });
          await frames(2);
          await sleep(300);
        }
      }
    }
    if (!_restoreCold.contains(label)) continue;
    // 冷算：新的执行器、空的缓存（同样的预算）
    final a = SyntheticSnapshotKind.a, b = SyntheticSnapshotKind.b;
    final variants = <(String, EditDocument Function(int r))>[
      ('d0', (r) => doc),
      ('a100', (r) => withHistoryRestore(doc, syntheticSnapshot(doc, a, 20 + vi * 3 + r), 'h_cold_a$r')),
      ('b100', (r) => withHistoryRestore(doc, syntheticSnapshot(doc, b, 20 + vi * 3 + r), 'h_cold_b$r')),
      if (view == 'fit') ...[
        ('a10', (r) => withHistoryRestore(doc, syntheticSnapshot(doc, a, 30 + r), 'h_cold_a10_$r', cover: 0.1)),
        ('b10', (r) => withHistoryRestore(doc, syntheticSnapshot(doc, b, 30 + r), 'h_cold_b10_$r', cover: 0.1)),
      ],
    ];
    for (var r = 0; r < 3; r++) {
      for (final (what, make) in variants) {
        final idle = await _waitRenderIdle();
        final fresh = TileCache(budgetBytes: cache.budgetBytes);
        try {
          final res = await _restoreRender(DocRenderExecutor(shaders, cache: fresh), make(r), src, lod, tiles);
          out({
            'n': label,
            'scenario': 'restore_cold',
            'view': view,
            'kind': what,
            'rep': r,
            ...res,
            'idleWaitMs': idle,
            'freshMB': _mb(fresh.bytes),
            'freshByKindTierMB': _byKindTier(_entriesOf(fresh).entries),
          });
        } finally {
          fresh.clear();
        }
        await frames(2);
        await sleep(300);
      }
    }
  }
  _viewer()?.$1.value = Matrix4.identity();
  await sleep(500);
}
