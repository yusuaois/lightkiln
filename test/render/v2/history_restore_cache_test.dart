// Cache classes and reuse for history restore. Also runs on devices (cache group of the device
// suite):
//   flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=cache
//
// Classes:
// - New intermediates of the snapshot subgraph are stored as bulk, the snapshot picture with the
//   class of the request. Entries shared with the current document keep their class, and documents
//   without history restore are not affected.
// - A snapshot picture stored by a transient render becomes normal once a final render takes it.
// - When a final tile is taken, or touched while shown, the snapshot picture it reads counts as
//   just used too, including the nested one.
// - Snapshot pictures carry a position: those outside the viewport are evicted first.
// - The prefetch ring stores only final tiles, no snapshot pictures or intermediates of the
//   subgraph.
// - prewarmIntermediates for the coarser level includes the snapshot picture, so later transient
//   requests compute nothing in the subgraph; when it is evicted, those tiles are prepared again.
// - Source uploaded by region: new regions read by the subgraph are bulk and do not count toward
//   the share of the current document (1/8 of the budget) until it takes them.
//
// The subgraph works on rectangles smaller than the outer one (bounds of the mask, cells of the
// grid). When the keys of warp results and coverage on the same rectangle match those of the
// current document, they are cut from its whole-layer entries, bit-identical to rendering without a
// cache. The cases are snapshots that differ in develop, in denoise and in strokes, containing
// entries missing from the cache, and nested snapshots. Comparing keys leaves the keyer of the
// current document unchanged.
//
// Child executions are created on demand, one per snapshot: none for tiles whose mask is 0 or whose
// snapshot picture is cached. Tiles after a whole-layer render cut the snapshot picture from it. A
// LUT file reloaded with new content that only the snapshot uses does not reuse old entries.
//
// Brushes with a color gate in the snapshot: after a develop change of the current document, no
// child execution is created and the layer with the reference colors is read back once. Cached
// matches cold, tiles match the whole image, export matches preview. The switch is in the signature
// of the snapshot graph, the denoise method of that layer in the signature of the keys, and
// rendering that layer for prefetch yields too.

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/test_lut.dart';

const int _w = 768, _h = 512;
const _snap = NodeId('h_c'), _early = NodeId('h_e'), _restore = NodeId('l_c');

BrushComponent _brush(String id, List<Vec2> pts, {double radius = 60}) =>
    BrushComponent(id: NodeId(id), strokes: [strokeOf('s_$id', pts, radius: radius)]);

final RetouchStack _clone = EditDocument(source: sourceOf(_w, _h))
    .appendRetouchStroke(
      RetouchStroke(
        stroke: strokeOf('s_clone', const [Vec2(300, 200), Vec2(380, 240)], radius: 30, hardness: 0.7),
        toolId: 'clone',
        toolVersion: 1,
        data: const OffsetToolData(Vec2(140, 40)),
      ),
      newLayerId: const NodeId('r_clone'),
    )
    .retouch;

/// Current document: develop, one clone stroke and a history restore whose brush covers a large
/// area in the middle. The snapshot has its own develop parameters, the same clone stroke and a
/// parametric local adjustment.
///
/// [denoise] adds denoise to the snapshot, so that the retouched result and warp are not shared
/// with the current document. [nested] adds a history restore of an earlier snapshot to the
/// snapshot. With [restore] false that local adjustment is parametric with the same mask, for
/// comparison with entries of the current document itself.
EditDocument _doc({bool denoise = false, bool nested = false, bool restore = true}) {
  final comps = [_brush('c_r', const [Vec2(120, 150), Vec2(650, 380)], radius: 110)];
  return EditDocument(
    source: sourceOf(_w, _h),
    develop: const DevelopParams(exposure: 0.3),
    retouch: _clone,
    locals: [
      restore
          ? LocalAdjustment(id: _restore, components: comps, effect: const HistoryRestoreEffect(_snap))
          : localOf(_restore.value, comps, const {'exposure': 0.5}),
    ],
    snapshots: {
      _snap: HistorySnapshot(
        label: 'c',
        at: DateTime.utc(2026, 3, 1),
        fromRevision: 2,
        develop: DevelopParams(exposure: -0.8, contrast: 30, denoiseLuma: denoise ? 30 : 0),
        retouch: _clone,
        locals: [
          localOf('l_s', [_brush('c_s', const [Vec2(60, 260), Vec2(700, 240)], radius: 50)], const {'saturation': 60}),
          if (nested)
            LocalAdjustment(
              id: const NodeId('l_n'),
              components: [_brush('c_n', const [Vec2(100, 100), Vec2(700, 420)], radius: 130)],
              effect: const HistoryRestoreEffect(_early),
            ),
        ],
      ),
      if (nested)
        _early: HistorySnapshot(
          label: 'e',
          at: DateTime.utc(2026, 1, 1),
          fromRevision: 1,
          develop: const DevelopParams(exposure: -1.5, saturation: -40),
        ),
    },
  );
}

const _hist = NodeId('h_s'), _histLocal = NodeId('l_h');

/// Mask of 1 in the whole picture: a linear gradient entirely to the left of it.
const _everywhere = LinearGradientComponent(
  id: NodeId('c_all'),
  start: Vec2(-600, _h / 2),
  end: Vec2(-300, _h / 2),
);

/// A circle in the middle of the layer.
const _circle = RadialGradientComponent(id: NodeId('c_circle'), center: Vec2(_w / 2, _h / 2), rx: 80, ry: 80);

/// Kinds of the intermediates that the subgraph adds to the cache.
const _intermediates = {
  CacheKind.warped,
  CacheKind.mask,
  CacheKind.coverage,
  CacheKind.patch,
  CacheKind.membrane,
  CacheKind.retouched,
  CacheKind.denoised,
  CacheKind.sourceLevel,
};

