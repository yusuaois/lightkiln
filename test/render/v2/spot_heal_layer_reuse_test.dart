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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/retouch/retouch_runtime.dart';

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
    final tag = denoise ? '（带降噪）' : '';
    // The case with denoise is slow and can exceed the default of 30 s when the whole host suite
    // runs in parallel, so allow 2 minutes.
    test('① 后面没有笔压上来：合成，≡ 冷渲染；其余笔画没有重算$tag', () async {
      final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()])], denoise: denoise);
      final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)])], denoise: denoise);
      for (final (what, req) in [('规范层', snapshotReq), ('整图', viewportReq)]) {
        final ex = fresh();
        final patches0 = ex.debugPatchesComputed;
        final (got, reused, segments) = await beforeThenAfter(ex, before, after, req);
        expect(reused, isTrue, reason: '$what：应当走合成');
        expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], isTrue, reason: '$what：直接在那一层上画这一笔');
        expect(segments, 0, reason: '$what：修饰段不该整层重画');
        // Only the patch of this stroke is computed, and none of the others.
        expect(ex.debugPatchesComputed - patches0, 1, reason: '$what：只算这一笔的补丁');
        expect(_diff(got, await cold(req(after))), 0, reason: '$what：合成的 ≠ 冷渲染');
      }
    }, timeout: denoise ? const Timeout(Duration(minutes: 2)) : null);
  }

  test('② 后面有一笔压在它上面、或者从它那里取样：不合成，照常现算，≡ 冷渲染', () async {
    final cases = <(String, RetouchStroke)>[
      ('压在上面', _clone('late', const [Vec2(1120, 770), Vec2(1180, 800)], 20, const Vec2(-400, -300))),
      ('从这里取样', _clone('late', const [Vec2(500, 500), Vec2(540, 520)], 18, const Vec2(620, 265))),
      ('修复的膜那一圈碰到它', _heal('late', const [Vec2(1100, 840), Vec2(1150, 850)], 14, const Vec2(-300, 0))),
    ];
    for (final (name, late) in cases) {
      final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(), late])]);
      final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset), late])]);
      final ex = fresh();
      final (got, reused, _) = await beforeThenAfter(ex, before, after, snapshotReq);
      expect(reused, isFalse, reason: '$name：不该合成');
      expect(_diff(got, await cold(snapshotReq(after))), 0, reason: '$name：≠ 冷渲染');
    }
  });

  test('③ 层不透明度 < 1；之前的那一层不在缓存里：不合成，≡ 冷渲染', () async {
    final before = _doc([RetouchLayer(id: const NodeId('r'), opacity: 0.7, strokes: [..._others(), _spot()])]);
    final after = _doc([RetouchLayer(id: const NodeId('r'), opacity: 0.7, strokes: [..._others(), _spot(offset: offset)])]);
    var ex = fresh();
    var (got, reused, _) = await beforeThenAfter(ex, before, after, snapshotReq);
    expect(reused, isFalse, reason: '层不透明度 0.7');
    expect(_diff(got, await cold(snapshotReq(after))), 0, reason: '层不透明度 0.7：≠ 冷渲染');

    final b2 = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()])]);
    final a2 = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)])]);
    ex = fresh();
    final r = await ex.render(snapshotReq(a2));
    got = await _bytes(r.image);
    r.dispose();
    expect(ex.debugSpotLayerReused, 0, reason: '缓存是空的');
    expect(_diff(got, await cold(snapshotReq(a2))), 0);
    // On the same cache the earlier layer is missing and the new one is there: a hit, nothing to
    // compose.
    (got, reused, _) = await beforeThenAfter(ex, b2, a2, snapshotReq);
    expect(reused, isFalse, reason: '新的一层已经在缓存里：直接命中');
  });

  test('④ 两个修饰层：后一层的笔离它远时合成，压在它上面时不合成；都 ≡ 冷渲染', () async {
    final far = RetouchLayer(id: const NodeId('r2'), strokes: [_clone('far', const [Vec2(200, 200), Vec2(240, 230)], 16, const Vec2(100, 400))]);
    final over = RetouchLayer(id: const NodeId('r2'), strokes: [_heal('over', const [Vec2(1110, 770), Vec2(1150, 780)], 16, const Vec2(-500, -200))]);
    for (final (name, second, expectReuse) in [('后一层离得远', far, true), ('后一层压在上面', over, false)]) {
      // The spot heal is the last stroke of the first layer; the second layer comes after it.
      final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()]), second]);
      final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)]), second]);
      final ex = fresh();
      final (got, reused, _) = await beforeThenAfter(ex, before, after, snapshotReq);
      expect(reused, expectReuse, reason: name);
      expect(_diff(got, await cold(snapshotReq(after))), 0, reason: '$name：≠ 冷渲染');
    }
  });

  test('⑥ 后面有一笔落在它读的那一块里（不压在它上面、不从它取样）：合成，补丁按区域现算，≡ 冷渲染', () async {
    // The spot heal reads the bounds of target and source (offset (-150, 40)). The later stroke
    // lies in the middle of the source side, the target (1100, 760)–(1160, 790) moved by (-150,
    // 40), where heal really samples. Its rectangle does not intersect the one that the spot heal
    // writes.
    final late = _clone('late', const [Vec2(965, 812), Vec2(990, 818)], 9, const Vec2(-500, 300));
    final before = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(), late])]);
    final after = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset), late])]);
    final ex = fresh();
    final (got, reused, segments) = await beforeThenAfter(ex, before, after, snapshotReq);
    expect(reused, isTrue, reason: '后面那一笔不依赖这一笔：应当合成');
    expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], isFalse, reason: '那一层在它读的那一块上有后面那一笔：按区域现算');
    expect(segments, 0);
    expect(_diff(got, await cold(snapshotReq(after))), 0, reason: '≠ 冷渲染');
  });

  test('⑦ 粗的 frame 上，同一段里更早的一笔在 C 里不碰它读的那一块、在像素上碰到：合成，补丁按区域现算，规范层和整图都 ≡ 冷渲染',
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
    expect(retouchStartsNewSegment([retouchTargetBounds(w)], resolved), isFalse, reason: 'C 里 W 的目标碰到了 U 的读取足迹');
    final uRect = retouchCoverageRect(resolved.stroke, coarse, halo: rt.coverageHalo(resolved.stroke))!;
    final uRead = rt.readPixels(resolved, uRect, coarse)!;
    expect(retouchCoverageRect(w.stroke, coarse)!.overlaps(uRead), isTrue, reason: '第 3 层上 W 的矩形应当碰到 U 读的那一块');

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
    for (final (what, req) in [('规范层', layerReq), ('整图', wholeReq)]) {
      final ex = fresh();
      final (got, reused, segments) = await beforeThenAfter(ex, before, after, req);
      // Compare pixels first: drawing directly under a looser condition would fail here, with W in
      // the segment input of U.
      expect(_diff(got, await cold(req(after))), 0, reason: '$what：合成的 ≠ 冷渲染');
      expect(reused, isTrue, reason: '$what：后面没有笔依赖它，应当合成');
      expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], isFalse, reason: '$what：同段的 W 碰到它读的那一块：按区域现算');
      expect(segments, 0, reason: '$what：修饰段不该整层重画');
    }
  });

  test('⑤ 之后撤销（回到没有源点 / 没有这一笔）、重做：各次都 ≡ 冷渲染', () async {
    final pending = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot()])]);
    final resolved = _doc([RetouchLayer(id: const NodeId('r'), strokes: [..._others(), _spot(offset: offset)])]);
    final without = _doc([RetouchLayer(id: const NodeId('r'), strokes: _others())]);
    final ex = fresh();
    final (_, reused, _) = await beforeThenAfter(ex, pending, resolved, snapshotReq);
    expect(reused, isTrue);
    for (final (name, d) in [('撤销到没有源点', pending), ('重做', resolved), ('撤销到没有这一笔', without), ('再重做', resolved)]) {
      final seg0 = ex.debugNodeRuns[DocNodeKind.retouchSegment] ?? 0;
      final r = await ex.render(snapshotReq(d));
      final got = await _bytes(r.image);
      r.dispose();
      expect((ex.debugNodeRuns[DocNodeKind.retouchSegment] ?? 0) - seg0, 0, reason: '$name：两层都在缓存里');
      expect(_diff(got, await cold(snapshotReq(d))), 0, reason: '$name：≠ 冷渲染');
    }
  });

  test('⑧ 合成途中取消（直接画、补丁按区域现算）：活着的图只有缓存里的；在同一个缓存上接着渲染 ≡ 冷渲染', () async {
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

    for (final (name, direct, tail) in [('直接画', true, <RetouchItem>[]), ('按区域现算', false, <RetouchItem>[late])]) {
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
      expect(ex0.debugSpotLayerReused, reused0 + 1, reason: '$name：应当合成');
      expect(DocRenderExecutor.debugSpotLayerReuses.last['direct'], direct, reason: name);
      for (var k = 1; k <= total; k++) {
        final what = '$name，第 $k / $total 次问的时候取消';
        final live = LiveImages();
        final cache = TileCache(budgetBytes: 512 << 20);
        try {
          final ex = DocRenderExecutor(shaders, cache: cache);
          cancelAt = 0;
          await run(ex, before);
          cancelAt = k;
          final hits0 = cache.hitsOf(CacheKind.retouched);
          await expectLater(run(ex, after), throwsA(isA<DocRenderCancelled>()), reason: what);
          expect(cache.hitsOf(CacheKind.retouched), hits0 + 1, reason: '$what：取消在合成里（「其余单元」那一层已经取出来）');
          await settled(live, cache);
          expect(live.count, cache.length, reason: '$what：活着的图只有缓存里的');
          cancelAt = 0;
          expect(_diff(await run(ex, after), want), 0, reason: '$what：接着渲染 ≠ 冷渲染');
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
