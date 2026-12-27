// Rendering of history restore (HistoryApply and the child execution of the snapshot). Also runs on
// devices (consistency group of the device suite):
//   flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=consistency
//
// - Where the mask is 1, the pixels match the sub-document of the snapshot cut after its local
//   adjustments (purpose historyRestoreSource) bit for bit. When the current document has sharpen,
//   they match the final result of the sub-document with the current sharpen.
// - This holds under geometry (crop, rotation, straighten, flip, perspective, lens), and tiles
//   match the whole layer.
// - In a tile whose mask is 0 everywhere, no node of the subgraph runs and the key has no `snap:`.
// - References to missing or unreadable snapshots, or nested ones not older than their snapshot,
//   stay out of the graph: bit-identical to removing the local adjustment.
// - Nested history restores of earlier snapshots work, and a render creates one child execution per
//   snapshot.
// - Whole-image renders compute the snapshot picture only on the bounds of the nonzero mask,
//   bit-identical to not cutting, also for gradients under lens correction and for tiles.
// - The other entry points of the executor accept such documents.
// - Computing the snapshot picture in cells, as on Skia, matches computing it at once bit for bit.
// - Export blocks whose mask is 0 everywhere run no node of the subgraph; other blocks match the
//   whole layer of the viewport, with block edges across the cell lines, split or not.
// - Thumbnails of history entries with a history restore match the cold render.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/thumbnail_renderer.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart'
    show DecodedImageState, ImageNotifier, imageNotifierProvider, renderCacheProvider, shaderRegistryProvider;

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 768, _h = 512;
const _a = NodeId('h_a'), _e = NodeId('h_e');
const _restoreId = NodeId('l_restore');

/// Number of pixels of an image in the cache; a pixel of a wide-range image takes two texels.
int _pixels(({int width, int height, int bytes, CachePriority priority, bool region}) r) =>
    r.width * r.height ~/ (kWideGain != null ? 2 : 1);

