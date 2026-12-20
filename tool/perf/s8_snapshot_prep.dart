// 快照子文档冷算一遍（`"snapshotPrep": true` 时代替原来的场景）：当前文档清晰地显示着、缓存是热的时候，用视口的
// 执行器和缓存把快照子文档（synthetic_doc.dart 的 snapshotSubDocument）在可见区域上渲染一遍——适应窗口是基层的
// render()，1:1 是可见的 tile（renderTiles，整批一起交）。每次记到 GPU 做完的时间（最后读回一个像素）、缓存里按
// 种类多出来的条目和字节、开始时已在缓存里的条目被挤掉多少。快照 a / b / c 各 3 次，每次之前等视口和调度器都空闲。
// `"snapshotPrepCold": "0,500"`（默认）：这些 N 上另用一个新的执行器和空的缓存把当前文档、快照 a / b 的子文档在
// 同一个视图、同一组 tile 上各冷算 3 次（量完清空），作对照。
part of 's8_perf_main.dart';

final bool _snapshotPrep = (_cfg['snapshotPrep'] as bool?) ?? false;
final Set<String> _snapshotPrepCold = ((_cfg['snapshotPrepCold'] as String?) ?? '0,500')
    .split(',')
    .where((e) => e.isNotEmpty)
    .toSet();

/// 缓存里现在的条目：缓存自己的图（按对象认）→ 种类、名义字节数
Map<ui.Image, (CacheKind, int)> _cacheEntries(TileCache cache) {
  final m = Map<ui.Image, (CacheKind, int)>.identity();
  // ignore: invalid_use_of_visible_for_testing_member
  for (final (k, img) in cache.debugImages) {
    m[img] = (k, img.width * img.height * 4);
  }
  return m;
}

double _mb(int bytes) => _r(bytes / (1 << 20));

int _sumBytes(Iterable<(CacheKind, int)> v) => v.fold(0, (a, e) => a + e.$2);

Map<String, double> _mbByKind(Iterable<(CacheKind, int)> v) {
  final out = <String, int>{};
  for (final (k, b) in v) {
    out[k.name] = (out[k.name] ?? 0) + b;
  }
  return {for (final e in out.entries) e.key: _mb(e.value)};
}

Map<String, int> _countDelta(Map<CacheKind, int> now, Map<CacheKind, int> before) => {
  for (final k in CacheKind.values)
    if ((now[k] ?? 0) != (before[k] ?? 0)) k.name: (now[k] ?? 0) - (before[k] ?? 0),
};

/// 读回 [image] 左上角一个像素：Impeller 上 toImage 提交完就返回，读回才等到 GPU 做完
Future<void> _readOnePixel(ui.Image image) async {
  final rec = ui.PictureRecorder();
  ui.Canvas(rec).drawImageRect(image, const Rect.fromLTWH(0, 0, 1, 1), const Rect.fromLTWH(0, 0, 1, 1), Paint());
  final pic = rec.endRecording();
  final one = pic.toImageSync(1, 1);
  try {
    await one.toByteData();
  } finally {
    one.dispose();
    pic.dispose();
  }
}

/// 视口和调度器都没有在做的事；最多等 [timeoutMs]。返回等了多久（ms），没等到为 null
Future<int?> _waitRenderIdle({int timeoutMs = 30000}) {
  final vpn = c.read(viewportRenderProvider.notifier);
  final sched = c.read(renderSchedulerProvider);
  // ignore: invalid_use_of_visible_for_testing_member
  return waitFor(() => vpn.debugIdle && sched.debugActiveTasks == 0, timeoutMs: timeoutMs);
}

/// 用 [ex] 把 [doc] 在输出层 [lod] 上渲染一遍：[tiles] 为 null 时是整层，否则是这些 tile
Future<Map<String, Object?>> _renderOnce(
  DocRenderExecutor ex,
  EditDocument doc,
  ui.Image src,
  int lod,
  List<TileId>? tiles,
) async {
  final p0 = _passes.length;
  final t0 = _now();
  final req = DocRenderRequest(
    document: doc,
    purpose: DocPurpose.viewport,
    source: CanonicalSource(src, doc.source),
    outputLod: lod,
  );
  var submitUs = 0;
  final stats = TileBatchStats();
  if (tiles == null) {
    final r = await ex.render(req);
    submitUs = _now() - t0;
    try {
      await _readOnePixel(r.image);
    } finally {
      r.dispose();
    }
  } else {
    final images = <ui.Image>[];
    try {
      await ex.renderTiles(req, tiles, (_, img) => images.add(img), together: () => true, stats: stats);
      submitUs = _now() - t0;
      if (images.isNotEmpty) await _readOnePixel(images.last);
    } finally {
      for (final i in images) {
        i.dispose();
      }
    }
  }
  final us = _now() - t0;
  final ps = [
    for (final p in _passes.skip(p0))
      if (p.$1 != 'wait') p,
  ];
  return {
    'ms': _r(us / 1000),
    'submitMs': _r(submitUs / 1000),
    'passes': ps.where((p) => !p.$1.startsWith('strokes')).length,
    'strokePasses': ps.where((p) => p.$1.startsWith('strokes')).length,
    if (tiles != null) 'tilesRendered': stats.rendered,
    if (tiles != null) 'tileHits': stats.hits,
  };
}

