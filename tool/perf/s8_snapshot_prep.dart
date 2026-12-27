// Cold render of the snapshot child document (`"snapshotPrep": true`, instead of the usual
// scenarios).
//
// The current document is shown sharp and the cache is warm. With the executor and cache of the
// viewport it renders the snapshot child document (`snapshotSubDocument` of synthetic_doc.dart) in
// the visible area: in fit view `render()` of the base, at 1:1 the visible tiles in one batch
// (`renderTiles`). Each render records the time until the GPU is done (a pixel is read back), the
// entries and bytes added by kind, and how many of the earlier entries are evicted. Snapshots a / b
// / c run 3 times each, always from an idle viewport and scheduler.
//
// `"snapshotPrepCold": "0,500"` (default): for these N it also computes the current document and
// the child documents of snapshots a / b cold 3 times each, in the same view and tiles, with a new
// executor and an empty cache, for comparison.
part of 's8_perf_main.dart';

final bool _snapshotPrep = (_cfg['snapshotPrep'] as bool?) ?? false;
final Set<String> _snapshotPrepCold = ((_cfg['snapshotPrepCold'] as String?) ?? '0,500')
    .split(',')
    .where((e) => e.isNotEmpty)
    .toSet();

/// Current entries of the cache: image of the cache (by identity) → kind and nominal bytes.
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

/// Reads back the top left pixel of [image]. On Impeller toImage returns on submission, and only a
/// readback waits for the GPU.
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

/// Waits at most [timeoutMs] until viewport and scheduler are idle. Returns the wait in ms, or null
/// on timeout.
Future<int?> _waitRenderIdle({int timeoutMs = 30000}) {
  final vpn = c.read(viewportRenderProvider.notifier);
  final sched = c.read(renderSchedulerProvider);
  // ignore: invalid_use_of_visible_for_testing_member
  return waitFor(() => vpn.debugIdle && sched.debugActiveTasks == 0, timeoutMs: timeoutMs);
}

/// Renders [doc] with [ex] at output layer [lod], as a whole layer when [tiles] is null, otherwise
/// these tiles.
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
  // Entries that rendering a snapshot puts into the cache; later views do not count them as those
  // of the current document.
  final ours = Set<ui.Image>.identity();
  for (final (vi, view) in [(0, 'fit'), (1, '1to1')]) {
    final tv = _now();
    tc.value = view == 'fit' ? Matrix4.identity() : _zoomAbout(vp, _oneToOne());
    await frames(2);
    // Fit view has no tiles, as the base is the picture; at 1:1 wait until all visible tiles are up
    // to date.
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
    // For comparison: a new executor and an empty cache of the same budget; the current document
    // and the child documents of snapshots a / b run cold 3 times each.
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
