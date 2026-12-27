// Retouch by region: renderTiles computes only the part of the canonical layer that the requested
// tiles read, and composes the retouch layers from patches per stroke (RetouchPlan and the patch
// cache of DocRenderExecutor). Also in the seam group of the device suite.
//
// - Bit for bit: every tile equals those pixels of the whole-layer render (render(): one
//   whole-layer pass per segment). With one tile per request (another canonical region each time)
//   and with all tiles at once, with and without the cache, LOD 0–3.
// - Counts: patches and membranes are cached by key. Rendering again, panning, changing develop or
//   adding a stroke elsewhere does not compute existing ones again; what changed gives a different
//   result that equals a render from the start.
//
// The documents are harder than the samples of tile_seam_test: source offsets across several tiles,
// overlapping history brushes in one segment, layer opacity < 1 (blended patches), a snapshot with
// its own retouch layer (recursion by region), denoise + retouch, and a long clone stroke split
// into pieces, with a small threshold for the test.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/retouch_tools.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/retouch/retouch_plan.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 768, _h = 512;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

RetouchStroke _rs(String id, String tool, List<Vec2> pts, double r, ToolData data, {double opacity = 1}) =>
    RetouchStroke(
      stroke: strokeOf(id, pts, radius: r, hardness: 0.7, opacity: opacity),
      toolId: tool,
      toolVersion: 1,
      data: data,
    );

/// Harder retouch layers. The first has 14 clone / heal / spot heal strokes with source offsets up
/// to ±260 px, across several tiles. The second has opacity 0.6, overlapping clones and two
/// overlapping history brushes in one segment. The snapshot has a clone stroke of its own
/// (recursion by region).
EditDocument hardRetouch({double denoise = 0}) {
  final rnd = math.Random(7);
  double rx() => 60 + rnd.nextDouble() * (_w - 120);
  double ry() => 50 + rnd.nextDouble() * (_h - 100);
  Vec2 off() => Vec2((rnd.nextDouble() * 2 - 1) * 260, (rnd.nextDouble() * 2 - 1) * 200);
  final l1 = <RetouchItem>[];
  for (var i = 0; i < 14; i++) {
    final p = Vec2(rx(), ry());
    final pts = [p, Vec2(p.x + rnd.nextDouble() * 50 - 25, p.y + rnd.nextDouble() * 40 - 20)];
    final r = 6 + rnd.nextDouble() * 18;
    l1.add(switch (i % 3) {
      0 => _rs('a$i', 'clone', pts, r, OffsetToolData(off())),
      1 => _rs('a$i', 'heal', pts, r, OffsetToolData(off())),
      _ => _rs('a$i', 'spotHeal', [p], r, SpotHealData(offset: off())),
    });
  }
  const cx = _w / 2, cy = _h / 2;
  final l2 = <RetouchItem>[
    _rs('b0', 'clone', [const Vec2(cx - 80, cy), const Vec2(cx + 40, cy + 10)], 22, const OffsetToolData(Vec2(-170, 90))),
    _rs('b1', 'clone', [const Vec2(cx - 20, cy - 30), const Vec2(cx + 10, cy + 40)], 18, const OffsetToolData(Vec2(150, -60)), opacity: 0.7),
    _rs('b2', 'history', [const Vec2(cx + 60, cy - 60), const Vec2(cx + 120, cy - 20)], 20, const HistoryToolData(snapshotId: NodeId('h_snap'))),
    _rs('b3', 'history', [const Vec2(cx + 90, cy - 70), const Vec2(cx + 100, cy + 10)], 16, const HistoryToolData(snapshotId: NodeId('h_snap'))),
  ];
  final snapRetouch = RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r_snap'),
        strokes: [
          _rs('s0', 'clone', [const Vec2(cx + 80, cy - 50), const Vec2(cx + 110, cy - 30)], 25, const OffsetToolData(Vec2(-200, 120))),
        ],
      ),
    ],
  );
  return EditDocument(
    source: sourceOf(_w, _h),
    develop: DevelopParams(exposure: 0.2, denoiseLuma: denoise, denoiseColor: denoise),
    retouch: RetouchStack(
      layers: [
        RetouchLayer(id: const NodeId('r1'), strokes: l1),
        RetouchLayer(id: const NodeId('r2'), opacity: 0.6, strokes: l2),
      ],
    ),
    snapshots: {
      const NodeId('h_snap'): HistorySnapshot(
        label: 'snap',
        at: DateTime.utc(2026, 11, 1),
        fromRevision: 1,
        develop: const DevelopParams(denoiseLuma: 30),
        retouch: snapRetouch,
      ),
    },
  );
}