RetouchStroke _cloneStroke(String id, List<Vec2> pts, Vec2 offset, {double radius = 30}) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: radius, hardness: 0.7),
  toolId: 'clone',
  toolVersion: 1,
  data: OffsetToolData(offset),
);

/// Document with non-identity geometry: develop, two clone strokes and a parametric local
/// adjustment with two brush strokes.
///
/// [restore] adds a history restore with the mask [mask] of the snapshot [kind]: a differs only in
/// develop, b also has denoise, c lacks the second clone stroke and the second stroke of the brush
/// component. [nested] adds a history restore of an earlier snapshot to the snapshot. With [first]
/// the history restore comes before the parametric local adjustment.
EditDocument _sharing(
  String kind,
  MaskComponent mask, {
  bool restore = true,
  bool nested = false,
  bool first = false,
}) {
  final src = sourceOf(_w, _h);
  RetouchStack retouch(bool both) {
    var d = EditDocument(source: src).appendRetouchStroke(
      _cloneStroke('s_k1', const [Vec2(300, 200), Vec2(380, 240)], const Vec2(140, 40)),
      newLayerId: const NodeId('r_clone'),
    );
    if (both) {
      d = d.appendRetouchStroke(
        _cloneStroke('s_k2', const [Vec2(620, 400), Vec2(660, 420)], const Vec2(-90, -60), radius: 20),
      );
    }
    return d.retouch;
  }

  LocalAdjustment own(bool both) => localOf('l_p', [
    BrushComponent(
      id: const NodeId('c_p'),
      strokes: [
        strokeOf('s_p1', const [Vec2(60, 260), Vec2(700, 240)], radius: 50),
        if (both) strokeOf('s_p2', const [Vec2(100, 200), Vec2(140, 220)], radius: 25),
      ],
    ),
  ], const {'saturation': 60});
  final history = LocalAdjustment(id: _histLocal, components: [mask], effect: const HistoryRestoreEffect(_hist));
  final all = kind != 'c';
  return EditDocument(
    source: src,
    develop: const DevelopParams(exposure: 0.3),
    geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 2)),
    retouch: retouch(true),
    locals: [if (restore && first) history, own(true), if (restore && !first) history],
    snapshots: {
      _hist: HistorySnapshot(
        label: 's',
        at: DateTime.utc(2026, 3, 1),
        fromRevision: 2,
        develop: DevelopParams(exposure: -0.2, denoiseLuma: kind == 'b' ? 30 : 0),
        retouch: retouch(all),
        locals: [
          own(all),
          if (nested)
            LocalAdjustment(
              id: const NodeId('l_n'),
              components: [_brush('c_n', const [Vec2(100, 100), Vec2(700, 420)], radius: 130)],
              effect: const HistoryRestoreEffect(_early),
            ),
        ],
      ),
      if (nested)
        _early: HistorySnapshot(
          label: 'e',
          at: DateTime.utc(2026, 1, 1),
          fromRevision: 1,
          develop: const DevelopParams(exposure: -1.5, saturation: -40),
        ),
    },
  );
}