Future<void> runSnapshotPrep(String label) async {
  final viewer = _viewer();
  final shaders = c.read(shaderRegistryProvider).value;
  if (viewer == null || shaders == null) {
    out({'n': label, 'scenario': 'snapshot_prep', 'error': 'viewer or shaders not ready'});
    return;
  }
  final (tc, vp) = viewer;
  final vpn = c.read(viewportRenderProvider.notifier);
  final cache = c.read(renderCacheProvider);
  // 快照的渲染放进缓存的条目：之后的视图里不算作当前文档的
  final ours = Set<ui.Image>.identity();
  for (final (vi, view) in [(0, 'fit'), (1, '1to1')]) {
    final tv = _now();
    tc.value = view == 'fit' ? Matrix4.identity() : _zoomAbout(vp, _oneToOne());
    await frames(2);
    // 适应窗口时没有 tile（基层就是画面）；1:1 时等可见的 tile 都是当前内容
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
      out({'n': label, 'scenario': 'snapshot_prep', 'view': view, 'error': 'no source'});
      continue;
    }
    final baseline = _cacheEntries(cache)..removeWhere((img, _) => ours.contains(img));
    out({
      'n': label,
      'event': 'snapshot_prep_view',
      'view': view,
      'lod': lod,
      'sharpMs': sharp == null ? null : sharpMs,
      'idleWaitMs': idleMs,
      'tiles': tiles?.length,
      'shownTiles': shownTiles,
      'src': '${src.width}x${src.height}',
      'cacheMB': _mb(cache.bytes),
      'budgetMB': _mb(cache.budgetBytes),
      'entries': cache.length,
      'baselineMB': _mb(_sumBytes(baseline.values)),
      'baselineByKindMB': _mbByKind(baseline.values),
      'timer1ms': await timerProbe(),
    });
    for (final kind in SyntheticSnapshotKind.values) {
      for (var r = 0; r < 3; r++) {
        final rep = vi * 3 + r;
        final sub = snapshotSubDocument(doc, syntheticSnapshot(doc, kind, rep), '${kind.name}$rep');
        final idle = await _waitRenderIdle();
        final before = _cacheEntries(cache);
        final h0 = Map.of(cache.hits), m0 = Map.of(cache.misses), p0 = Map.of(cache.puts);
        final ev0 = cache.evictions;
        final res = await _renderOnce(ex, sub, src, lod, tiles);
        // ignore: invalid_use_of_visible_for_testing_member
        final idleAfter = vpn.debugIdle && c.read(renderSchedulerProvider).debugActiveTasks == 0;
        final after = _cacheEntries(cache);
        final added = [
          for (final e in after.entries)
            if (!before.containsKey(e.key)) e.value,
        ];
        ours.addAll([
          for (final k in after.keys)
            if (!before.containsKey(k)) k,
        ]);
        final gone = [
          for (final e in before.entries)
            if (!after.containsKey(e.key)) e,
        ];
        final goneCur = [
          for (final e in gone)
            if (baseline.containsKey(e.key)) e.value,
        ];
        final goneOurs = [
          for (final e in gone)
            if (!baseline.containsKey(e.key)) e.value,
        ];
        final curLeft = [
          for (final e in baseline.entries)
            if (after.containsKey(e.key)) e.value,
        ];
        out({
          'n': label,
          'scenario': 'snapshot_prep',
          'view': view,
          'kind': kind.name,
          'rep': r,
          ...res,
          'idleWaitMs': idle,
          'idleAfter': idleAfter,
          'addedMB': _mb(_sumBytes(added)),
          'addedEntries': added.length,
          'addedByKindMB': _mbByKind(added),
          'evictedCurMB': _mb(_sumBytes(goneCur)),
          'evictedCurEntries': goneCur.length,
          'evictedCurByKindMB': _mbByKind(goneCur),
          'evictedOursMB': _mb(_sumBytes(goneOurs)),
          'evictedOursEntries': goneOurs.length,
          'curLeftMB': _mb(_sumBytes(curLeft)),
          'curLeftEntries': curLeft.length,
          'evictions': cache.evictions - ev0,
          'hits': _countDelta(cache.hits, h0),
          'misses': _countDelta(cache.misses, m0),
          'puts': _countDelta(cache.puts, p0),
          'cacheMB': _mb(cache.bytes),
          'budgetMB': _mb(cache.budgetBytes),
        });
        await frames(2);
        await sleep(300);
      }
    }
    if (!_snapshotPrepCold.contains(label)) continue;
    // 对照：新的执行器、空的缓存（同样的预算），当前文档和快照 a / b 的子文档各冷算 3 次
    for (final what in ['cur', 'a', 'b']) {
      for (var r = 0; r < 3; r++) {
        final d = switch (what) {
          'cur' => doc,
          'a' => snapshotSubDocument(doc, syntheticSnapshot(doc, SyntheticSnapshotKind.a, 6 + vi * 3 + r), 'cold$r'),
          _ => snapshotSubDocument(doc, syntheticSnapshot(doc, SyntheticSnapshotKind.b, 6 + vi * 3 + r), 'cold$r'),
        };
        final idle = await _waitRenderIdle();
        final fresh = TileCache(budgetBytes: cache.budgetBytes);
        try {
          final res = await _renderOnce(DocRenderExecutor(shaders, cache: fresh), d, src, lod, tiles);
          out({
            'n': label,
            'scenario': 'snapshot_cold',
            'view': view,
            'kind': what,
            'rep': r,
            ...res,
            'idleWaitMs': idle,
            'freshMB': _mb(fresh.bytes),
            'freshByKindMB': _mbByKind(_cacheEntries(fresh).values),
          });
        } finally {
          fresh.clear();
        }
        await frames(2);
        await sleep(300);
      }
    }
  }
  tc.value = Matrix4.identity();
  await sleep(500);
}
