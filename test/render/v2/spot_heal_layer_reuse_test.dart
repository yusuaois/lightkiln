// After the source of a spot heal is written back, a whole-image render (the base in fit view) does
// not draw all retouch segments again. It composes the cached retouched whole layer from before
// (without this stroke) and the patch of the stroke (`_Run._canonWithResolvedSpot`). The result
// matches the cold render byte for byte. When that is not possible (a later stroke overlaps it or
// samples from it, layer opacity < 1, the earlier layer is not cached), the whole layer is computed
// as usual and matches the cold render too.
//
// Compared for two purposes: `historySnapshot`, whose cut is the canonical layer itself, and
// `viewport`, the final whole image. After a cancel while composing, only cached images are alive,
// and rendering again on the same cache matches the cold render, so the cache has nothing
// incomplete.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/retouch/retouch_runtime.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;

const _w = 1600, _h = 1200;

Future<Uint8List> _bytes(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

int _diff(Uint8List a, Uint8List b) {
  if (a.length != b.length) return -1;
  var n = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) n++;
  }
  return n;
}

RetouchStroke _clone(String id, List<Vec2> pts, double r, Vec2 offset) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: r, hardness: 0.7),
  toolId: 'clone',
  toolVersion: 1,
  data: OffsetToolData(offset),
);

RetouchStroke _heal(String id, List<Vec2> pts, double r, Vec2 offset) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: r, hardness: 0.6),
  toolId: 'heal',
  toolVersion: 1,
  data: OffsetToolData(offset),
);

/// The spot heal, without a source (before writing back) or with one.
RetouchStroke _spot({Vec2? offset}) => RetouchStroke(
  stroke: strokeOf('u', const [Vec2(1100, 760), Vec2(1160, 790)], radius: 22, hardness: 0.6),
  toolId: 'spotHeal',
  toolVersion: 1,
  data: offset == null ? SpotHealData.pending : SpotHealData(offset: offset),
);

/// Other retouch strokes: some clones and heals, all far from the spot heal, with their sources
/// too.
List<RetouchItem> _others() => [
  _clone('c1', const [Vec2(300, 300), Vec2(420, 340)], 26, const Vec2(160, 120)),
  _heal('h1', const [Vec2(500, 800), Vec2(560, 830)], 20, const Vec2(-180, 60)),
  _clone('c2', const [Vec2(800, 200), Vec2(860, 260)], 18, const Vec2(-200, 300)),
  _heal('h2', const [Vec2(200, 1000), Vec2(260, 1040)], 16, const Vec2(240, -120)),
];