int _differing(Uint8List a, Uint8List b) {
  expect(a.length, b.length);
  var n = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) n++;
  }
  return n;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 4);
    source = CanonicalSource(image, sourceOf(_w, _h));
  });

  setUp(() {
    TileLayer.debugTileEdge = 160;
    TileLayer.debugSingleTileMaxEdge = 256;
  });

  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    DocRenderExecutor.debugHistoryCropCell = null;
    DocRenderExecutor.debugSplitSnapshot = null;
    DocRenderExecutor.debugDocMemo = true;
  });

  tearDownAll(() => image.dispose());

  DocRenderRequest request(EditDocument d, {int lod = 0, bool transient = false, bool prefetch = false}) =>
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: source,
        outputLod: lod,
        transient: transient,
        prefetch: prefetch,
      );

  Future<void> tiles(DocRenderExecutor ex, EditDocument d, Iterable<TileId> ids, {int lod = 0, bool transient = false}) async {
    final images = <ui.Image>[];
    await ex.renderTiles(request(d, lod: lod, transient: transient), ids, (_, img) => images.add(img));
    for (final img in images) {
      img.dispose();
    }
  }

  List<TileId> layerTiles(EditDocument d, {int lod = 0}) =>
      DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod).tiles.toList();

  TileCache cacheOf() => TileCache(availableMemory: () => null);

  List<CachePriority> snapshotTiers(TileCache c) => c.prioritiesOf(CacheKind.snapshot);

  test('① 子图新放的中间结果按 bulk 存，快照的画面照这次请求的档；与当前文档共用的条目档不变', () async {
    for (final denoise in [false, true]) {
      final ids = layerTiles(_doc());
      // Entries of the current document itself: render the same tiles with that local adjustment
      // replaced by a parametric one with the same mask.
      final control = cacheOf();
      await tiles(DocRenderExecutor(shaders, cache: control), _doc(denoise: denoise, restore: false), ids);
      final own = {for (final e in control.debugEntries) (e.kind, e.key): e.priority};
      for (final e in control.debugEntries) {
        if (e.kind == CacheKind.coverage || e.kind == CacheKind.sourceLevel) continue;
        expect(e.priority, CachePriority.normal, reason: '没有恢复历史画面的文档：${e.kind} 照旧是 normal');
      }
      final cache = cacheOf();
      await tiles(DocRenderExecutor(shaders, cache: cache), _doc(denoise: denoise), ids);
      var fromSub = 0;
      for (final e in cache.debugEntries) {
        final mine = own[(e.kind, e.key)];
        final why = '${e.kind}（快照带降噪：$denoise）';
        if (mine != null) {
          expect(e.priority, mine, reason: '与当前文档共用的 $why 档不变');
        } else if (e.kind == CacheKind.finalTile || e.kind == CacheKind.snapshot) {
          expect(e.priority, CachePriority.normal, reason: why);
        } else if (e.kind != CacheKind.sourceLevel) {
          // Owned by the subgraph: warp results, masks, coverage, patches and membranes of the
          // retouch, retouched results, denoised regions.
          expect(e.priority, CachePriority.bulk, reason: '子图新放的 $why');
          fromSub++;
        }
      }
      expect(fromSub, greaterThan(0));
      expect(snapshotTiers(cache), isNotEmpty);
      if (denoise) {
        expect(
          cache.debugEntries.where((e) => e.kind == CacheKind.warped && e.priority == CachePriority.bulk),
          isNotEmpty,
          reason: '快照带降噪时子图的 warp 结果是它自己的',
        );
      }
      control.clear();
      cache.clear();
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('② 拖动途中存的快照的画面被正式的渲染取用之后是 normal', () async {
    final d = _doc();
    final ids = layerTiles(d);
    final cache = cacheOf();
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    await tiles(ex, d, ids, transient: true);
    expect(snapshotTiers(cache), isNotEmpty);
    expect(snapshotTiers(cache), everyElement(CachePriority.transient));
    // Release: the exposure has its final value, the keys of the final tiles change and the
    // snapshot picture comes from the cache.
    final rects = ex.debugSnapshotRects;
    await tiles(ex, d.copyWith(develop: d.develop.copyWith(exposure: 0.7)), ids);
    expect(ex.debugSnapshotRects, rects, reason: '快照的画面从缓存取');
    expect(snapshotTiers(cache), everyElement(CachePriority.normal));
  }, timeout: const Timeout(Duration(minutes: 10)));

  for (final nested in [false, true]) {
    test('③ 最终 tile 被取用、显示着的被 touch：它读的那一块快照的画面也记为刚用过${nested ? '（嵌套：连同里层的）' : ''}', () async {
      final d = _doc(nested: nested);
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      final ids = layer.tiles.toList();
      final cache = cacheOf();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      await tiles(ex, d, ids);
      final finals = await ex.tileKeys(request(d), ids);
      // A tile with a snapshot picture: its region is exactly that tile (two regions when nested,
      // the outer one and the inner one it reads).
      List<({int key, int lastUse})> regionsAt(TileId id) {
        final r = layer.rectOf(id);
        final at = ui.Rect.fromLTRB(r.left * 1.0, r.top * 1.0, r.right * 1.0, r.bottom * 1.0);
        return [
          for (final e in cache.debugEntries)
            if (e.kind == CacheKind.snapshot && e.at == at) (key: e.key, lastUse: e.lastUse),
        ];
      }

      final restored = [for (final id in ids) if (regionsAt(id).isNotEmpty) id];
      expect(restored.length, greaterThan(1));
      if (nested) expect(restored.where((id) => regionsAt(id).length == 2), isNotEmpty);
      // Other work advances the clock.
      await tiles(ex, _doc(restore: false), ids);
      int lastUseOfFinal(TileId id) =>
          cache.debugEntries.firstWhere((e) => e.kind == CacheKind.finalTile && e.key == finals[id]).lastUse;

      // A shown tile is touched.
      final shown = restored.first;
      final others = {for (final id in restored.skip(1)) id: regionsAt(id)};
      cache.touch(CacheKind.finalTile, finals[shown]!, keep: CachePriority.normal);
      final t = lastUseOfFinal(shown);
      expect(regionsAt(shown).map((r) => r.lastUse), everyElement(t));
      for (final e in others.entries) {
        expect(regionsAt(e.key), e.value, reason: '别的 tile 读的那几块不动');
      }
      // Render the tiles once more: all final tiles are hits and every snapshot picture is
      // refreshed with them.
      final rects = ex.debugSnapshotRects;
      await tiles(ex, d, ids);
      expect(ex.debugSnapshotRects, rects);
      for (final id in restored) {
        expect(regionsAt(id).map((r) => r.lastUse), everyElement(lastUseOfFinal(id)), reason: '$id');
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  test('④ 快照的画面带位置：视口外的先于视口里的淘汰', () async {
    final d = _doc();
    final ids = layerTiles(d);
    final cache = cacheOf();
    addTearDown(cache.clear);
    await tiles(DocRenderExecutor(shaders, cache: cache), d, ids);
    final regions = [for (final e in cache.debugEntries) if (e.kind == CacheKind.snapshot) e];
    expect(regions.every((e) => e.at != null), isTrue);
    const focus = ui.Rect.fromLTRB(0, 0, _w / 3, _h * 1.0);
    cache.setFocus(focus);
    bool near(ui.Rect at) =>
        !(at.left > focus.right || focus.left > at.right || at.top > focus.bottom || focus.top > at.bottom);
    final nearKeys = {for (final e in regions) if (near(e.at!)) e.key};
    final farKeys = {for (final e in regions) if (!near(e.at!)) e.key};
    expect(nearKeys, isNotEmpty);
    expect(farKeys, isNotEmpty);
    // Evict one by one: when the first region inside the viewport goes, all those outside must be
    // gone.
    var evictedNear = false;
    while (cache.length > 0 && !evictedNear) {
      cache.trimTo(cache.bytes - 1);
      final left = {for (final e in cache.debugEntries) if (e.kind == CacheKind.snapshot) e.key};
      if (nearKeys.any((k) => !left.contains(k))) {
        evictedNear = true;
        expect(farKeys.where(left.contains), isEmpty, reason: '视口外的快照的画面先淘汰');
      }
    }
    expect(evictedNear, isTrue);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('⑤ 预加载的一圈只存最终 tile：快照的画面、子图的中间结果都不存', () async {
    final ids = layerTiles(_doc());
    final seen = ids.take(ids.length ~/ 2).toList(), ahead = ids.skip(ids.length ~/ 2).toList();
    // For comparison: the entries that a document without history restore adds itself in the same
    // two steps.
    final control = cacheOf();
    addTearDown(control.clear);
    final cx = DocRenderExecutor(shaders, cache: control);
    await tiles(cx, _doc(denoise: true, restore: false), seen);
    await cx.prefetchTiles(request(_doc(denoise: true, restore: false), prefetch: true), ahead);
    final own = {for (final e in control.debugEntries) (e.kind, e.key)};

    final d = _doc(denoise: true);
    final cache = cacheOf();
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    await tiles(ex, d, seen);
    final before = {for (final e in cache.debugEntries) (e.kind, e.key)};
    final rects = ex.debugSnapshotRects;
    expect(await ex.prefetchTiles(request(d, prefetch: true), ahead), ahead.length);
    expect(ex.debugSnapshotRects, greaterThan(rects), reason: '预加载的 tile 里有恢复到的');
    var finals = 0;
    for (final e in cache.debugEntries) {
      if (before.contains((e.kind, e.key))) continue;
      if (e.kind == CacheKind.finalTile) {
        expect(e.priority, CachePriority.prefetch);
        finals++;
      } else {
        expect(own.contains((e.kind, e.key)), isTrue, reason: '预加载新放的 ${e.kind} 不是当前文档自己的');
      }
    }
    expect(finals, ahead.length);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('⑥ 粗一层的备料带上快照的画面；之后拖动途中的请求子图一个矩形都不算；快照的画面被挤掉时重新备', () async {
    final d = _doc(denoise: true);
    const lod = 1;
    final ids = layerTiles(d, lod: lod);
    final cache = cacheOf();
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final drag = request(d, lod: lod, transient: true);
    final warmed = await ex.prewarmIntermediates(drag, ids);
    expect(warmed.rendered, ids.length);
    final snaps = {for (final k in warmed.keys) if (k.$1 == CacheKind.snapshot) k.$2};
    expect(snaps, isNotEmpty);
    for (final k in snaps) {
      expect(cache.contains(CacheKind.snapshot, k), isTrue);
    }
    expect(snapshotTiers(cache), everyElement(CachePriority.normal), reason: '备料照普通条目存');
    // Transient (the current exposure is changing): the snapshot picture comes from the cache.
    final rects = ex.debugSnapshotRects;
    await tiles(ex, d.copyWith(develop: d.develop.copyWith(exposure: 0.8)), ids, lod: lod, transient: true);
    expect(ex.debugSnapshotRects, rects);
    // Everything is ready: preparing again draws nothing and still returns the keys of the snapshot
    // pictures.
    final again = await ex.prewarmIntermediates(drag, ids);
    expect(again.rendered, 0);
    expect({for (final k in again.keys) if (k.$1 == CacheKind.snapshot) k.$2}, snaps);
    // The snapshot pictures are evicted: tiles that read them are prepared again.
    cache.clearKind(CacheKind.snapshot);
    final refilled = await ex.prewarmIntermediates(drag, ids);
    expect(refilled.rendered, greaterThan(0));
    expect(refilled.rendered, lessThanOrEqualTo(ids.length));
    expect(ex.debugSnapshotRects, greaterThan(rects));
    expect(snapshotTiers(cache), isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('⑦ 快照子图读到的新的源图区域是 bulk、不占当前文档那一份；当前文档取用之后才算进去', () async {
    // A wide image with its source uploaded by region (small image + full-size pixels). The
    // snapshot has denoise, so the subgraph needs a larger range of the source than the current
    // document.
    const w = 1536, h = 512;
    final full = await photoLikeSource(w, h, sensorNoise: 4);
    final px = await sourcePixelsOf(full);
    final l1 = await pyramidDown(shaders, full, layer: const TileRect(0, 0, w, h));
    final l2 = await pyramidDown(shaders, l1, layer: const TileRect(0, 0, w ~/ 2, h ~/ 2));
    l1.dispose();
    full.dispose();
    addTearDown(() {
      l2.dispose();
      px.release();
    });
    final src = CanonicalSource(l2, sourceOf(w, h), pixels: px);
    final d = EditDocument(
      source: sourceOf(w, h),
      develop: const DevelopParams(exposure: 0.3),
      locals: [
        LocalAdjustment(
          id: _restore,
          components: [_brush('c_r', const [Vec2(950, 250), Vec2(1400, 250)], radius: 150)],
          effect: const HistoryRestoreEffect(_snap),
        ),
      ],
      snapshots: {
        _snap: HistorySnapshot(
          label: 'c',
          at: DateTime.utc(2026, 3, 1),
          fromRevision: 2,
          develop: const DevelopParams(exposure: -0.8, denoiseLuma: 30),
        ),
      },
    );
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
    TileId at(int left, int top) => layer.tiles.firstWhere((id) {
      final r = layer.rectOf(id);
      return r.left == left && r.top == top;
    });
    // A source region of 1024×512 is 2 MB: the share of the current document (1/8 of the budget)
    // holds one region, not two.
    final cache = TileCache(budgetBytes: 24 << 20, availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    Future<void> one(TileId id) async {
      final images = <ui.Image>[];
      await ex.renderTiles(
        DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: src, outputLod: 0),
        [id],
        (_, img) => images.add(img),
      );
      for (final img in images) {
        img.dispose();
      }
    }

    Map<int, ({CachePriority priority, TileRect region, bool forSnapshot})> regions() => {
      for (final e in cache.debugEntries)
        if (e.kind == CacheKind.sourceLevel && e.region != null)
          e.key: (priority: e.priority, region: e.region!, forSnapshot: e.forSnapshot),
    };

    // The mask is 0 everywhere in this tile, so only the current document reads the source, across
    // the line at 512, from the region [0, 1024).
    await one(at(480, 0));
    expect(ex.debugSnapshotRects, 0);
    final mine = regions().keys.single;
    expect(regions()[mine]!.region, const TileRect(0, 0, 1024, 512));
    // A restored tile: the current document reads inside that region. Denoise in the subgraph
    // crosses 1024 and reads a new region, which does not contain the first one.
    await one(at(800, 160));
    expect(ex.debugSnapshotRects, greaterThan(0));
    var now = regions();
    final sub = now.keys.where((k) => k != mine).toList();
    expect(sub, hasLength(1), reason: '${[for (final r in now.values) r.region]}');
    expect(now[mine]!.region, const TileRect(0, 0, 1024, 512));
    expect(now[sub.single]!.region.contains(now[mine]!.region), isFalse);
    expect(now[sub.single]!.forSnapshot, isTrue);
    expect(now[sub.single]!.priority, CachePriority.bulk);
    expect(now[mine]!.forSnapshot, isFalse);
    expect(now[mine]!.priority, CachePriority.normal, reason: '当前文档的那一块仍在那一份里');
    // What the current document needs is only in the region of the subgraph. Once taken, that
    // region counts as its own and most recently used, and the older region no longer fits into the
    // share.
    await one(at(1120, 160));
    now = regions();
    expect(now.keys.toSet(), {mine, sub.single});
    expect(now[sub.single]!.forSnapshot, isFalse);
    expect(now[sub.single]!.priority, CachePriority.normal);
    expect(now[mine]!.priority, CachePriority.bulk);
  }, timeout: const Timeout(Duration(minutes: 10)));

  group('子图在比最外层小的矩形上：键相同的 warp 结果、组件覆盖率从最外层包住它的条目裁', () {
    const tenMinutes = Timeout(Duration(minutes: 10));

    Future<Uint8List> whole(DocRenderExecutor ex, EditDocument d) async {
      final r = await ex.render(request(d));
      try {
        return (await r.image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      } finally {
        r.dispose();
      }
    }

    /// With one executor, renders the whole layer of [d0] (if given) and then of [d1]. Returns how
    /// often each node kind ran the second time and which kinds of entries it added.
    ///
    /// The second result must match, bit for bit, a render without cache that computes the snapshot
    /// picture for the whole layer at once.
    Future<({DocRenderExecutor ex, int Function(DocNodeKind) ran, Set<CacheKind> added})> second(
      EditDocument? d0,
      EditDocument d1, {
      TileCache? cache,
    }) async {
      final c = cache ?? cacheOf();
      addTearDown(c.clear);
      final ex = DocRenderExecutor(shaders, cache: c);
      if (d0 != null) await whole(ex, d0);
      final had = {for (final e in c.debugEntries) (e.kind, e.key)};
      final runs = Map.of(ex.debugNodeRuns);
      final got = await whole(ex, d1);
      final added = {
        for (final e in c.debugEntries)
          if (!had.contains((e.kind, e.key))) e.kind,
      };
      final cell = DocRenderExecutor.debugHistoryCropCell, split = DocRenderExecutor.debugSplitSnapshot;
      DocRenderExecutor.debugHistoryCropCell = 1 << 20;
      DocRenderExecutor.debugSplitSnapshot = false;
      final cold = await whole(DocRenderExecutor(shaders), d1);
      DocRenderExecutor.debugHistoryCropCell = cell;
      DocRenderExecutor.debugSplitSnapshot = split;
      expect(_differing(got, cold), 0, reason: '与不经过缓存的渲染逐位相同');
      return (ex: ex, ran: (DocNodeKind k) => ex.debugRunsOf(k) - (runs[k] ?? 0), added: added);
    }

    test('⑧ 只差调色的快照、蒙版是层中间的一个圆：子图不跑 warp、不算覆盖率，不放新的中间结果', () async {
      DocRenderExecutor.debugHistoryCropCell = 64;
      DocRenderExecutor.debugSplitSnapshot = false;
      final r = await second(_sharing('a', _circle, restore: false), _sharing('a', _circle));
      expect(r.ex.debugSnapshotRects, 1);
      final region = r.ex.cache!.sizesOf(CacheKind.snapshot).single;
      expect(region.width * region.height, lessThan(_w * _h ~/ 2), reason: '快照的画面只在圆的外包上算');
      expect(r.ran(DocNodeKind.geometryWarp), 0);
      expect(r.ran(DocNodeKind.coverageWarp), 0);
      expect(r.ex.debugSnapshotCrops, 2, reason: 'warp 的结果和那个画笔组件的覆盖率');
      expect(r.added.intersection(_intermediates), isEmpty);
    }, timeout: tenMinutes);

    test('⑨ 只差调色的快照、蒙版盖满、按格子算：每一格都不跑 warp、不算覆盖率', () async {
      DocRenderExecutor.debugHistoryCropCell = 128;
      DocRenderExecutor.debugSplitSnapshot = true;
      final r = await second(_sharing('a', _everywhere, restore: false), _sharing('a', _everywhere));
      expect(r.ex.debugSnapshotSplits, 1);
      expect(r.ex.debugSnapshotRects, greaterThan(4));
      expect(r.ran(DocNodeKind.geometryWarp), 0);
      expect(r.ran(DocNodeKind.coverageWarp), 0);
      expect(r.ex.debugSnapshotCrops, greaterThan(r.ex.debugSnapshotRects), reason: '每一格的 warp 结果，加上覆盖率');
      expect(r.added.intersection(_intermediates), isEmpty);
    }, timeout: tenMinutes);

    test('⑩ 快照的降噪与当前不同：warp 的结果是子图自己的，组件覆盖率照裁', () async {
      DocRenderExecutor.debugHistoryCropCell = 64;
      DocRenderExecutor.debugSplitSnapshot = false;
      final r = await second(_sharing('b', _circle, restore: false), _sharing('b', _circle));
      expect(r.ran(DocNodeKind.geometryWarp), 1);
      expect(r.ran(DocNodeKind.coverageWarp), 0);
      expect(r.ex.debugSnapshotCrops, 1);
      expect(r.added, contains(CacheKind.warped));
      expect(r.added, isNot(contains(CacheKind.mask)));
      expect(r.added, isNot(contains(CacheKind.coverage)));
    }, timeout: tenMinutes);

    test('⑪ 快照少一笔仿制和一笔画笔、按格子算：碰到它们的格子照算，别的格子裁', () async {
      DocRenderExecutor.debugHistoryCropCell = 128;
      DocRenderExecutor.debugSplitSnapshot = true;
      final r = await second(_sharing('c', _everywhere, restore: false), _sharing('c', _everywhere));
      final cells = r.ex.debugSnapshotRects;
      expect(cells, greaterThan(8));
      expect(r.ran(DocNodeKind.geometryWarp), inExclusiveRange(0, cells ~/ 2));
      expect(r.ran(DocNodeKind.coverageWarp), inExclusiveRange(0, cells ~/ 2));
      expect(r.ex.debugSnapshotCrops, greaterThan(cells));
    }, timeout: tenMinutes);

    test('⑫ 包住它的条目不在缓存里：照算', () async {
      DocRenderExecutor.debugHistoryCropCell = 64;
      DocRenderExecutor.debugSplitSnapshot = false;
      // The history restore comes first: when it runs, the outer graph has not yet computed the
      // coverage of the local adjustment after it.
      final r = await second(null, _sharing('a', _circle, first: true));
      expect(r.ran(DocNodeKind.geometryWarp), 1, reason: '只有最外层的');
      expect(r.ran(DocNodeKind.coverageWarp), 2, reason: '最外层的和子图的');
      expect(r.ex.debugSnapshotCrops, 1);
      // A cache that cannot store anything.
      final none = await second(
        null,
        _sharing('a', _circle),
        cache: TileCache(budgetBytes: 1, availableMemory: () => null),
      );
      expect(none.ran(DocNodeKind.geometryWarp), 2);
      expect(none.ran(DocNodeKind.coverageWarp), 2);
      expect(none.ex.debugSnapshotCrops, 0);
    }, timeout: tenMinutes);

    test('⑬ 快照里还有恢复历史画面、按格子算', () async {
      DocRenderExecutor.debugHistoryCropCell = 128;
      DocRenderExecutor.debugSplitSnapshot = true;
      final r = await second(
        _sharing('a', _everywhere, restore: false, nested: true),
        _sharing('a', _everywhere, nested: true),
      );
      // The inner snapshot has no retouch: in cells that no retouch unit touches, its warp result
      // also matches that of the current document.
      expect(r.ran(DocNodeKind.geometryWarp), inExclusiveRange(0, r.ex.debugSnapshotRects ~/ 4));
      expect(r.ex.debugSnapshotCrops, greaterThan(r.ex.debugSnapshotRects));
    }, timeout: tenMinutes);

    test('⑭ 比键不动当前文档的计算器记着的东西：之后它按 tile 的键与新建的计算器算的相同', () async {
      // Cells aligned with tiles, so the rectangles computed by the subgraph are tiles of the
      // current document.
      DocRenderExecutor.debugHistoryCropCell = 160;
      DocRenderExecutor.debugSplitSnapshot = true;
      // The history restore comes first and the cache is empty: the subgraph compares keys for the
      // coverage of that component and finds nothing to cut from.
      final d1 = _sharing('c', _everywhere, first: true);
      final r = await second(null, d1);
      final ids = layerTiles(d1);
      final memo = r.ex.debugKeys(request(d1), tiles: ids);
      DocRenderExecutor.debugDocMemo = false;
      final fresh = DocRenderExecutor(shaders).debugKeys(request(d1), tiles: ids);
      expect(memo.keys.where((k) => k.startsWith('covO:')), isNotEmpty);
      expect(memo, fresh);
    }, timeout: tenMinutes);

    test('⑯ 先整层渲染、再用同一个执行器按 tile 渲染：快照的画面从存下的那一块裁，tile ≡ 冷渲染', () async {
      DocRenderExecutor.debugHistoryCropCell = 64;
      DocRenderExecutor.debugSplitSnapshot = false;
      final d = _sharing('b', _circle);
      expect(d.chain.resamples, isTrue);
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
      Future<Map<TileId, Uint8List>> byTile(DocRenderExecutor ex) async {
        final images = <TileId, ui.Image>{};
        await ex.renderTiles(request(d), layer.tiles, (id, img) => images[id] = img);
        final out = <TileId, Uint8List>{};
        for (final e in images.entries) {
          out[e.key] = (await e.value.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
          e.value.dispose();
        }
        return out;
      }

      final cache = cacheOf();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      await whole(ex, d);
      final stored = cache.debugEntries.where((e) => e.kind == CacheKind.snapshot).single.region!;
      expect(stored.area, lessThan(layer.bounds.area ~/ 2), reason: '整层渲染只算了蒙版的外包');
      final touched = [for (final id in layer.tiles) if (layer.rectOf(id).overlaps(stored)) layer.rectOf(id)];
      expect(touched.length, greaterThan(1));
      expect(touched.where((r) => r.contains(stored)), isEmpty, reason: '每个 tile 只要那一块的一部分');
      final rects = ex.debugSnapshotRects, runs = ex.debugSnapshotRuns;
      final applied = ex.debugRunsOf(DocNodeKind.historyApply);
      final got = await byTile(ex);
      expect(ex.debugRunsOf(DocNodeKind.historyApply) - applied, greaterThan(1), reason: '不止一个 tile 读快照的画面');
      expect(ex.debugSnapshotRects, rects);
      expect(ex.debugSnapshotRuns, runs);
      final cold = await byTile(DocRenderExecutor(shaders));
      expect(got.keys.toSet(), layer.tiles.toSet());
      for (final id in layer.tiles) {
        expect(_differing(got[id]!, cold[id]!), 0, reason: '${layer.rectOf(id)}');
      }
    }, timeout: tenMinutes);
  });

  test('⑰ 只有快照的调色用了 LUT 文件：文件换了内容、重新装载之后带缓存的渲染 ≡ 冷渲染，整层、按 tile', () async {
    final lut = await TestLut.create();
    final base = _doc();
    final s = base.snapshots[_snap]! as HistorySnapshot;
    final d = base.withSnapshot(
      _snap,
      HistorySnapshot(
        label: s.label,
        at: s.at,
        fromRevision: s.fromRevision,
        develop: s.develop.copyWith(lutNameA: lut.name),
        retouch: s.retouch,
        locals: s.locals,
      ),
    );
    expect(d.develop.lutNameA, isEmpty);
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
    Future<Uint8List> bytes(ui.Image img) async {
      final b = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      img.dispose();
      return b;
    }

    Future<List<Uint8List>> whole(DocRenderExecutor ex) async => [await bytes((await ex.render(request(d))).image)];
    Future<List<Uint8List>> byTile(DocRenderExecutor ex) async {
      final images = <TileId, ui.Image>{};
      await ex.renderTiles(request(d), layer.tiles, (id, img) => images[id] = img);
      return [for (final id in layer.tiles) await bytes(images[id]!)];
    }

    for (final (name, draw) in [('整层', whole), ('按 tile', byTile)]) {
      lut.replace((0.9, 0.8, 0.7));
      final cache = cacheOf();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final before = await draw(ex);
      expect(lut.loaded, isTrue);
      lut.replace((0.4, 0.9, 1.0));
      final after = await draw(ex);
      final cold = await draw(DocRenderExecutor(shaders));
      var changed = 0;
      for (var i = 0; i < cold.length; i++) {
        expect(_differing(after[i], cold[i]), 0, reason: '$name，第 $i 张');
        changed += _differing(after[i], before[i]);
      }
      expect(changed, greaterThan(1000), reason: '$name：换了内容应当看得出来');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  for (final nested in [false, true]) {
    test('⑮ 子执行状态按需建：蒙版处处为 0 的 tile、快照的画面在缓存里的 tile 都不建${nested ? '（嵌套）' : ''}', () async {
      final d = _sharing('a', _circle, nested: nested);
      final ids = layerTiles(d);
      // Tiles whose mask is 0 everywhere: rendered one by one without a cache, those where the
      // history restore node did not run.
      final probe = DocRenderExecutor(shaders);
      final zero = <TileId>[];
      for (final id in ids) {
        final ran = probe.debugRunsOf(DocNodeKind.historyApply);
        await tiles(probe, d, [id]);
        if (probe.debugRunsOf(DocNodeKind.historyApply) == ran) zero.add(id);
      }
      expect(zero, isNotEmpty);
      expect(zero.length, lessThan(ids.length));
      final touched = [for (final id in ids) if (!zero.contains(id)) id];

      final cache = cacheOf();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      // A new document object for every request, with a changed develop parameter: the keyer is
      // created anew, the sub-document of the snapshot stays the same.
      var exposure = 0.3;
      EditDocument next() => d.copyWith(develop: d.develop.copyWith(exposure: exposure += 0.1));
      await tiles(ex, next(), zero);
      expect(ex.debugSnapshotRuns, 0, reason: '蒙版处处为 0 的 tile');
      expect(ex.debugSnapshotRects, 0);
      await tiles(ex, next(), touched);
      final each = nested ? 2 : 1;
      expect(ex.debugSnapshotRuns, each, reason: '快照的画面不在缓存里：一个快照建一个');
      final rects = ex.debugSnapshotRects;
      expect(rects, greaterThan(0));
      await tiles(ex, next(), ids);
      expect(ex.debugSnapshotRuns, each, reason: '快照的画面在缓存里');
      expect(ex.debugSnapshotRects, rects);
      // Without a cache every request has to compute it.
      await tiles(probe, next(), touched);
      final before = probe.debugSnapshotRuns;
      await tiles(probe, next(), zero);
      expect(probe.debugSnapshotRuns, before);
      await tiles(probe, next(), touched);
      expect(probe.debugSnapshotRuns, before + each);
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  group('⑱ 快照里的画笔带颜色门', () {
    tearDown(() {
      DocGraphBuilder.debugEdgeRefine = false;
      Exporter.debugBlockEdge = null;
    });

    /// [_doc] with a color gate on the brush stroke in the snapshot. [own] also adds one to the
    /// brush stroke of the history restore in the current document.
    EditDocument gated({bool own = false, bool denoise = false, bool nested = false}) {
      final d = _doc(denoise: denoise, nested: nested);
      final s = d.snapshots[_snap]! as HistorySnapshot;
      return (own ? withAutoMask(d) : d).withSnapshot(
        _snap,
        HistorySnapshot(
          label: s.label,
          at: s.at,
          fromRevision: s.fromRevision,
          develop: s.develop,
          retouch: s.retouch,
          locals: withAutoMask(d.copyWith(locals: s.locals)).locals,
        ),
      );
    }

    Future<Uint8List> bytes(ui.Image img) async {
      final b = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      img.dispose();
      return b;
    }

    for (final own in [false, true]) {
      test('当前文档改调色之后不建子执行状态、不读回${own ? '（当前文档的画笔也带）' : ''}', () async {
        final d = gated(own: own);
        final cache = cacheOf();
        addTearDown(cache.clear);
        final ex = DocRenderExecutor(shaders, cache: cache);
        var exposure = 0.3;
        EditDocument next() => d.copyWith(develop: d.develop.copyWith(exposure: exposure += 0.1));
        await tiles(ex, next(), layerTiles(d));
        expect(ex.debugSnapshotRuns, 1);
        final reads = ex.debugRefLevelReads;
        // Both documents have the same retouch layers, so the reference colors come from the same
        // layer.
        expect(reads, 1);
        for (var i = 0; i < 3; i++) {
          await tiles(ex, next(), layerTiles(d));
        }
        expect(ex.debugSnapshotRuns, 1, reason: '快照的画面在缓存里');
        expect(ex.debugRefLevelReads, reads);
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('带缓存 ≡ 冷渲染，tile ≡ 整图，导出 ≡ 预览（快照带降噪；嵌套；当前文档的画笔也带）', () async {
      for (final (name, d) in [
        ('快照带降噪', gated(own: true, denoise: true)),
        ('嵌套', gated(nested: true)),
      ]) {
        for (final lod in [0, 1]) {
          final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
          final whole = (await DocRenderExecutor(shaders).render(request(d, lod: lod))).image;
          final width = whole.width, full = await bytes(whole);
          final cache = cacheOf();
          addTearDown(cache.clear);
          final ex = DocRenderExecutor(shaders, cache: cache);
          for (final round in ['冷', '再一次']) {
            final images = <TileId, ui.Image>{};
            await ex.renderTiles(request(d, lod: lod), layer.tiles, (id, img) => images[id] = img);
            expect(images.length, layer.tiles.length);
            for (final e in images.entries) {
              final rect = layer.rectOf(e.key), b = await bytes(e.value);
              final want = Uint8List(b.length);
              for (var y = 0; y < rect.height; y++) {
                final from = ((rect.top + y) * width + rect.left) * 4;
                want.setRange(y * rect.width * 4, (y + 1) * rect.width * 4, full, from);
              }
              expect(_differing(b, want), 0, reason: '$name L$lod $round：$rect');
            }
          }
          Exporter.debugBlockEdge = 200 >> lod;
          final out = await Exporter.renderPixels(shaders: shaders, document: d, source: source, debugOutputLod: lod);
          try {
            expect(_differing(out.pixels.bytes, full), 0, reason: '$name L$lod：导出');
          } finally {
            out.pixels.dispose();
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('同一份文档，开关切换之后快照的图跟着变', () async {
      final d = gated();
      Future<Uint8List> draw(EditDocument d) async => bytes((await DocRenderExecutor(shaders).render(request(d))).image);
      DocGraphBuilder.debugEdgeRefine = true;
      final off = await draw(d);
      DocGraphBuilder.debugEdgeRefine = false;
      final on = await draw(d);
      expect(_differing(on, off), greaterThan(1000));
      expect(_differing(on, await draw(gated())), 0, reason: '与新建的同一份文档');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('全尺寸上（第 0 层）拖动途中与正式的渲染：参照色取的那一层降噪的做法不同，记着的键不混用', () async {
      const w = 2400, h = 1600;
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const ui.Color(0xFF808080), ui.BlendMode.src);
      final big = recorder.endRecording().toImageSync(w, h);
      addTearDown(big.dispose);
      final from = CanonicalSource(big, sourceOf(w, h));
      EditDocument doc() => gated(denoise: true).copyWith(source: sourceOf(w, h));
      Map<String, int> keysOf(EditDocument d, {required bool transient}) => DocRenderExecutor(shaders).debugKeys(
        DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: from, outputLod: 0, transient: transient),
      );
      final d = doc();
      for (final transient in [true, false, true]) {
        expect(keysOf(d, transient: transient), keysOf(doc(), transient: transient), reason: 'transient = $transient');
      }
    });

    test('预加载时，渲染参照色取的那一层也在每个检查点让出事件循环', () async {
      final d = gated();
      final ids = layerTiles(d);
      var steps = 0, yields = 0;
      DocRenderExecutor.debugStepTrace = (_, what, _) {
        if (what == 'step') steps++;
      };
      addTearDown(() => DocRenderExecutor.debugStepTrace = null);
      final cache = cacheOf();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final images = <ui.Image>[];
      await runZoned(
        () => ex.renderTiles(request(d, prefetch: true), ids, (_, img) => images.add(img)),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, f) {
            if (duration == Duration.zero) yields++;
            return parent.createTimer(zone, duration, f);
          },
        ),
      );
      for (final img in images) {
        img.dispose();
      }
      expect(ex.debugRefLevelReads, 1);
      expect(steps, greaterThan(0));
      expect(yields, greaterThanOrEqualTo(steps));
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
