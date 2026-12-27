// Invalidation of the render cache: a change computes only what it affects.
//
// - Counts: nodes that ran, tiles drawn, patches computed and strokes drawn on the coverage
//   (debugNodeRuns and others of DocRenderExecutor), not time. Only nodes that ran a pass count.
//   The mask of a local adjustment is folded in local_apply, so coverageWarp tells whether its
//   textured components were warped again, and maskCompose exists only for the mask view. A local
//   adjustment does not run on tiles where its mask is 0, so the count of localApply is a range.
// - Bit for bit: every step with the cache equals an executor without one. Affected areas differ
//   from before, others do not.
//
// Cases: add / erase / undo a local brush stroke, drag a global slider, add a retouch stroke,
// change the geometry, go to a coarser LOD and back, delete a local adjustment, drag a handle in
// the mask view, and change the source or denoise. Also in the cache group of
// test/device/render_v2_device_suite.dart (Impeller).
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/retouch_tools.dart';
import 'package:lightkiln/core/registry/spot_heal_edits.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  // Retouch (clone, heal, spot heal, history brush), develop without denoise, lens + perspective +
  // rotation + straighten + crop, and three local adjustments (brush; linear + radial gradient;
  // raster + luminance range).
  final base = sampleDocs(kW, kH)['everything']!;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 128;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  DocRenderRequest req(EditDocument d, {int lod = 0, CanonicalSource? src}) =>
      DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: src ?? source, outputLod: lod);

  Future<Map<TileId, Uint8List>> tilesOf(
    DocRenderExecutor ex,
    EditDocument d, {
    int lod = 0,
    Iterable<TileId>? ids,
    CanonicalSource? src,
  }) async {
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
    final images = <TileId, ui.Image>{};
    await ex.renderTiles(req(d, lod: lod, src: src), ids ?? layer.tiles, (id, img) => images[id] = img);
    final out = <TileId, Uint8List>{};
    for (final e in images.entries) {
      out[e.key] = await _pixels(e.value);
      e.value.dispose();
    }
    return out;
  }

  /// Renders all tiles of [d] with the cache and compares them bit for bit with an executor without
  /// one. Returns the results and how often each node kind ran.
  Future<({Map<DocNodeKind, int> runs, Map<TileId, Uint8List> tiles, int patches, int strokes})> step(
    DocRenderExecutor ex,
    String what,
    EditDocument d, {
    int lod = 0,
    CanonicalSource? src,
  }) async {
    final before = Map.of(ex.debugNodeRuns);
    final p0 = ex.debugPatchesComputed, s0 = ex.debugStrokesDrawn;
    final a = await tilesOf(ex, d, lod: lod, src: src);
    final runs = {
      for (final k in DocNodeKind.values) k: (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0),
    };
    final patches = ex.debugPatchesComputed - p0, strokes = ex.debugStrokesDrawn - s0;
    final b = await tilesOf(DocRenderExecutor(shaders), d, lod: lod, src: src);
    expect(a.keys.toSet(), b.keys.toSet(), reason: what);
    for (final id in b.keys) {
      expect(listEquals(a[id], b[id]), isTrue, reason: '$what: $id differs from the render without a cache');
    }
    return (runs: runs, tiles: a, patches: patches, strokes: strokes);
  }

  DocRenderExecutor cached() {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    return ex;
  }

  Set<TileId> changed(Map<TileId, Uint8List> a, Map<TileId, Uint8List> b) => {
    for (final id in a.keys)
      if (!listEquals(a[id], b[id])) id,
  };

  /// Position in canonical space of the center of output tile [t].
  Vec2 centerOf(EditDocument d, TileId t, {double dx = 0, double dy = 0}) {
    final r = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).rectOf(t);
    return d.chain.toCanonical(Vec2((r.left + r.right) / 2 + dx, (r.top + r.bottom) / 2 + dy))!;
  }

  EditDocument addBrushStroke(EditDocument d, Stroke s) {
    final l = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final c = l.components.whereType<BrushComponent>().first;
    return d.updateLocal(
      l.id,
      (l) => l.updateComponent(c.id, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
    );
  }

  test('add / erase / undo a stroke: only the tiles it touches are drawn; warp and the masks of other local adjustments are not computed again', () async {
    final ex = cached();
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
    final n = layer.tiles.length;
    expect(n, greaterThan(8));
    final cold = await step(ex, 'cold', base);
    expect(cold.runs[DocNodeKind.geometryWarp], n);
    expect(cold.runs[DocNodeKind.develop], n);
    expect(cold.runs[DocNodeKind.maskCompose], 0, reason: 'masks are not drawn on their own for the effect');
    // The raster component is warped once per tile, the brush component only on tiles that a stroke
    // touches.
    expect(cold.runs[DocNodeKind.coverageWarp], inInclusiveRange(n + 1, 2 * n - 1));
    // The local adjustment with raster + luminance range runs on every tile, those with a brush and
    // gradients not on tiles where the mask is 0.
    expect(cold.runs[DocNodeKind.localApply], inInclusiveRange(n + 2, 3 * n - 1));

    final again = await step(ex, 'once more', base);
    expect(again.runs.values.every((v) => v == 0), isTrue, reason: 'same document: all tiles are cached, ${again.runs}');

    // A small stroke in the center of the corner tile.
    final target = layer.tiles.first;
    final c = centerOf(base, target);
    final stroke = strokeOf('s_new', [c, Vec2(c.x + 4, c.y + 3)], radius: 6);
    final painted = addBrushStroke(base, stroke);
    final keys0 = await ex.tileKeys(req(base), layer.tiles);
    final keys1 = await ex.tileKeys(req(painted), layer.tiles);
    final touched = {for (final t in layer.tiles) if (keys0[t] != keys1[t]) t};
    expect(touched, contains(target));
    expect(touched.length, lessThanOrEqualTo(4), reason: 'a small stroke touches at most a few neighboring tiles: $touched');

    final p = await step(ex, 'one stroke', painted);
    expect(p.runs[DocNodeKind.develop], touched.length, reason: 'only the touched tiles are drawn');
    expect(p.runs[DocNodeKind.geometryWarp], 0, reason: 'the image after warp is cached');
    expect(p.runs[DocNodeKind.source], 0, reason: 'the canonical layer is not needed');
    expect(p.runs[DocNodeKind.coverageWarp], touched.length, reason: 'only the coverage of this brush component is warped again');
    expect(p.runs[DocNodeKind.maskCompose], 0);
    expect(p.runs[DocNodeKind.localApply], inInclusiveRange(2 * touched.length, 3 * touched.length));
    expect(p.strokes, 1, reason: 'only this stroke is added to the coverage');
    expect(p.patches, 0);
    final diff = changed(cold.tiles, p.tiles);
    expect(diff, isNotEmpty, reason: 'the new stroke should be visible');
    expect(touched.containsAll(diff), isTrue, reason: 'tiles with the same key have the same pixels');

    // Undo: back to a state that was rendered.
    final undone = await step(ex, 'undo', base);
    expect(undone.runs.values.every((v) => v == 0), isTrue);
    expect(changed(cold.tiles, undone.tiles), isEmpty);

    // Erase a stroke in the middle, a state that was not rendered: only the tiles it touches are
    // drawn.
    final l = base.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final comp = l.components.whereType<BrushComponent>().first;
    final erased = base.updateLocal(
      l.id,
      (l) => l.updateComponent(comp.id, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes]..removeAt(1))),
    );
    final keys2 = await ex.tileKeys(req(erased), layer.tiles);
    final touched2 = {for (final t in layer.tiles) if (keys0[t] != keys2[t]) t};
    expect(touched2, isNotEmpty);
    expect(touched2.length, lessThan(n), reason: 'the stroke does not cover the whole image');
    final e = await step(ex, 'erase a stroke', erased);
    expect(e.runs[DocNodeKind.develop], touched2.length);
    expect(e.runs[DocNodeKind.geometryWarp], 0);
    expect(touched2.containsAll(changed(cold.tiles, e.tiles)), isTrue);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('changing size or hardness of a painted stroke: only tiles touched by its old or new range are drawn', () async {
    final ex = cached();
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
    final n = layer.tiles.length;
    // A small stroke in the center of the corner tile, between the existing strokes.
    final target = layer.tiles.first;
    final c = centerOf(base, target);
    final small = strokeOf('s_mid', [c, Vec2(c.x + 4, c.y + 3)], radius: 6);
    final l = base.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final comp = l.components.whereType<BrushComponent>().first;
    EditDocument withMid(Stroke? s) => base.updateLocal(
      l.id,
      (l) => l.updateComponent(
        comp.id,
        (c) => (c as BrushComponent).copyWith(strokes: [c.strokes.first, ?s, ...c.strokes.skip(1)]),
      ),
    );
    final before = withMid(small);
    final cold = await step(ex, 'cold', before);
    final keys0 = await ex.tileKeys(req(before), layer.tiles);

    Future<void> edit(String what, Stroke s) async {
      final d = before.updateLocal(
        l.id,
        (l) => l.updateComponent(comp.id, (c) => (c as BrushComponent).replaceStroke(s.id, s)),
      );
      final keys = await ex.tileKeys(req(d), layer.tiles);
      final touched = {for (final t in layer.tiles) if (keys0[t] != keys[t]) t};
      expect(touched, contains(target), reason: what);
      expect(touched.length, lessThanOrEqualTo(4), reason: '$what: $touched');
      final r = await step(ex, what, d);
      expect(r.runs[DocNodeKind.develop], touched.length, reason: what);
      expect(r.runs[DocNodeKind.geometryWarp], 0, reason: what);
      expect(r.runs[DocNodeKind.coverageWarp], touched.length, reason: what);
      final diff = changed(cold.tiles, r.tiles);
      expect(diff, isNotEmpty, reason: '$what: should be visible');
      expect(touched.containsAll(diff), isTrue, reason: what);
    }

    await edit('larger', small.copyWith(radius: 12));
    await edit('smaller', small.copyWith(radius: 3));
    await edit('hardness changed', small.copyWith(hardness: 0.1));
    // Remove it: the same keys as a document without the stroke.
    final gone = before.updateLocal(
      l.id,
      (l) => l.updateComponent(comp.id, (c) => (c as BrushComponent).removeStroke(small.id)),
    );
    expect(await ex.tileKeys(req(gone), layer.tiles), await ex.tileKeys(req(base), layer.tiles));
    final removed = await step(ex, 'deleted', gone);
    expect(removed.runs[DocNodeKind.develop], inInclusiveRange(1, 4));
    expect(n, greaterThan(8));
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('dragging a global slider: retouch layers, warp and masks that do not depend on develop are not computed again', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0).tiles.length;
    final cold = await step(ex, 'cold', base);
    final graded = base.copyWith(develop: base.develop.copyWith(exposure: base.develop.exposure + 0.6));
    final g = await step(ex, 'exposure changed', graded);
    expect(g.runs[DocNodeKind.develop], n);
    expect(g.runs[DocNodeKind.localApply], cold.runs[DocNodeKind.localApply]);
    expect(g.runs[DocNodeKind.geometryWarp], 0);
    expect(g.runs[DocNodeKind.source], 0);
    expect(g.runs[DocNodeKind.retouchSegment], 0);
    expect(g.patches, 0);
    expect(g.strokes, 0, reason: 'the brush coverage is not drawn again');
    // No coverage is warped again, and the luminance range needs nothing either, as local_apply
    // reads the image after develop directly.
    expect(g.runs[DocNodeKind.coverageWarp], 0);
    expect(g.runs[DocNodeKind.maskCompose], 0);
    expect(changed(cold.tiles, g.tiles).length, n, reason: 'every tile changed');

    // Change back: all hits.
    final back = await step(ex, 'change back', base);
    expect(back.runs.values.every((v) => v == 0), isTrue);

    // Add sharpen: only sharpen is new, but tiles need a halo, so the nodes before it run on other
    // rectangles.
    final sharp = base.copyWith(develop: base.develop.copyWith(sharpenAmount: 50, sharpenRadius: 1.0));
    final s = await step(ex, 'sharpen added', sharp);
    expect(s.runs[DocNodeKind.sharpen], n);
    expect(s.patches, 0, reason: 'patches of the retouch layers are used');
    final s2 = await step(ex, 'sharpen amount changed', sharp.copyWith(develop: sharp.develop.copyWith(sharpenAmount: 70)));
    expect(s2.runs[DocNodeKind.sharpen], n);
    expect(s2.runs[DocNodeKind.geometryWarp], 0, reason: 'same halo: the image after warp is used');
    expect(s2.runs[DocNodeKind.coverageWarp], 0, reason: 'the coverage of the components is used');
    expect(s2.runs[DocNodeKind.develop], n, reason: 'the image after develop is not a checkpoint, so it runs again from the image after warp');
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('adding a retouch stroke: only the tiles it touches are drawn and only its patch is computed; brush / gradient masks are not computed again', () async {
    final ex = cached();
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
    final n = layer.tiles.length;
    final cold = await step(ex, 'cold', base);
    expect(cold.patches, greaterThan(0));

    final target = layer.tiles.last;
    final c = centerOf(base, target);
    final added = base.appendRetouchStroke(
      RetouchStroke(
        stroke: strokeOf('s_clone_new', [c, Vec2(c.x + 5, c.y - 3)], radius: 6),
        toolId: 'clone',
        toolVersion: 1,
        data: const OffsetToolData(Vec2(12, 9)),
      ),
    );
    final keys0 = await ex.tileKeys(req(base), layer.tiles);
    final keys1 = await ex.tileKeys(req(added), layer.tiles);
    final touched = {for (final t in layer.tiles) if (keys0[t] != keys1[t]) t};
    expect(touched, contains(target));
    expect(touched.length, lessThan(n ~/ 2), reason: '$touched');

    final a = await step(ex, 'clone stroke added', added);
    expect(a.patches, inInclusiveRange(1, 2), reason: 'only the new stroke (and its blended patch) is computed');
    expect(a.runs[DocNodeKind.geometryWarp], touched.length);
    expect(a.runs[DocNodeKind.develop], touched.length);
    expect(a.strokes, 0, reason: 'the brush coverage is not drawn again');
    expect(a.runs[DocNodeKind.coverageWarp], 0, reason: 'the coverage of the components does not depend on the canonical image');
    expect(a.runs[DocNodeKind.maskCompose], 0);
    final diff = changed(cold.tiles, a.tiles);
    expect(diff, isNotEmpty);
    expect(touched.containsAll(diff), isTrue);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('changing the geometry (flip): patches of the retouch layers are not computed again; a whole-image render takes the retouched whole layer', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0).tiles.length;
    final cold = await step(ex, 'cold', base);
    final o = base.geometry.orient;
    final flipped = base.copyWith(
      geometry: base.geometry.copyWith(
        orient: OrientGeometry(quarterTurns: o.quarterTurns, straighten: o.straighten, flipH: !o.flipH, flipV: o.flipV),
      ),
    );
    expect(flipped.chain.warpSourceLodFor(0), base.chain.warpSourceLodFor(0), reason: 'reads the same canonical layer');
    final f = await step(ex, 'flip', flipped);
    expect(f.runs[DocNodeKind.geometryWarp], n, reason: 'everything in output space is computed again');
    expect(f.patches, 0, reason: 'the retouch layers in canonical space stay');
    expect(f.strokes, lessThan(cold.strokes == 0 ? 1 << 30 : cold.strokes * 2));

    // Whole-image render (preview): the retouched whole layer is a checkpoint.
    Future<void> whole(EditDocument d, {required int hits}) async {
      final r0 = ex.debugRunsOf(DocNodeKind.retouchSegment);
      final h0 = ex.cache!.hitsOf(CacheKind.retouched);
      final a = await ex.render(req(d, lod: 1));
      final b = await DocRenderExecutor(shaders).render(req(d, lod: 1));
      try {
        expect(a.manifest.nodes, b.manifest.nodes);
        expect(await _pixels(a.image), await _pixels(b.image));
      } finally {
        a.dispose();
        b.dispose();
      }
      expect(ex.cache!.hitsOf(CacheKind.retouched) - h0, hits);
      if (hits > 0) expect(ex.debugRunsOf(DocNodeKind.retouchSegment), r0, reason: 'no retouch segment ran');
    }

    await whole(base, hits: 0);
    await whole(flipped, hits: 1);
    // Change develop: the image after warp is a hit, so the canonical layer is not even taken.
    await whole(flipped.copyWith(develop: flipped.develop.copyWith(exposure: 1.1)), hits: 0);
    // Change the retouch strokes: the retouched whole layer cannot be used.
    final first = base.retouchStrokes.first;
    await whole(base.removeRetouchStrokesWhere((s) => identical(s, first)), hits: 0);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('a coarser LOD and back: the entries of the finer level are still there', () async {
    final ex = cached();
    await step(ex, 'LOD 0', base);
    final coarse = await step(ex, 'LOD 1', base, lod: 1);
    expect(coarse.runs[DocNodeKind.develop], greaterThan(0));
    final back = await step(ex, 'back to LOD 0', base);
    expect(back.runs.values.every((v) => v == 0), isTrue, reason: '${back.runs}');
    final again = await step(ex, 'LOD 1 again', base, lod: 1);
    expect(again.runs.values.every((v) => v == 0), isTrue);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('deleting a local adjustment: the masks of the others are used', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0).tiles.length;
    await step(ex, 'cold', base);
    final removed = base.removeLocal(base.locals.first.id);
    final r = await step(ex, 'first local adjustment deleted', removed);
    expect(r.runs[DocNodeKind.coverageWarp], 0, reason: 'the coverage of the components of the others is used');
    expect(r.runs[DocNodeKind.maskCompose], 0);
    expect(r.runs[DocNodeKind.geometryWarp], 0);
    expect(r.runs[DocNodeKind.develop], n);
    expect(r.runs[DocNodeKind.localApply], inInclusiveRange(n + 1, 2 * n));
    expect(r.strokes, 0);
  }, timeout: const Timeout(Duration(minutes: 10)));

  group('mask view', () {
    const target = NodeId('l_target');
    EditDocument withTarget(EditDocument d, {Vec2 end = const Vec2(400, 300), bool range = true}) => d.copyWith(
      locals: [
        ...d.locals.where((l) => l.id != target),
        localOf(target.value, [
          LinearGradientComponent(id: const NodeId('c_lin'), start: const Vec2(100, 80), end: end),
          if (range)
            const LuminanceRangeComponent(
              id: NodeId('c_lum'),
              op: MaskOp.intersect,
              curve: LumPresetCurve(LumPreset.highlights),
            ),
        ], const {'exposure': 0.8}),
      ],
    );
    DocRenderRequest maskReq(EditDocument d, {int lod = 1, NodeId local = target, CanonicalSource? src}) =>
        DocRenderRequest(
          document: d,
          purpose: DocPurpose.maskView,
          maskLocal: local,
          source: src ?? source,
          outputLod: lod,
        );

    Future<Map<DocNodeKind, int>> expectSameAsFresh(
      DocRenderExecutor ex,
      EditDocument d, {
      int lod = 1,
      NodeId local = target,
      CanonicalSource? src,
    }) async {
      final before = Map.of(ex.debugNodeRuns);
      final a = await ex.render(maskReq(d, lod: lod, local: local, src: src));
      final runs = {
        for (final k in DocNodeKind.values) k: (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0),
      };
      final b = await DocRenderExecutor(shaders).render(maskReq(d, lod: lod, local: local, src: src));
      try {
        expect(a.manifest.nodes, b.manifest.nodes);
        expect(await _pixels(a.image), await _pixels(b.image));
      } finally {
        a.dispose();
        b.dispose();
      }
      return runs;
    }

    test('dragging a handle of this local adjustment: only its own mask nodes run, matches the render from scratch byte for byte', () async {
      final ex = cached();
      final doc = withTarget(base);
      expect(doc.locals.length, greaterThan(2), reason: 'there should be another local adjustment before it');
      final cold = await expectSameAsFresh(ex, doc);
      expect(cold[DocNodeKind.geometryWarp], 1);
      expect(cold[DocNodeKind.localApply], 0, reason: 'other local adjustments do not affect this mask and are not computed');

      for (var i = 1; i <= 5; i++) {
        final runs = await expectSameAsFresh(ex, withTarget(base, end: Vec2(400.0 + 20 * i, 300.0 - 10 * i)));
        expect(runs[DocNodeKind.geometryWarp], 0, reason: 'the image after warp is cached');
        expect(runs[DocNodeKind.source], 0);
        expect(runs[DocNodeKind.retouchSegment], 0);
        expect(runs[DocNodeKind.maskCompose], 1, reason: 'only its own mask (one pass that folds the gradient and the luminance range)');
        expect(runs[DocNodeKind.develop], 1, reason: 'its luminance range component needs the image after develop');
        expect(runs[DocNodeKind.localApply], 0);
        expect(runs[DocNodeKind.coverageWarp], 0);
      }

      // Without the luminance range component even develop is not needed.
      final runs = await expectSameAsFresh(ex, withTarget(base, range: false));
      expect(runs[DocNodeKind.develop], 0);
      expect(runs[DocNodeKind.maskCompose], 1);
      // Drag back to a position already seen: a hit.
      final back = await expectSameAsFresh(ex, withTarget(base, end: const Vec2(420, 290)));
      expect(back.values.every((v) => v == 0), isTrue);
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('earlier local adjustments, develop, geometry, LOD, source and viewing another mask: each matches the render from scratch', () async {
      final ex = cached();
      final doc = withTarget(base);
      await expectSameAsFresh(ex, doc);

      final first = doc.locals.first;
      final earlierChanged = doc.updateLocal(first.id, (l) => l.copyWith(amount: l.amount * 0.5));
      final r1 = await expectSameAsFresh(ex, earlierChanged);
      expect(r1.values.every((v) => v == 0), isTrue, reason: 'earlier local adjustments do not affect this mask: a hit');

      final graded = earlierChanged.copyWith(
        develop: earlierChanged.develop.copyWith(exposure: earlierChanged.develop.exposure + 0.5),
      );
      final r2 = await expectSameAsFresh(ex, graded);
      expect(r2[DocNodeKind.develop], 1, reason: 'develop changed: the luminance range is computed again');
      expect(r2[DocNodeKind.geometryWarp], 0);

      await expectSameAsFresh(ex, graded, lod: 2);
      await expectSameAsFresh(ex, graded, lod: 2, local: first.id);
      final other = await photoLikeSource(kW, kH, seed: 9);
      addTearDown(other.dispose);
      final otherSrc = CanonicalSource(other, sourceOf(kW, kH));
      // A local adjustment with only a brush has a geometric mask that does not depend on the
      // source pixels. A new source with the same grid still hits, and the result is the same.
      final r3 = await expectSameAsFresh(ex, graded, lod: 2, local: first.id, src: otherSrc);
      expect(r3.values.every((v) => v == 0), isTrue, reason: '$r3');
      // The one with a luminance range reads the image after develop, so nothing can be used with a
      // new source.
      final r4 = await expectSameAsFresh(ex, graded, lod: 2, src: otherSrc);
      expect(r4[DocNodeKind.geometryWarp], 1, reason: 'the source changed');
      expect(r4[DocNodeKind.develop], 1);
      final r5 = await expectSameAsFresh(ex, graded, lod: 2, src: otherSrc);
      expect(r5.values.every((v) => v == 0), isTrue, reason: 'for comparison: used when nothing changed');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  test('new source or changed denoise: old entries are not used, the canonical layer of the source is', () async {
    final ex = cached();
    final n = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1).tiles.length;
    expect(base.chain.warpSourceLodFor(1), greaterThanOrEqualTo(0));
    final cold = await step(ex, 'cold', base, lod: 1);

    final denoised = base.copyWith(develop: base.develop.copyWith(denoiseLuma: 35));
    final levelHits = ex.cache!.hitsOf(CacheKind.sourceLevel);
    final d = await step(ex, 'denoise changed', denoised, lod: 1);
    expect(d.runs[DocNodeKind.geometryWarp], n, reason: 'the underlying image changed: everything is computed again');
    expect(d.patches, greaterThan(0));
    if (base.chain.warpSourceLodFor(1) > 0) {
      expect(ex.cache!.hitsOf(CacheKind.sourceLevel), greaterThan(levelHits), reason: 'this level of the source is not downsampled again');
    }

    final other = await photoLikeSource(kW, kH, seed: 9);
    addTearDown(other.dispose);
    final otherSrc = CanonicalSource(other, sourceOf(kW, kH));
    final o = await step(ex, 'another source', base, lod: 1, src: otherSrc);
    expect(o.runs[DocNodeKind.geometryWarp], n);
    expect(changed(cold.tiles, o.tiles), isNotEmpty);
    final o2 = await step(ex, 'once more after the new source', base, lod: 1, src: otherSrc);
    expect(o2.runs.values.every((v) => v == 0), isTrue);
    // Back to the first source: its entries are still there, as nothing was cleared.
    final back = await step(ex, 'back to the first source', base, lod: 1);
    expect(back.runs.values.every((v) => v == 0), isTrue);
    ex.cache!.clear();
    final cleared = await step(ex, 'after clearing', base, lod: 1);
    expect(cleared.runs[DocNodeKind.geometryWarp], n);
  }, timeout: const Timeout(Duration(minutes: 10)));
  // History restore: the snapshot picture is cached by region, with keys by content.
  group('history restore', () {
    const snapId = NodeId('h_s'), spotId = NodeId('s_inv_spot'), local = NodeId('l_h');

    /// A current document with only develop settings and a history restore whose brush covers a
    /// part of the left half. The snapshot has its own develop settings, a parametric local
    /// adjustment and a spot heal without a source.
    EditDocument doc() {
      final src = sourceOf(kW, kH);
      final spot = RetouchStroke(
        stroke: strokeOf(spotId.value, [const Vec2(180, 200)], radius: 10),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: SpotHealData.pending,
      );
      BrushComponent brush(String id, List<Vec2> pts, double radius) =>
          BrushComponent(id: NodeId(id), strokes: [strokeOf('s_$id', pts, radius: radius)]);
      return EditDocument(
        source: src,
        develop: const DevelopParams(exposure: 0.3),
        locals: [
          LocalAdjustment(
            id: local,
            components: [brush('c_h', const [Vec2(120, 150), Vec2(300, 330)], 70)],
            effect: const HistoryRestoreEffect(snapId),
          ),
        ],
        snapshots: {
          snapId: HistorySnapshot(
            label: 's',
            at: DateTime.utc(2026, 3, 1),
            fromRevision: 1,
            develop: const DevelopParams(exposure: -0.8, contrast: 30),
            retouch: EditDocument(source: src).appendRetouchStroke(spot, newLayerId: const NodeId('r_inv')).retouch,
            locals: [localOf('l_s', [brush('c_s', const [Vec2(60, 260), Vec2(420, 240)], 50)], {'saturation': 60})],
          ),
        },
      );
    }

    Set<TileId> restored(DocRenderExecutor ex, EditDocument d) => {
      for (final id in DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).tiles)
        if (ex.debugKeys(req(d), tiles: [id]).containsKey('snap:${local.value}:$id')) id,
    };

    test('tiles where the mask is 0 do not touch the subgraph of the snapshot; changing the current develop settings does not compute the snapshot picture again', () async {
      final ex = cached();
      final d = doc();
      final all = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).tiles.length;
      final h = restored(ex, d).length;
      expect(h, inExclusiveRange(0, all));
      final first = await step(ex, 'first', d);
      expect(first.runs[DocNodeKind.historyApply], h);
      expect(first.runs[DocNodeKind.geometryWarp], all, reason: 'retouch and denoise of the snapshot equal the current ones: the warp result is shared');
      expect(first.runs[DocNodeKind.develop], all + h, reason: 'the subgraph of the snapshot runs only on restored tiles');
      expect(ex.cache!.sizesOf(CacheKind.snapshot), hasLength(h));

      final graded = await step(ex, 'current exposure changed', d.copyWith(develop: d.develop.copyWith(exposure: 0.9)));
      expect(graded.runs[DocNodeKind.historyApply], h);
      expect(graded.runs[DocNodeKind.geometryWarp], 0);
      expect(graded.runs[DocNodeKind.develop], all, reason: 'only develop of the current document');
      expect(graded.runs[DocNodeKind.localApply], 0, reason: 'the local adjustment in the snapshot does not run again');
      expect(graded.runs[DocNodeKind.coverageWarp], 0);
      expect(ex.cache!.sizesOf(CacheKind.snapshot), hasLength(h));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('changing a stroke of the current document that is also in the snapshot: the restored picture is still that of the snapshot', () async {
      // The current document and the snapshot have the same local adjustment and stroke. The
      // history restore covers the whole image, opaque and with a hard edge, so the picture is that
      // of the snapshot everywhere.
      final src = sourceOf(kW, kH);
      final shared = strokeOf('s_shared', const [Vec2(150, 200), Vec2(350, 260)], radius: 40);
      LocalAdjustment tone(Stroke s) =>
          localOf('l_tone', [BrushComponent(id: const NodeId('c_tone'), strokes: [s])], {'exposure': 1.5});
      EditDocument make({required Stroke now, required Stroke inSnapshot}) => EditDocument(
        source: src,
        develop: const DevelopParams(exposure: 0.2),
        locals: [
          tone(now),
          LocalAdjustment(
            id: local,
            components: [
              BrushComponent(
                id: const NodeId('c_h'),
                strokes: [
                  strokeOf('s_all', const [Vec2(0, 0), Vec2(kW * 1.0, kH * 1.0)], radius: 2000, hardness: 1),
                ],
              ),
            ],
            effect: const HistoryRestoreEffect(snapId),
          ),
        ],
        snapshots: {
          snapId: HistorySnapshot(
            label: 's',
            at: DateTime.utc(2026, 3, 1),
            fromRevision: 1,
            develop: const DevelopParams(exposure: 0.2),
            locals: [tone(inSnapshot)],
          ),
        },
      );
      final bigger = shared.copyWith(radius: 90);
      final a = await tilesOf(cached(), make(now: shared, inSnapshot: shared));
      final b = await tilesOf(cached(), make(now: bigger, inSnapshot: shared));
      final c = await tilesOf(cached(), make(now: bigger, inSnapshot: bigger));
      expect(changed(a, b), isEmpty, reason: 'the stroke in the snapshot does not change with it');
      expect(changed(a, c), isNotEmpty, reason: 'for comparison: changed in the snapshot too, the picture differs');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('writing back a spot heal in the snapshot: only the tiles it touches are computed again', () async {
      final ex = cached();
      final d = doc();
      final h = restored(ex, d);
      final before = await step(ex, 'before writing back', d);
      final k0 = ex.debugKeys(req(d));
      final written = d.withSpotHealOffset(spotId, const Vec2(90, 20));
      expect(written.snapshots[snapId], isNot(same(d.snapshots[snapId])));
      final k1 = ex.debugKeys(req(written));
      final moved = {
        for (final id in DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).tiles)
          if (k0['final:$id'] != k1['final:$id']) id,
      };
      expect(moved, isNotEmpty);
      expect(h.containsAll(moved), isTrue);
      expect(moved.length, lessThan(h.length), reason: 'among the restored tiles only the keys of those touched by the stroke change');
      expect(k0['snapLayer:${local.value}'], isNot(k1['snapLayer:${local.value}']), reason: 'the content of the snapshot picture changed as a whole');

      final after = await step(ex, 'after writing back', written);
      expect(changed(before.tiles, after.tiles), moved, reason: 'tiles with changed pixels are those with changed keys');
      expect(after.runs[DocNodeKind.historyApply], moved.length);
      expect(after.runs[DocNodeKind.geometryWarp], moved.length, reason: 'only the subgraph of the snapshot runs again on these tiles');
      expect(after.runs[DocNodeKind.develop], 2 * moved.length, reason: 'develop of the snapshot plus that of the current document on these tiles');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