Future<Uint8List> _bytes(ui.Image image) async =>
    (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

/// Component with a mask of 1 in the whole picture: a linear gradient entirely to the left of it (1
/// after its end point).
LinearGradientComponent _everywhere(String id) => LinearGradientComponent(
  id: NodeId(id),
  start: const Vec2(-600, _h / 2),
  end: const Vec2(-300, _h / 2),
);

BrushComponent _brush(String id, List<Vec2> pts, {double radius = 50, double hardness = 0.6}) => BrushComponent(
  id: NodeId(id),
  strokes: [strokeOf('s_$id', pts, radius: radius, hardness: hardness)],
);

LocalAdjustment _restore(NodeId snapshot, List<MaskComponent> comps, {NodeId id = _restoreId, double amount = 1}) =>
    LocalAdjustment(id: id, amount: amount, components: comps, effect: HistoryRestoreEffect(snapshot));

RetouchStack _cloneStack(String id, Vec2 at) => EditDocument(source: sourceOf(_w, _h))
    .appendRetouchStroke(
      RetouchStroke(
        stroke: strokeOf('s_$id', [at, at + const Vec2(60, 30)], radius: 30, hardness: 0.7),
        toolId: 'clone',
        toolVersion: 1,
        data: const OffsetToolData(Vec2(140, 40)),
      ),
      newLayerId: NodeId('r_$id'),
    )
    .retouch;

/// Snapshot A: develop, denoise, one clone stroke and one parametric local adjustment, all
/// different from the current document. Its own sharpen is not restored.
HistorySnapshot _snapA({List<LocalAdjustment> more = const [], double exposure = 0.8}) => HistorySnapshot(
  label: 'a',
  at: DateTime.utc(2026, 1, 5),
  fromRevision: 5,
  develop: DevelopParams(exposure: exposure, contrast: 20, denoiseLuma: 30, sharpenAmount: 40),
  retouch: _cloneStack('ca', const Vec2(300, 200)),
  locals: [
    localOf('l_sa', [_brush('c_sa', const [Vec2(200, 300), Vec2(520, 260)])], {'exposure': -1.2}),
    ...more,
  ],
);

/// Earlier snapshot E.
HistorySnapshot _snapE() => HistorySnapshot(
  label: 'e',
  at: DateTime.utc(2026, 1, 2),
  fromRevision: 2,
  develop: const DevelopParams(exposure: -1.5, saturation: -40),
);

EditDocument _doc({
  required List<LocalAdjustment> locals,
  Map<NodeId, Snapshot>? snapshots,
  DocumentGeometry geometry = DocumentGeometry.identity,
  double sharpen = 0,
}) => EditDocument(
  source: sourceOf(_w, _h),
  develop: DevelopParams(exposure: -0.3, saturation: 20, sharpenAmount: sharpen),
  geometry: geometry,
  locals: locals,
  snapshots: snapshots ?? {_a: _snapA()},
);

class _FixedImage extends ImageNotifier {
  _FixedImage(this.value);
  final DecodedImageState value;

  @override
  Future<DecodedImageState?> build() async => value;
}

/// A parametric local adjustment of the current document itself.
LocalAdjustment _own(String id, {double x = 150}) =>
    localOf(id, [_brush('c_$id', [Vec2(x, 120), Vec2(x + 200, 160)])], {'exposure': 0.9});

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
  });

  tearDownAll(() {
    image.dispose();
  });

  DocRenderRequest request(EditDocument doc, DocPurpose purpose, {int lod = 0, NodeId? mask}) =>
      DocRenderRequest(document: doc, purpose: purpose, source: source, outputLod: lod, maskLocal: mask);

  Future<(Uint8List, int, int)> whole(
    EditDocument doc, {
    DocPurpose purpose = DocPurpose.viewport,
    int lod = 0,
    DocRenderExecutor? executor,
    NodeId? mask,
  }) async {
    final r = await (executor ?? DocRenderExecutor(shaders)).render(request(doc, purpose, lod: lod, mask: mask));
    try {
      return (await _bytes(r.image), r.image.width, r.image.height);
    } finally {
      r.dispose();
    }
  }

  /// Snapshot picture: its sub-document cut after the local adjustments.
  Future<(Uint8List, int, int)> snapshotOf(EditDocument doc, NodeId id, {int lod = 0}) =>
      whole(doc.snapshotDocumentWithLocals(id)!, purpose: DocPurpose.historyRestoreSource, lod: lod);

  Future<Map<TileId, Uint8List>> tiles(EditDocument doc, {int lod = 0, DocRenderExecutor? executor, List<TileId>? ids}) async {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
    final images = <TileId, ui.Image>{};
    try {
      await (executor ?? DocRenderExecutor(shaders)).renderTiles(
        request(doc, DocPurpose.viewport, lod: lod),
        ids ?? layer.tiles,
        (id, img) => images[id] = img,
      );
      return {for (final e in images.entries) e.key: await _bytes(e.value)};
    } finally {
      for (final img in images.values) {
        img.dispose();
      }
    }
  }

  /// Number of pixels where the tiles differ from the whole layer.
  int tileDiff((Uint8List, int, int) w, TileLayer layer, Map<TileId, Uint8List> t) {
    final (wb, ww, _) = w;
    var differing = 0;
    for (final e in t.entries) {
      final r = layer.rectOf(e.key);
      for (var y = 0; y < r.height; y++) {
        for (var x = 0; x < r.width; x++) {
          final i = (y * r.width + x) * 4, j = ((r.top + y) * ww + r.left + x) * 4;
          if (e.value[i] != wb[j] || e.value[i + 1] != wb[j + 1] || e.value[i + 2] != wb[j + 2]) differing++;
        }
      }
    }
    return differing;
  }

  int diff(Uint8List a, Uint8List b) {
    expect(a.length, b.length);
    var n = 0;
    for (var i = 0; i < a.length; i += 4) {
      if (a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2]) n++;
    }
    return n;
  }

  group('restored areas match the snapshot picture', () {
    test('mask of 1 everywhere: the whole image matches the sub-document of the snapshot cut after its local adjustments, also with other local adjustments before it', () async {
      for (final locals in [
        [_restore(_a, [_everywhere('c_all')])],
        [_own('l_own'), _restore(_a, [_everywhere('c_all')])],
      ]) {
        final doc = _doc(locals: locals);
        final got = await whole(doc), want = await snapshotOf(doc, _a);
        expect((got.$2, got.$3), (want.$2, want.$3));
        expect(diff(got.$1, want.$1), 0);
        // It is not the picture of the current document itself.
        final plain = await whole(_doc(locals: const []));
        expect(diff(got.$1, plain.$1), greaterThan(got.$2 * got.$3 ~/ 2));
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('the inside of a hard brush matches the snapshot picture, also when another local adjustment follows and this pass dithers', () async {
      const p0 = Vec2(380, 250);
      final restore = _restore(_a, [_brush('c_h', const [p0, Vec2(440, 260)], radius: 60, hardness: 1)]);
      for (final locals in [
        [restore],
        [restore, _own('l_far', x: 20)],
      ]) {
        final doc = _doc(locals: locals);
        final got = await whole(doc), want = await snapshotOf(doc, _a);
        var differing = 0, checked = 0;
        for (var y = p0.y.toInt() - 25; y < p0.y.toInt() + 25; y++) {
          for (var x = p0.x.toInt() - 25; x < p0.x.toInt() + 25; x++) {
            final i = (y * _w + x) * 4;
            checked++;
            if (got.$1[i] != want.$1[i] || got.$1[i + 1] != want.$1[i + 1] || got.$1[i + 2] != want.$1[i + 2]) differing++;
          }
        }
        expect(differing, 0, reason: 'out of $checked pixels');
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test("current document with sharpen: matches the final result of the sub-document with the current sharpen (the snapshot's own sharpen is not restored)", () async {
      final doc = _doc(locals: [_restore(_a, [_everywhere('c_all')])], sharpen: 60);
      final sub = doc.snapshotDocumentWithLocals(_a)!;
      final ref = sub.copyWith(
        develop: sub.develop.copyWith(
          sharpenAmount: doc.develop.sharpenAmount,
          sharpenRadius: doc.develop.sharpenRadius,
          sharpenMasking: doc.develop.sharpenMasking,
        ),
      );
      final got = await whole(doc), want = await whole(ref);
      expect(diff(got.$1, want.$1), 0);
      final t = await tiles(doc);
      expect(tileDiff(got, DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0), t), 0);
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('geometry', () {
    const geometries = <String, DocumentGeometry>{
      'crop + rotation + straighten': DocumentGeometry(
        orient: OrientGeometry(quarterTurns: 1, straighten: 3),
        crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
      ),
      'flip': DocumentGeometry(orient: OrientGeometry(flipH: true, straighten: -2)),
      'perspective': DocumentGeometry(perspective: PerspectiveParams(topLeftX: 0.06, topRightX: -0.06)),
      'lens': DocumentGeometry(
        lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08, enabled: true),
      ),
    };
    for (final g in geometries.entries) {
      test('${g.key}: the whole image matches the snapshot picture, tiles match the whole layer', () async {
        for (final lod in [0, 1]) {
          final doc = _doc(locals: [_own('l_own'), _restore(_a, [_everywhere('c_all')])], geometry: g.value);
          final got = await whole(doc, lod: lod), want = await snapshotOf(doc, _a, lod: lod);
          expect((got.$2, got.$3), (want.$2, want.$3));
          expect(diff(got.$1, want.$1), 0, reason: 'lod $lod');
          // Brush mask: tiles match the whole layer.
          final brushed = _doc(
            locals: [
              _own('l_own'),
              _restore(_a, [_brush('c_r', const [Vec2(250, 180), Vec2(560, 330)], radius: 70)]),
              _own('l_after', x: 300),
            ],
            geometry: g.value,
            sharpen: 30,
          );
          final w = await whole(brushed, lod: lod);
          final t = await tiles(brushed, lod: lod);
          expect(tileDiff(w, DocRenderExecutor.outputLayer(brushed, DocPurpose.viewport, lod), t), 0, reason: 'lod $lod');
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  });

  for (final (name, mask, geometry) in [
    ('', _brush('c_r', const [Vec2(60, 60), Vec2(110, 90)], radius: 30), DocumentGeometry.identity),
    (
      ' (radial gradient, lens correction + straighten)',
      const RadialGradientComponent(id: NodeId('c_g'), center: Vec2(120, 110), rx: 70, ry: 40),
      const DocumentGeometry(
        lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.12, enabled: true),
        orient: OrientGeometry(straighten: 2),
      ),
    ),
  ]) {
    test('tiles whose mask is 0 everywhere$name: no node of the subgraph runs and the key has no snap:', () async {
      final doc = _doc(locals: [_restore(_a, [mask])], geometry: geometry);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final req = request(doc, DocPurpose.viewport);
      final keys = ex.debugKeys(req);
      final touched = [for (final id in layer.tiles) if (keys.containsKey('snap:${_restoreId.value}:$id')) id];
      final far = [for (final id in layer.tiles) if (!touched.contains(id)) id];
      expect(touched, isNotEmpty);
      expect(far.length, greaterThan(touched.length));
      expect(keys.keys.where((k) => k.startsWith('snapLayer:')), hasLength(1));

      final w = await whole(doc);
      final t = await tiles(doc, executor: ex, ids: far);
      expect(tileDiff(w, layer, t), 0);
      expect(ex.debugRunsOf(DocNodeKind.historyApply), 0);
      expect(ex.debugRunsOf(DocNodeKind.geometryWarp), far.length, reason: 'each tile has only the warp of the current document');
      expect(ex.debugRunsOf(DocNodeKind.develop), far.length);
      expect(ex.debugRunsOf(DocNodeKind.localApply), 0, reason: 'the local adjustment of the snapshot did not run');
      expect(ex.debugRunsOf(DocNodeKind.coverageWarp), 0);
      expect(ex.cache!.sizesOf(CacheKind.snapshot), isEmpty);

      // Touched tiles: the subgraph of the snapshot runs there and its results are stored in the
      // cache by region.
      final t2 = await tiles(doc, executor: ex, ids: touched);
      expect(tileDiff(w, layer, t2), 0);
      expect(ex.debugRunsOf(DocNodeKind.historyApply), touched.length);
      expect(ex.cache!.sizesOf(CacheKind.snapshot), hasLength(touched.length));
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  group('unusable references stay out of the graph', () {
    Future<void> sameAsWithout(EditDocument withBad, EditDocument without) async {
      final a = await whole(withBad), b = await whole(without);
      expect(diff(a.$1, b.$1), 0);
      final ex = DocRenderExecutor(shaders);
      final t = await tiles(withBad, executor: ex);
      expect(tileDiff(b, DocRenderExecutor.outputLayer(without, DocPurpose.viewport, 0), t), 0);
    }

    test('missing or unreadable snapshot: bit-identical to removing the local adjustment', () async {
      final bad = _restore(const NodeId('h_none'), [_everywhere('c_all')]);
      await sameAsWithout(_doc(locals: [_own('l_own'), bad]), _doc(locals: [_own('l_own')]));
      final unreadable = <NodeId, Snapshot>{_a: UnknownSnapshot(RawJson(const {'future': 1}))};
      await sameAsWithout(
        _doc(locals: [_own('l_own'), _restore(_a, [_everywhere('c_all')])], snapshots: unreadable),
        _doc(locals: [_own('l_own')], snapshots: unreadable),
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('a nested reference not older than its snapshot (itself or a later one) stays out of the subgraph', () async {
      const late = NodeId('h_late');
      final lateSnap = HistorySnapshot(
        label: 'late',
        at: DateTime.utc(2026, 1, 9),
        fromRevision: 9,
        develop: const DevelopParams(exposure: 2),
      );
      final outer = _restore(_a, [_everywhere('c_all')]);
      for (final target in [_a, late]) {
        final nested = _restore(target, [_everywhere('c_n')], id: const NodeId('l_nested'));
        await sameAsWithout(
          _doc(locals: [outer], snapshots: {_a: _snapA(more: [nested]), late: lateSnap}),
          _doc(locals: [outer], snapshots: {_a: _snapA(), late: lateSnap}),
        );
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('nested', () {
    /// Snapshot A has a history restore of the earlier snapshot E. In the current document two
    /// local adjustments refer to A and one refers to E directly.
    EditDocument nestedDoc({double sharpen = 0}) {
      final nested = _restore(
        _e,
        [_brush('c_n', const [Vec2(420, 150), Vec2(600, 380)], radius: 60)],
        id: const NodeId('l_nested'),
      );
      return _doc(
        locals: [
          _restore(_a, [_brush('c_r1', const [Vec2(300, 120), Vec2(640, 300)], radius: 80)]),
          _own('l_own'),
          _restore(_a, [_brush('c_r2', const [Vec2(100, 400), Vec2(500, 420)], radius: 50)], id: const NodeId('l_r2')),
          _restore(_e, [_brush('c_r3', const [Vec2(650, 60), Vec2(720, 200)], radius: 40)], id: const NodeId('l_r3')),
        ],
        snapshots: {_a: _snapA(more: [nested]), _e: _snapE()},
        sharpen: sharpen,
      );
    }

    test('a history restore of an earlier snapshot inside a snapshot works: the whole image matches the snapshot picture, tiles match the whole layer', () async {
      final all = _doc(
        locals: [_restore(_a, [_everywhere('c_all')])],
        snapshots: nestedDoc().snapshots,
      );
      final got = await whole(all), want = await snapshotOf(all, _a);
      expect(diff(got.$1, want.$1), 0);
      // The nested one does have an effect.
      final flat = await whole(_doc(locals: all.locals));
      expect(diff(got.$1, flat.$1), greaterThan(1000));

      for (final sharpen in [0.0, 40.0]) {
        final doc = nestedDoc(sharpen: sharpen);
        final w = await whole(doc);
        final t = await tiles(doc);
        expect(tileDiff(w, DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0), t), 0);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('a render creates one child execution per snapshot (two local adjustments with the same reference, nested reference to the same earlier one)', () async {
      final doc = nestedDoc();
      final ex = DocRenderExecutor(shaders);
      (await ex.render(request(doc, DocPurpose.viewport))).dispose();
      expect(ex.debugSnapshotRuns, 2);
      await tiles(doc, executor: ex);
      expect(ex.debugSnapshotRuns, 4);
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  test('a whole-image render computes the snapshot picture only on the bounds of the nonzero mask: bit-identical to not cutting, and the stored region is smaller than the layer', () async {
    final doc = _doc(
      locals: [
        _own('l_own'),
        _restore(_a, [_brush('c_r', const [Vec2(500, 300), Vec2(620, 380)], radius: 40)]),
        _restore(_e, [_everywhere('c_all')], id: const NodeId('l_all'), amount: 0.3),
      ],
      snapshots: {_a: _snapA(), _e: _snapE()},
      sharpen: 30,
    );
    DocRenderExecutor.debugHistoryCropCell = 1 << 20;
    final uncropped = await whole(doc);
    DocRenderExecutor.debugHistoryCropCell = 64;
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    final cropped = await whole(doc, executor: ex);
    expect(diff(cropped.$1, uncropped.$1), 0);
    final regions = ex.cache!.sizesOf(CacheKind.snapshot);
    expect(regions, hasLength(2));
    final areas = [for (final r in regions) _pixels(r)]..sort();
    expect(areas.last, _w * _h, reason: 'the one with a mask of 1 needs the whole layer');
    expect(areas.first, lessThan(_w * _h ~/ 4));
    // Second render: the snapshot picture comes from the cache and the subgraph does not run again.
    final before = Map.of(ex.debugNodeRuns);
    final brighter = doc.copyWith(develop: doc.develop.copyWith(exposure: 0.1));
    final again = await whole(brighter, executor: ex);
    expect(ex.debugRunsOf(DocNodeKind.historyApply) - (before[DocNodeKind.historyApply] ?? 0), 2);
    expect(ex.debugRunsOf(DocNodeKind.geometryWarp), before[DocNodeKind.geometryWarp], reason: 'the current warp and that of the subgraph are hits');
    expect(ex.debugRunsOf(DocNodeKind.develop) - (before[DocNodeKind.develop] ?? 0), 1, reason: 'only develop of the current document');
    DocRenderExecutor.debugHistoryCropCell = 1 << 20;
    expect(diff(again.$1, (await whole(brighter)).$1), 0, reason: 'matches the render without cache and without cutting');
  }, timeout: const Timeout(Duration(minutes: 10)));

  for (final (name, mask) in [
    (
      'radial',
      const RadialGradientComponent(
        id: NodeId('c_g'),
        center: Vec2(640, 420),
        rx: 100,
        ry: 45,
        rotation: 0.5,
        feather: 0.05,
      ),
    ),
    ('linear', const LinearGradientComponent(id: NodeId('c_g'), start: Vec2(640, 150), end: Vec2(655, 125))),
  ]) {
    test('lens correction with a mask of a $name gradient: cutting the bounds by small cells matches not cutting, for the whole layer and for tiles', () async {
      final doc = _doc(
        locals: [_own('l_own'), _restore(_a, [mask])],
        geometry: const DocumentGeometry(
          lens: LensCorrectionParams(distortionEnabled: true, distortionK1: -0.3, enabled: true),
        ),
      );
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final all = layer.bounds.area;
      Future<((Uint8List, int, int), Map<TileId, Uint8List>, int, int)> run(int cell) async {
        DocRenderExecutor.debugHistoryCropCell = cell;
        int stored(DocRenderExecutor ex) =>
            ex.cache!.sizesOf(CacheKind.snapshot).fold(0, (a, r) => a + _pixels(r));
        final a = DocRenderExecutor(shaders, cache: TileCache()), b = DocRenderExecutor(shaders, cache: TileCache());
        return (await whole(doc, executor: a), await tiles(doc, executor: b), stored(a), stored(b));
      }

      final (w0, t0, area0, tileArea0) = await run(1 << 20);
      final (w1, t1, area1, tileArea1) = await run(32);
      expect(area0, all);
      expect(area1, lessThan(all ~/ 2), reason: 'whole layer: only the bounds are stored');
      expect(tileArea1, lessThan(tileArea0), reason: 'tiles: only the bounds in each tile are stored');
      expect(tileArea1, greaterThan(0));
      expect(diff(w1.$1, w0.$1), 0, reason: 'whole layer');
      expect(t1.keys.toSet(), t0.keys.toSet());
      for (final id in t0.keys) {
        expect(diff(t1[id]!, t0[id]!), 0, reason: '${layer.rectOf(id)}');
      }
      expect(tileDiff(w0, layer, t1), 0);
      // Where the mask is not 0, the picture is restored.
      final without = await whole(doc.copyWith(locals: [doc.locals.first]));
      expect(diff(w0.$1, without.$1), greaterThan(4000));
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  test('snapshot picture in cells, as on Skia: splitting matches not splitting bit for bit (whole image, export blocks; non-identity geometry, snapshot with other denoise, two levels of nesting)', () async {
    // flutter_test on the host uses Skia (GpuPacer.enabled is false) and splits by default; devices
    // (Impeller) do not. Force both.
    expect(DocRenderExecutor.debugSplitSnapshot, isNull);
    DocRenderExecutor.debugHistoryCropCell = 128;
    for (final name in ['restore', 'nested']) {
      final doc = historyRestoreDocs(_w, _h)[name]!;
      final byDefault = DocRenderExecutor(shaders);
      final w0 = await whole(doc, executor: byDefault);
      expect(byDefault.debugSnapshotSplits > 0, !GpuPacer.enabled, reason: '$name: the default follows the backend');
      Future<((Uint8List, int, int), List<Uint8List>)> run(bool split) async {
        DocRenderExecutor.debugSplitSnapshot = split;
        try {
          final ex = DocRenderExecutor(shaders);
          final w = await whole(doc, executor: ex);
          final layer = TileRect(0, 0, w.$2, w.$3);
          final blocks = [
            TileRect(0, 0, 300, layer.bottom),
            TileRect(300, 0, layer.right, 200),
            TileRect(300, 200, layer.right, layer.bottom),
          ];
          final got = <TileRect, Uint8List>{};
          await ex.renderRegions(
            DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source),
            [for (final b in blocks) [b]],
            (rect, img) async => got[rect] = await _bytes(img),
          );
          expect(ex.debugSnapshotSplits > 0, split, reason: '$name: split $split');
          return (w, [for (final b in blocks) got[b]!]);
        } finally {
          DocRenderExecutor.debugSplitSnapshot = null;
        }
      }

      final (wa, ba) = await run(false);
      final (wb, bb) = await run(true);
      expect(diff(wa.$1, wb.$1), 0, reason: '$name: whole image');
      expect(diff(w0.$1, wa.$1), 0, reason: '$name: default');
      for (var i = 0; i < ba.length; i++) {
        expect(diff(ba[i], bb[i]), 0, reason: '$name: export block $i');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('export blocks: no node of the subgraph runs in blocks whose mask is 0 everywhere; others match the whole layer of the viewport (block edges across cell lines, split or not)', () async {
    final doc = _doc(
      locals: [_restore(_a, [_brush('c_r', const [Vec2(380, 160), Vec2(700, 360)], radius: 60)])],
      sharpen: 30,
    );
    // Reference: the whole layer of the viewport, without cutting bounds or splitting.
    DocRenderExecutor.debugHistoryCropCell = 1 << 20;
    DocRenderExecutor.debugSplitSnapshot = false;
    final (wb, ww, wh) = await whole(doc);
    expect((ww, wh), (_w, _h));
    DocRenderExecutor.debugSplitSnapshot = null;
    DocRenderExecutor.debugHistoryCropCell = 96;

    int differing(TileRect rect, Uint8List bytes) {
      var n = 0;
      for (var y = 0; y < rect.height; y++) {
        for (var x = 0; x < rect.width; x++) {
          final i = (y * rect.width + x) * 4, j = ((rect.top + y) * ww + rect.left + x) * 4;
          if (bytes[i] != wb[j] || bytes[i + 1] != wb[j + 1] || bytes[i + 2] != wb[j + 2]) n++;
        }
      }
      return n;
    }

    Future<DocRenderExecutor> export(EditDocument d, List<TileRect> blocks, {bool check = true}) async {
      final ex = DocRenderExecutor(shaders);
      final done = <TileRect>[];
      await ex.renderRegions(
        DocRenderRequest(document: d, purpose: DocPurpose.export, source: source),
        [for (final b in blocks) [b]],
        (rect, img) async {
          if (check) expect(differing(rect, await _bytes(img)), 0, reason: '$rect');
          done.add(rect);
        },
      );
      expect(done, unorderedEquals(blocks));
      return ex;
    }

    // A block whose mask is 0 everywhere runs the same nodes as a document without the local
    // adjustment and computes nothing in the subgraph.
    const zero = TileRect(0, 0, 230, _h);
    final mine = await export(doc, [zero]);
    final control = await export(_doc(locals: const [], sharpen: 30), [zero], check: false);
    expect(mine.debugSnapshotRects, 0);
    expect(mine.debugRunsOf(DocNodeKind.historyApply), 0);
    expect(mine.debugNodeRuns, control.debugNodeRuns);
    // Other blocks: their edges are not on the 96 px cell lines, and each is larger than a cell
    // plus twice the halo.
    const blocks = [TileRect(230, 0, 530, 200), TileRect(230, 200, 530, _h), TileRect(530, 0, _w, _h)];
    for (final split in [false, true]) {
      DocRenderExecutor.debugSplitSnapshot = split;
      final ex = await export(doc, blocks);
      expect(ex.debugSnapshotRects, greaterThan(0));
      expect(ex.debugSnapshotSplits > 0, split, reason: 'split $split');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('history thumbnails: an entry with a history restore is drawn (background class, transient, render cache) and matches the cold render', () async {
    final c = ProviderContainer(
      overrides: [
        imageNotifierProvider.overrideWith(
          () => _FixedImage(
            DecodedImageState(
              path: 'a.jpg',
              uiImage: image,
              width: _w,
              height: _h,
              bitsPerChannel: 8,
              decodeTime: Duration.zero,
              convertTime: Duration.zero,
            ),
          ),
        ),
        shaderRegistryProvider.overrideWith((ref) async => shaders),
      ],
    );
    // Does not dispose the container, as in monotonic_clock_test; thumbnails and cache are released
    // here.
    await c.read(imageNotifierProvider.future);
    await c.read(shaderRegistryProvider.future);
    c.listen(thumbnailRendererProvider, (_, _) {});
    final thumbs = c.read(thumbnailRendererProvider.notifier);
    addTearDown(() {
      thumbs.removeNamespace('history');
      c.read(renderCacheProvider).clear();
    });
    final docs = historyRestoreDocs(_w, _h);
    for (final e in docs.entries) {
      thumbs.requestFull('history', e.key, e.value);
    }
    final sw = Stopwatch()..start();
    while (c.read(thumbnailRendererProvider).thumbs.length < docs.length) {
      if (sw.elapsed > const Duration(minutes: 2)) fail('thumbnail not drawn: ${c.read(thumbnailRendererProvider).rendering}');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final tiers = c.read(renderCacheProvider).prioritiesOf(CacheKind.snapshot);
    expect(tiers, isNotEmpty);
    expect(tiers, everyElement(CachePriority.transient));
    for (final e in docs.entries) {
      final got = c.read(thumbnailRendererProvider).thumbs['history:${e.key}']!;
      final cold = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: e.value,
          purpose: DocPurpose.thumbnail,
          source: CanonicalSource(image, e.value.source),
          transient: true,
        ),
      );
      try {
        expect((got.width, got.height), (cold.image.width, cold.image.height), reason: e.key);
        expect(diff(await _bytes(got), await _bytes(cold.image)), 0, reason: '${e.key}: thumbnail matches the cold render');
      } finally {
        cold.dispose();
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  group('other entry points of the executor', () {
    final doc = _doc(
      locals: [
        _own('l_own'),
        _restore(_a, [_brush('c_r', const [Vec2(250, 180), Vec2(560, 330)], radius: 70)]),
        _own('l_after', x: 300),
      ],
      snapshots: {
        _a: _snapA(more: [_restore(_e, [_everywhere('c_n')], id: const NodeId('l_nested'), amount: 0.5)]),
        _e: _snapE(),
      },
      sharpen: 30,
    );

    test('mask view (its own and that of a later local adjustment), image after develop, manifest, keys', () async {
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.maskView, 0);
      for (final local in [_restoreId, const NodeId('l_after')]) {
        final ex = DocRenderExecutor(shaders, cache: TileCache());
        final w = await whole(doc, purpose: DocPurpose.maskView, mask: local, executor: ex);
        expect((w.$2, w.$3), (layer.bounds.width, layer.bounds.height));
        expect(ex.debugRunsOf(DocNodeKind.historyApply), 0, reason: 'the mask view runs only the mask of the shown local adjustment');
        expect(ex.debugSnapshotRuns, 0);
        expect(ex.debugKeys(request(doc, DocPurpose.maskView, mask: local)), isNotEmpty);
      }
      final m = DocRenderExecutor.plan(doc, DocPurpose.viewport, outputLod: 0);
      expect(m.nodes.where((n) => n.kind == DocNodeKind.historyApply), hasLength(1));
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      final ids = layer.tiles.toList();
      final keys = await ex.tileKeys(request(doc, DocPurpose.viewport), ids);
      final dbg = ex.debugKeys(request(doc, DocPurpose.viewport));
      for (final id in ids) {
        expect(keys[id], dbg['final:$id']);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('prefetch and preparing intermediates, source and coverage all work, and tiles rendered later match the whole layer', () async {
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final ids = layer.tiles.toList();
      final req = request(doc, DocPurpose.viewport);
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      await ex.prewarmSource(req, layer.bounds);
      await ex.prewarmCoverage(req, ids, _restoreId);
      final warmed = await ex.prewarmIntermediates(req, ids.take(4));
      expect(warmed.rendered, greaterThan(0));
      final ahead = DocRenderRequest(
        document: doc,
        purpose: DocPurpose.viewport,
        source: source,
        outputLod: 0,
        prefetch: true,
      );
      expect(await ex.prefetchTiles(ahead, ids.skip(4).take(3)), 3);
      final w = await whole(doc);
      final t = await tiles(doc, executor: ex);
      expect(tileDiff(w, layer, t), 0);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('export path (batches by region): completes, with the same manifest as the viewport and pixels that match its whole layer', () async {
      final ex = DocRenderExecutor(shaders);
      final view = await ex.render(request(doc, DocPurpose.viewport));
      final wb = await _bytes(view.image);
      final layer = TileRect(0, 0, view.image.width, view.image.height);
      final blocks = [
        TileRect(0, 0, 400, layer.bottom),
        TileRect(400, 0, layer.right, 256),
        TileRect(400, 256, layer.right, layer.bottom),
      ];
      var differing = 0;
      final manifest = await DocRenderExecutor(shaders).renderRegions(
        DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source),
        [for (final b in blocks) [b]],
        (rect, img) async {
          final bytes = await _bytes(img);
          for (var y = 0; y < rect.height; y++) {
            for (var x = 0; x < rect.width; x++) {
              final i = (y * rect.width + x) * 4, j = ((rect.top + y) * layer.width + rect.left + x) * 4;
              if (bytes[i] != wb[j] || bytes[i + 1] != wb[j + 1] || bytes[i + 2] != wb[j + 2]) differing++;
            }
          }
        },
      );
      expect(manifest.sameGraphAs(view.manifest), isTrue);
      expect(differing, 0);
      view.dispose();
    }, timeout: const Timeout(Duration(minutes: 10)));

    // A RAW taken from the decode cache has no pixels in memory. It is decoded at once only when
    // the answer is yes, otherwise when idle.
    group('whether full-size pixels are needed at once', () {
      const plain = DevelopParams(exposure: -0.3, saturation: 20);
      const noisy = DevelopParams(exposure: 0.4, denoiseLuma: 30);
      HistorySnapshot snap(int day, DevelopParams develop, {RetouchStack? retouch, List<LocalAdjustment>? locals}) =>
          HistorySnapshot(
            label: 'd$day',
            at: DateTime.utc(2026, 1, day),
            fromRevision: day,
            develop: develop,
            retouch: retouch ?? RetouchStack.empty,
            locals: locals ?? const [],
          );
      RetouchStack painted(String id, NodeId? snapshot) => EditDocument(source: sourceOf(_w, _h))
          .appendRetouchStroke(
            RetouchStroke(
              stroke: strokeOf('s_$id', const [Vec2(200, 200), Vec2(320, 240)], radius: 30),
              toolId: 'history',
              toolVersion: 1,
              data: HistoryToolData(snapshotId: snapshot),
            ),
            newLayerId: NodeId('r_$id'),
          )
          .retouch;
      EditDocument at(DevelopParams develop, Map<NodeId, Snapshot> snapshots, {RetouchStack? retouch, List<LocalAdjustment>? locals}) =>
          EditDocument(
            source: sourceOf(_w, _h),
            develop: develop,
            retouch: retouch ?? RetouchStack.empty,
            locals: locals ?? const [],
            snapshots: snapshots,
          );
      List<LocalAdjustment> restore(NodeId id, {bool enabled = true}) => [
        _restore(id, [_brush('c_r', const [Vec2(250, 180), Vec2(560, 330)])]).copyWith(enabled: enabled),
      ];
      // Output LOD 1 reads level 1 of the canonical layer, coarser than the image that comes with
      // the source. Only denoise makes the result depend on the full-size pixels.
      bool wants(EditDocument doc) {
        expect(doc.chain.warpSourceLodFor(1), 1);
        return DocRenderExecutor.benefitsFromFullSource(
          DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: 1),
        );
      }

      test('yes when the current document has denoise, no when nothing has it', () {
        expect(wants(at(noisy, const {})), isTrue);
        expect(wants(at(plain, {_a: snap(5, plain)}, locals: restore(_a), retouch: painted('p', _a))), isFalse);
      });

      test('yes when a snapshot referenced by a history restore has denoise; no when it is off, the snapshot is missing or nothing refers to it', () {
        expect(wants(at(plain, {_a: snap(5, noisy)}, locals: restore(_a))), isTrue);
        expect(wants(at(plain, {_a: snap(5, noisy)}, locals: restore(_a, enabled: false))), isFalse);
        expect(wants(at(plain, {_a: snap(5, noisy)}, locals: restore(_e))), isFalse);
        expect(wants(at(plain, {_a: snap(5, noisy)})), isFalse);
      });

      test('yes when a snapshot referenced by a history brush has denoise; no when the snapshot is missing or there is no source', () {
        expect(wants(at(plain, {_a: snap(5, noisy)}, retouch: painted('p', _a))), isTrue);
        expect(wants(at(plain, {_a: snap(5, noisy)}, retouch: painted('p', _e))), isFalse);
        expect(wants(at(plain, {_a: snap(5, noisy)}, retouch: painted('p', null))), isFalse);
      });

      test('yes when a snapshot with denoise is nested in another one; no when it is not older than the outer one and stays out of the graph', () {
        final viaLocal = snap(5, plain, locals: restore(_e));
        final viaStroke = snap(5, plain, retouch: painted('n', _e));
        for (final outer in [viaLocal, viaStroke]) {
          expect(wants(at(plain, {_a: outer, _e: snap(2, noisy)}, locals: restore(_a))), isTrue);
          expect(wants(at(plain, {_a: outer, _e: snap(8, noisy)}, locals: restore(_a))), isFalse);
        }
        expect(wants(at(plain, {_a: viaStroke, _e: snap(2, noisy)}, retouch: painted('p', _a))), isTrue);
        // The history brush takes only the retouch layers of the snapshot, so its local adjustments
        // do not count.
        expect(wants(at(plain, {_a: viaLocal, _e: snap(2, noisy)}, retouch: painted('p', _a))), isFalse);
        // The same snapshot is referenced first by a history brush and then by a history restore:
        // the latter also looks at the local adjustments.
        expect(
          wants(at(plain, {_a: viaLocal, _e: snap(2, noisy)}, retouch: painted('p', _a), locals: restore(_a))),
          isTrue,
        );
      });
    });
  });
}