/// Adds a long clone stroke from the top left to the bottom right at the end of the first layer of
/// [doc].
EditDocument withLongClone(EditDocument doc) {
  final pts = [for (var i = 0; i <= 40; i++) Vec2(40 + (_w - 80) * i / 40, 40 + (_h - 80) * i / 40 + 12 * math.sin(i / 3))];
  final long = _rs('long', 'clone', pts, 14, const OffsetToolData(Vec2(70, -45)));
  final l = doc.retouch.layers.first;
  return doc.copyWith(
    retouch: RetouchStack(layers: [l.copyWith(strokes: [...l.strokes, long]), ...doc.retouch.layers.skip(1)]),
  );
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

  tearDownAll(() => image.dispose());

  void tileSize(int k) {
    // Layers are small at coarse LODs, so tiles are smaller there too to have seams.
    TileLayer.debugTileEdge = k <= 1 ? 160 : 40;
    TileLayer.debugSingleTileMaxEdge = k <= 1 ? 256 : 48;
  }

  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    debugRetouchPatchMaxPixels = null;
    debugRetouchPieceEdge = null;
    DocRenderExecutor.debugWarpOutOfBounds = false;
    DocRenderExecutor.debugCropWarpInput = false;
  });

  DocRenderRequest req(EditDocument doc, int k) =>
      DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: k);

  Future<(Uint8List, int)> whole(EditDocument doc, int k) async {
    final r = await DocRenderExecutor(shaders).render(req(doc, k));
    try {
      return (await _bytes(r.image), r.image.width);
    } finally {
      r.dispose();
    }
  }

  /// Renders [ids] as tiles; with [oneByOne] each in its own request, with another canonical region
  /// each time.
  Future<Map<TileId, Uint8List>> tiles(
    EditDocument doc,
    int k,
    List<TileId> ids, {
    DocRenderExecutor? executor,
    bool oneByOne = false,
  }) async {
    final ex = executor ?? DocRenderExecutor(shaders);
    final out = <TileId, Uint8List>{};
    DocRenderExecutor.debugWarpOutOfBounds = true;
    DocRenderExecutor.debugCropWarpInput = true;
    try {
      for (final batch in oneByOne ? [for (final id in ids) [id]] : [ids]) {
        final images = <TileId, ui.Image>{};
        try {
          await ex.renderTiles(req(doc, k), batch, (id, img) => images[id] = img);
          for (final e in images.entries) {
            out[e.key] = await _bytes(e.value);
          }
        } finally {
          for (final img in images.values) {
            img.dispose();
          }
        }
      }
    } finally {
      DocRenderExecutor.debugWarpOutOfBounds = false;
      DocRenderExecutor.debugCropWarpInput = false;
    }
    return out;
  }

  /// Number of pixels that differ and largest difference between the tiles and the whole layer.
  (int, int, String?) diff((Uint8List, int) w, TileLayer layer, Map<TileId, Uint8List> t) {
    final (wb, ww) = w;
    var n = 0, maxD = 0;
    String? first;
    for (final e in t.entries) {
      final r = layer.rectOf(e.key);
      for (var y = 0; y < r.height; y++) {
        for (var x = 0; x < r.width; x++) {
          final a = ((r.top + y) * ww + r.left + x) * 4, b = (y * r.width + x) * 4;
          var m = 0;
          for (var c = 0; c < 4; c++) {
            m = math.max(m, (wb[a + c] - e.value[b + c]).abs());
          }
          if (m == 0) continue;
          n++;
          maxD = math.max(maxD, m);
          first ??= '${e.key} at (${r.left + x}, ${r.top + y}) of the layer: whole layer ${wb.sublist(a, a + 4)}, tile ${e.value.sublist(b, b + 4)}';
        }
      }
    }
    return (n, maxD, first);
  }

  Future<void> expectSame(String what, EditDocument doc, int k, Map<TileId, Uint8List> t) async {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, k);
    final (n, m, first) = diff(await whole(doc, k), layer, t);
    expect(n, 0, reason: '$what LOD $k: $n pixels differ, largest difference $m; first $first');
  }

  group('by region matches the whole layer (bit for bit)', () {
    final cases = <String, EditDocument Function()>{
      'retouch': () => sampleDocs(_w, _h)['retouch']!,
      'everything': () => sampleDocs(_w, _h)['everything']!,
      'hard': hardRetouch,
      'hard + denoise': () => hardRetouch(denoise: 55),
    };
    for (final e in cases.entries) {
      test('${e.key}: one request per tile; all at once; LOD 0–3', () async {
        final doc = e.value();
        for (final k in [0, 1, 2, 3]) {
          tileSize(k);
          final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, k);
          expect(layer.isSingle, isFalse);
          final ids = layer.tiles;
          await expectSame('${e.key} (one by one)', doc, k, await tiles(doc, k, ids, oneByOne: true));
          if (k <= 1) await expectSame('${e.key} (all)', doc, k, await tiles(doc, k, ids));
        }
      }, timeout: const Timeout(Duration(minutes: 15)));
    }

    test('long strokes are split into pieces (one patch each)', () async {
      debugRetouchPatchMaxPixels = 120 * 120;
      debugRetouchPieceEdge = 96;
      final doc = withLongClone(hardRetouch());
      final segs = [
        for (final n in DocGraphBuilder.build(doc).nodes)
          if (n is RetouchSegmentNode) n,
      ];
      final plan = RetouchPlan.build(
        segments: segs,
        frame: DocRenderExecutor.levelFrame(doc.source, 0),
        baseKey: 0,
        snapshotKey: (_) => 0,
      );
      final pieces = plan.units.where((u) => u.stroke?.stroke.id == const NodeId('long')).toList();
      expect(pieces.length, greaterThan(4), reason: 'the long stroke should be split into several pieces');
      expect(pieces.every((u) => u.piece && u.rect.width <= 96 && u.rect.height <= 96), isTrue);
      // Only cells on the path are kept, so the pieces cover much less than the bounds of the
      // stroke.
      final area = pieces.fold<int>(0, (a, u) => a + u.rect.area);
      expect(area, lessThan((_w - 40) * (_h - 40) ~/ 2));
      for (final k in [0, 1]) {
        tileSize(k);
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, k);
        await expectSame('long stroke', doc, k, await tiles(doc, k, layer.tiles, oneByOne: true));
      }
    }, timeout: const Timeout(Duration(minutes: 15)));
  });

  group('patches / membranes are cached by key', () {
    test('rendering again, panning and changing develop do not compute existing patches again; the result equals the whole layer', () async {
      tileSize(0);
      final doc = hardRetouch();
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final all = layer.tiles;
      final left = all.where((t) => t.ix <= 1).toList(), right = all.where((t) => t.ix >= 3).toList();
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);

      final t1 = await tiles(doc, 0, left, executor: ex);
      final cold = ex.debugPatchesComputed;
      expect(cold, greaterThan(0));
      expect(ex.debugLastCanonRegion, isNotNull, reason: 'only the columns on the left are requested: one piece of the canonical layer');
      await expectSame('cold', doc, 0, t1);

      await tiles(doc, 0, left, executor: ex);
      expect(ex.debugPatchesComputed, cold, reason: 'same document and same region: all hits');

      final t3 = await tiles(doc, 0, right, executor: ex);
      final afterPan = ex.debugPatchesComputed;
      await expectSame('pan', doc, 0, t3);

      expect(afterPan, greaterThan(cold), reason: 'the columns on the right have new strokes');
      await tiles(doc, 0, all, executor: ex);
      final full = ex.debugPatchesComputed;
      final graded = doc.copyWith(develop: doc.develop.copyWith(exposure: 0.9, contrast: 30));
      final t4 = await tiles(graded, 0, all, executor: ex);
      expect(ex.debugPatchesComputed, full, reason: 'changing develop does not change the keys of patches');
      await expectSame('change develop parameters', graded, 0, t4);
    }, timeout: const Timeout(Duration(minutes: 15)));

    test('adding a stroke elsewhere, deleting one in the middle and changing denoise compute only the affected patches; the result equals the whole layer and differs from before', () async {
      tileSize(0);
      final doc = hardRetouch();
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final all = layer.tiles;
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final before = await tiles(doc, 0, all, executor: ex);
      final total = ex.debugPatchesComputed;

      // Add a stroke at the top left, with its source nearby.
      final l1 = doc.retouch.layers.first;
      final added = doc.copyWith(
        retouch: RetouchStack(
          layers: [
            l1.copyWith(
              strokes: [
                ...l1.strokes,
                _rs('new', 'heal', [const Vec2(30, 30), const Vec2(48, 36)], 9, const OffsetToolData(Vec2(30, 25))),
              ],
            ),
            ...doc.retouch.layers.skip(1),
          ],
        ),
      );
      final c0 = ex.debugPatchesComputed;
      final m0 = ex.debugMembranesComputed;
      final t1 = await tiles(added, 0, all, executor: ex);
      expect(ex.debugPatchesComputed - c0, lessThanOrEqualTo(3), reason: 'only the new stroke and the blended patches that intersect it');
      expect(ex.debugMembranesComputed - m0, 1, reason: 'membranes of the new stroke; existing ones are not computed again');
      await expectSame('add a stroke', added, 0, t1);
      expect(listEquals(before[all.first], t1[all.first]), isFalse, reason: 'the new stroke should be visible in the tile at the top left');

      // Delete a stroke in the middle of the first layer.
      final strokes = [...l1.strokes]..removeAt(6);
      final removed = doc.copyWith(
        retouch: RetouchStack(layers: [l1.copyWith(strokes: strokes), ...doc.retouch.layers.skip(1)]),
      );
      final c1 = ex.debugPatchesComputed;
      final t2 = await tiles(removed, 0, all, executor: ex);
      expect(ex.debugPatchesComputed - c1, lessThan(total), reason: 'patches that do not intersect the deleted stroke are not computed again');
      await expectSame('stroke deleted', removed, 0, t2);

      // Changing denoise changes the image below the strokes, so everything is computed again,
      // except the stroke of the snapshot: its image has the denoise of the snapshot.
      final denoised = doc.copyWith(develop: doc.develop.copyWith(denoiseLuma: 40));
      final c2 = ex.debugPatchesComputed;
      final h2 = ex.debugPatchHits;
      final t3 = await tiles(denoised, 0, all, executor: ex);
      expect(ex.debugPatchesComputed - c2, total - 1);
      expect(ex.debugPatchHits - h2, greaterThanOrEqualTo(1), reason: 'the stroke of the snapshot (taken once by each of the two history brushes)');
      await expectSame('denoise changed', denoised, 0, t3);
    }, timeout: const Timeout(Duration(minutes: 15)));

    test('whole-layer renders (preview) use the membrane cache too: adding a heal stroke elsewhere does not compute existing membranes again; the result equals the one without a cache', () async {
      final doc = hardRetouch();
      final heals = doc.retouch.layers
          .expand((l) => l.strokes)
          .whereType<RetouchStroke>()
          .where((s) => s.toolId == 'heal' || s.toolId == 'spotHeal')
          .length;
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      (await ex.render(req(doc, 1))).dispose();
      expect(ex.debugMembranesComputed, heals);
      final l1 = doc.retouch.layers.first;
      final added = doc.copyWith(
        retouch: RetouchStack(
          layers: [
            l1.copyWith(
              strokes: [
                ...l1.strokes,
                _rs('new', 'heal', [const Vec2(30, 30), const Vec2(48, 36)], 9, const OffsetToolData(Vec2(30, 25))),
              ],
            ),
            ...doc.retouch.layers.skip(1),
          ],
        ),
      );
      final r = await ex.render(req(added, 1));
      try {
        expect(ex.debugMembranesComputed, heals + 1);
        expect(ex.debugMembraneHits, heals);
        final fresh = await DocRenderExecutor(shaders).render(req(added, 1));
        try {
          expect(await _bytes(r.image), await _bytes(fresh.image));
        } finally {
          fresh.dispose();
        }
      } finally {
        r.dispose();
      }

      // Insert an earlier clone stroke under the area read by an existing heal stroke, whose
      // membranes then have to be computed again because its segment input changed.
      final heal = l1.strokes.whereType<RetouchStroke>().firstWhere((s) => s.toolId == 'heal');
      final at = heal.stroke.points[0];
      final under = doc.copyWith(
        retouch: RetouchStack(
          layers: [
            l1.copyWith(
              strokes: [
                _rs('under', 'clone', [at, Vec2(at.x + 6, at.y + 4)], 16, const OffsetToolData(Vec2(140, 90))),
                ...l1.strokes,
              ],
            ),
            ...doc.retouch.layers.skip(1),
          ],
        ),
      );
      final before = ex.debugMembranesComputed;
      final r2 = await ex.render(req(under, 1));
      try {
        expect(ex.debugMembranesComputed - before, greaterThanOrEqualTo(1), reason: 'the membranes of the heal stroke that reads the new clone are computed again');
        final fresh = await DocRenderExecutor(shaders).render(req(under, 1));
        final old = await DocRenderExecutor(shaders).render(req(doc, 1));
        try {
          final got = await _bytes(r2.image);
          expect(got, await _bytes(fresh.image), reason: 'the whole-layer render with the cache equals the one without');
          expect(listEquals(got, await _bytes(old.image)), isFalse);
        } finally {
          fresh.dispose();
          old.dispose();
        }
      } finally {
        r2.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('tiny cache budget (constant eviction during a render): still equals the whole layer; the patches / membranes in use are taken first and not affected by eviction', () async {
      tileSize(0);
      final doc = hardRetouch(denoise: 30);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final ex = DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 200 << 10));
      addTearDown(ex.cache!.clear);
      final t1 = await tiles(doc, 0, layer.tiles, executor: ex);
      await expectSame('budget of 1 byte', doc, 0, t1);
      final t2 = await tiles(doc, 0, layer.tiles.reversed.toList(), executor: ex, oneByOne: true);
      await expectSame('budget of 1 byte, tile by tile', doc, 0, t2);
      final r = await ex.render(req(doc, 1));
      final fresh = await DocRenderExecutor(shaders).render(req(doc, 1));
      try {
        expect(await _bytes(r.image), await _bytes(fresh.image), reason: 'same for the membrane cache of the whole-layer entry');
      } finally {
        r.dispose();
        fresh.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 15)));

    test('changing the retouch layer of the snapshot, the opacity of the second layer, or the offset of a stroke in the middle (same id): the result equals the whole layer and differs from before', () async {
      tileSize(0);
      final doc = hardRetouch();
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final all = layer.tiles;
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final base = await tiles(doc, 0, all, executor: ex);

      bool changed(Map<TileId, Uint8List> t) => all.any((id) => !listEquals(base[id], t[id]));

      // Retouch layer of the snapshot: another offset for its clone stroke, which changes what the
      // history brush restores.
      final snap = doc.snapshots[const NodeId('h_snap')]! as HistorySnapshot;
      final sl = snap.retouch.layers.first;
      final s0 = sl.strokes.first as RetouchStroke;
      final snapDoc = doc.copyWith(
        snapshots: {
          const NodeId('h_snap'): HistorySnapshot(
            label: snap.label,
            at: snap.at,
            fromRevision: snap.fromRevision,
            develop: snap.develop,
            retouch: RetouchStack(
              layers: [
                sl.copyWith(
                  strokes: [
                    RetouchStroke(stroke: s0.stroke, toolId: s0.toolId, toolVersion: 1, data: const OffsetToolData(Vec2(120, -150))),
                  ],
                ),
              ],
            ),
          ),
        },
      );
      final t1 = await tiles(snapDoc, 0, all, executor: ex);
      expect(changed(t1), isTrue);
      await expectSame('snapshot changed', snapDoc, 0, t1);

      // Opacity of the second layer.
      final l2 = doc.retouch.layers[1];
      final opDoc = doc.copyWith(
        retouch: RetouchStack(layers: [doc.retouch.layers.first, l2.copyWith(opacity: 0.85)]),
      );
      final t2 = await tiles(opDoc, 0, all, executor: ex);
      expect(changed(t2), isTrue);
      await expectSame('opacity changed', opDoc, 0, t2);

      // Offset of a clone stroke in the middle, with the same id and stroke.
      final l1 = doc.retouch.layers.first;
      final idx = l1.strokes.indexWhere((s) => s is RetouchStroke && s.toolId == 'clone' && l1.strokes.indexOf(s) > 4);
      final c = l1.strokes[idx] as RetouchStroke;
      final moved = [...l1.strokes]
        ..[idx] = RetouchStroke(stroke: c.stroke, toolId: 'clone', toolVersion: 1, data: const OffsetToolData(Vec2(-90, 70)));
      final offDoc = doc.copyWith(
        retouch: RetouchStack(layers: [l1.copyWith(strokes: moved), l2]),
      );
      final t3 = await tiles(offDoc, 0, all, executor: ex);
      expect(changed(t3), isTrue);
      await expectSame('change offset', offDoc, 0, t3);

      // Back to the original document: all hits, same as the first time.
      final c0 = ex.debugPatchesComputed;
      final t4 = await tiles(doc, 0, all, executor: ex);
      expect(ex.debugPatchesComputed, c0);
      expect(changed(t4), isFalse);
    }, timeout: const Timeout(Duration(minutes: 15)));
  });
}