EditDocument _doc(List<RetouchLayer> layers, {bool denoise = false}) => EditDocument(
  source: sourceOf(_w, _h),
  develop: DevelopParams(exposure: 0.2, denoiseLuma: denoise ? 30 : 0),
  retouch: RetouchStack(layers: layers),
);

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 17, sensorNoise: 2);
  });

  tearDownAll(() => image.dispose());

  // The canonical layer has the size of level 1, like the base in fit view; viewport uses output
  // LOD 1.
  final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w ~/ 2, _h ~/ 2);

  DocRenderRequest snapshotReq(EditDocument d) => DocRenderRequest(
    document: d,
    purpose: DocPurpose.historySnapshot,
    source: CanonicalSource(image, d.source),
    canonicalFrame: frame,
  );

  DocRenderRequest viewportReq(EditDocument d) =>
      DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: CanonicalSource(image, d.source), outputLod: 1);

  Future<Uint8List> cold(DocRenderRequest req) async {
    final r = await DocRenderExecutor(shaders).render(req);
    try {
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  /// Renders [before] (without a source) into the cache of [ex] and then [after] (with one).
  /// Returns the result of [after], whether it was composed, and the number of retouch segments
  /// that ran.
  Future<(Uint8List, bool, int)> beforeThenAfter(
    DocRenderExecutor ex,
    EditDocument before,
    EditDocument after,
    DocRenderRequest Function(EditDocument) req,
  ) async {
    (await ex.render(req(before))).dispose();
    final reused0 = ex.debugSpotLayerReused;
    final seg0 = ex.debugNodeRuns[DocNodeKind.retouchSegment] ?? 0;
    final r = await ex.render(req(after));
    try {
      return (
        await _bytes(r.image),
        ex.debugSpotLayerReused > reused0,
        (ex.debugNodeRuns[DocNodeKind.retouchSegment] ?? 0) - seg0,
      );
    } finally {
      r.dispose();
    }
  }

  DocRenderExecutor fresh() => DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20));

  const offset = Vec2(-150, 40);

  for (final denoise in [false, true]) {
    final tag = denoise ? ' (with denoise)' : '';
    // The case with denoise is slow and can exceed the default of 30 s when the whole host suite
    // runs in parallel, so allow 2 minutes.
    test('no later stroke overlaps it: composed, matches the cold render; the other strokes are not computed again$tag', () async {
      final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()])], denoise: denoise);
      final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)])], denoise: denoise);
      for (final (what, req) in [('canonical layer', snapshotReq), ('whole image', viewportReq)]) {
        final ex = fresh();
        final patches0 = ex.debugPatchesComputed;
        final (got, reused, segments) = await beforeThenAfter(ex, before, after, req);
        expect(reused, isTrue, reason: '$what: should be composed');
        expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], isTrue, reason: '$what: the stroke is drawn directly on that layer');
        expect(segments, 0, reason: '$what: no retouch segment should be drawn for the whole layer');
        // Only the patch of this stroke is computed, and none of the others.
        expect(ex.debugPatchesComputed - patches0, 1, reason: '$what: only the patch of this stroke');
        expect(_diff(got, await cold(req(after))), 0, reason: '$what: composed ≠ cold render');
      }
    }, timeout: denoise ? const Timeout(Duration(minutes: 2)) : null);
  }

  test('a later stroke overlaps it or samples from it: not composed, computed as usual, matches the cold render', () async {
    final cases = <(String, RetouchStroke)>[
      ('overlaps it', _clone('late', const [Vec2(1120, 770), Vec2(1180, 800)], 20, const Vec2(-400, -300))),
      ('samples from it', _clone('late', const [Vec2(500, 500), Vec2(540, 520)], 18, const Vec2(620, 265))),
      ('membrane ring of a heal touches it', _heal('late', const [Vec2(1100, 840), Vec2(1150, 850)], 14, const Vec2(-300, 0))),
    ];
    for (final (name, late) in cases) {
      final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(), late])]);
      final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset), late])]);
      final ex = fresh();
      final (got, reused, _) = await beforeThenAfter(ex, before, after, snapshotReq);
      expect(reused, isFalse, reason: '$name: should not be composed');
      expect(_diff(got, await cold(snapshotReq(after))), 0, reason: '$name: ≠ cold render');
    }
  });

  test('layer opacity < 1, or the earlier layer is not cached: not composed, matches the cold render', () async {
    final before = _doc([RetouchLayer(id: const NodeId('r'), opacity: 0.7, strokes: [..._others(), _spot()])]);
    final after = _doc([RetouchLayer(id: const NodeId('r'), opacity: 0.7, strokes: [..._others(), _spot(offset: offset)])]);
    var ex = fresh();
    var (got, reused, _) = await beforeThenAfter(ex, before, after, snapshotReq);
    expect(reused, isFalse, reason: 'layer opacity 0.7');
    expect(_diff(got, await cold(snapshotReq(after))), 0, reason: 'layer opacity 0.7: ≠ cold render');

    final b2 = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()])]);
    final a2 = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)])]);
    ex = fresh();
    final r = await ex.render(snapshotReq(a2));
    got = await _bytes(r.image);
    r.dispose();
    expect(ex.debugSpotLayerReused, 0, reason: 'the cache is empty');
    expect(_diff(got, await cold(snapshotReq(a2))), 0);
    // On the same cache the earlier layer is missing and the new one is there: a hit, nothing to
    // compose.
    (got, reused, _) = await beforeThenAfter(ex, b2, a2, snapshotReq);
    expect(reused, isFalse, reason: 'the new layer is already cached: a hit');
  });

  test('two retouch layers: composed when the strokes of the later layer are far away, not when they overlap it; both match the cold render', () async {
    final far = RetouchLayer(id: const NodeId('r2'), strokes: [_clone('far', const [Vec2(200, 200), Vec2(240, 230)], 16, const Vec2(100, 400))]);
    final over = RetouchLayer(id: const NodeId('r2'), strokes: [_heal('over', const [Vec2(1110, 770), Vec2(1150, 780)], 16, const Vec2(-500, -200))]);
    for (final (name, second, expectReuse) in [('later layer far away', far, true), ('later layer overlaps', over, false)]) {
      // The spot heal is the last stroke of the first layer; the second layer comes after it.
      final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()]), second]);
      final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)]), second]);
      final ex = fresh();
      final (got, reused, _) = await beforeThenAfter(ex, before, after, snapshotReq);
      expect(reused, expectReuse, reason: name);
      expect(_diff(got, await cold(snapshotReq(after))), 0, reason: '$name: ≠ cold render');
    }
  });

  test('a later stroke lies in the area it reads, without overlapping it or sampling from it: composed, with the patch computed by region, matches the cold render', () async {
    // The spot heal reads the bounds of target and source (offset (-150, 40)). The later stroke
    // lies in the middle of the source side, the target (1100, 760)–(1160, 790) moved by (-150,
    // 40), where heal really samples. Its rectangle does not intersect the one that the spot heal
    // writes.
    final late = _clone('late', const [Vec2(965, 812), Vec2(990, 818)], 9, const Vec2(-500, 300));
    final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(), late])]);
    final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset), late])]);
    final ex = fresh();
    final (got, reused, segments) = await beforeThenAfter(ex, before, after, snapshotReq);
    expect(reused, isTrue, reason: 'the later stroke does not depend on this one: should be composed');
    expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], isFalse, reason: 'the layer has the later stroke in the area it reads: computed by region');
    expect(segments, 0);
    expect(_diff(got, await cold(snapshotReq(after))), 0, reason: '≠ cold render');
  });

  test('on a coarse frame, an earlier stroke of the same segment stays out of the area it reads in C but touches it in pixels: composed, with the patch computed by region; canonical layer and whole image match the cold render',
      () async {
    // Drawing directly uses the cached layer, which has W, as the segment input of U. When W and U
    // share a segment, the segment input of U must not have W. Segments are decided by footprints
    // in C (the target of W ⊕ 4 stays out of the footprint read by U), but a pixel of level 3 is 8
    // C pixels, so the soft edge of W falls into pixels of the ring around U, which the membrane
    // takes as known border values. Whether it does depends on the alignment: with U 0.5 C pixels
    // lower (764.5) there is no such pixel here.
    const lod = 3;
    final coarse = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w >> lod, _h >> lod);
    RetouchStroke spot({Vec2? offset}) => RetouchStroke(
      stroke: strokeOf('u', const [Vec2(1100, 770), Vec2(1160, 800)], radius: 22, hardness: 0.6),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: offset == null ? SpotHealData.pending : SpotHealData(offset: offset),
    );
    final resolved = spot(offset: offset);
    final rt = retouchRuntimeFor('spotHeal')!;
    // W is right above U, as close to its footprint as possible in C (the target of W ⊕ 4 is 0.25 C
    // pixels away), with a distant source.
    final wy = rt.readFootprint(resolved)!.top - 4.25 - 17;
    final w = _clone('w', [Vec2(1080, wy), Vec2(1180, wy)], 17, const Vec2(-700, -550));

    // Precondition: W and U share a segment (disjoint in C), while at level 3 the rectangle of W
    // touches the area read by U.
    expect(retouchStartsNewSegment([retouchTargetBounds(w)], resolved), isFalse, reason: 'in C the target of W touches the footprint read by U');
    final uRect = retouchCoverageRect(resolved.stroke, coarse, halo: rt.coverageHalo(resolved.stroke))!;
    final uRead = rt.readPixels(resolved, uRect, coarse)!;
    expect(retouchCoverageRect(w.stroke, coarse)!.overlaps(uRead), isTrue, reason: 'at level 3 the rectangle of W should touch the area read by U');

    final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), w, spot()])]);
    final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), w, resolved])]);
    DocRenderRequest layerReq(EditDocument d) => DocRenderRequest(
      document: d,
      purpose: DocPurpose.historySnapshot,
      source: CanonicalSource(image, d.source),
      canonicalFrame: coarse,
    );
    DocRenderRequest wholeReq(EditDocument d) => DocRenderRequest(
      document: d,
      purpose: DocPurpose.viewport,
      source: CanonicalSource(image, d.source),
      outputLod: lod,
    );
    for (final (what, req) in [('canonical layer', layerReq), ('whole image', wholeReq)]) {
      final ex = fresh();
      final (got, reused, segments) = await beforeThenAfter(ex, before, after, req);
      // Compare pixels first: drawing directly under a looser condition would fail here, with W in
      // the segment input of U.
      expect(_diff(got, await cold(req(after))), 0, reason: '$what: composed ≠ cold render');
      expect(reused, isTrue, reason: '$what: no later stroke depends on it, should be composed');
      expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], isFalse, reason: '$what: W of the same segment touches the area it reads: computed by region');
      expect(segments, 0, reason: '$what: no retouch segment should be drawn for the whole layer');
    }
  });

  test('undo afterwards (back to no source / no stroke) and redo: each matches the cold render', () async {
    final pending = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()])]);
    final resolved = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)])]);
    final without = _doc([RetouchLayer(id: const NodeId('r'), strokes: _others())]);
    final ex = fresh();
    final (_, reused, _) = await beforeThenAfter(ex, pending, resolved, snapshotReq);
    expect(reused, isTrue);
    for (final (name, d) in [('undo to no source', pending), ('重做', resolved), ('undo to no stroke', without), ('redo again', resolved)]) {
      final seg0 = ex.debugNodeRuns[DocNodeKind.retouchSegment] ?? 0;
      final r = await ex.render(snapshotReq(d));
      final got = await _bytes(r.image);
      r.dispose();
      expect((ex.debugNodeRuns[DocNodeKind.retouchSegment] ?? 0) - seg0, 0, reason: '$name: both layers are cached');
      expect(_diff(got, await cold(snapshotReq(d))), 0, reason: '$name: ≠ cold render');
    }
  });

  test('cancel while composing (drawn directly, patch computed by region): only cached images are alive; rendering again on the same cache matches the cold render', () async {
    final late = _clone('late', const [Vec2(965, 812), Vec2(990, 818)], 9, const Vec2(-500, 300));
    // Cancel at check number [cancelAt] (0: never).
    var cancelAt = 0, checks = 0;
    DocRenderRequest req(EditDocument d) => DocRenderRequest(
      document: d,
      purpose: DocPurpose.historySnapshot,
      source: CanonicalSource(image, d.source),
      canonicalFrame: frame,
      isCancelled: () => ++checks >= cancelAt && cancelAt > 0,
    );
    Future<Uint8List> run(DocRenderExecutor ex, EditDocument d) async {
      checks = 0;
      final r = await ex.render(req(d));
      try {
        return await _bytes(r.image);
      } finally {
        r.dispose();
      }
    }

    // On devices, readbacks for pacing hold a 1×1 image each and release it a little later.
    Future<void> settled(LiveImages live, TileCache cache) async {
      for (var i = 0; i < 400 && live.count != cache.length; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    for (final (name, direct, tail) in [('drawn directly', true, <RetouchItem>[]), ('by region', false, <RetouchItem>[late])]) {
      final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(), ...tail])]);
      final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset), ...tail])]);
      final want = await cold(snapshotReq(after));
      // Number of checkpoints of the render that composes.
      cancelAt = 0;
      final ex0 = fresh();
      await run(ex0, before);
      final reused0 = ex0.debugSpotLayerReused;
      await run(ex0, after);
      final total = checks;
      expect(ex0.debugSpotLayerReused, reused0 + 1, reason: '$name: should be composed');
      expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], direct, reason: name);
      for (var k = 1; k <= total; k++) {
        final what = '$name, cancelled at check $k / $total';
        final live = LiveImages();
        final cache = TileCache(budgetBytes: 512 << 20);
        try {
          final ex = DocRenderExecutor(shaders, cache: cache);
          cancelAt = 0;
          await run(ex, before);
          cancelAt = k;
          final hits0 = cache.hitsOf(CacheKind.retouched);
          await expectLater(run(ex, after), throwsA(isA<DocRenderCancelled>()), reason: what);
          expect(cache.hitsOf(CacheKind.retouched), hits0 + 1, reason: '$what: cancelled while composing (the layer of the other units is already taken)');
          await settled(live, cache);
          expect(live.count, cache.length, reason: '$what: only cached images are alive');
          cancelAt = 0;
          expect(_diff(await run(ex, after), want), 0, reason: '$what: rendering again ≠ cold render');
          await settled(live, cache);
          expect(live.count, cache.length, reason: what);
          cache.clear();
          expect(live.count, 0, reason: what);
        } finally {
          live.stop();
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
