// Random test of the render cache. Runs a random sequence of edits on a document and checks after
// every step that **the render with the cache matches the cold render bit for bit**. A wrong key
// shows outdated content, which is hard to notice by eye.
//
// Each step does one of these at random:
// - Develop, denoise, sharpen.
// - Local brush: add a stroke, erase, change the last stroke. Local adjustments: add, delete,
//   change their settings and components, drag gradient handles.
// - Retouch: add clone / heal / spot heal (with and without a source) / history brush, delete a
//   stroke, change its offset, change a layer, store a snapshot.
// - Geometry: crop, straighten, rotate by 90°, flip, perspective, lens.
// - Undo / redo to any document in the history, zoom (another LOD), pan (other visible tiles).
// - A live stroke: opens a session on the visible tiles, with or without images, in random frames,
//   then commits or cancels. The comparison below also covers what the session puts into the cache.
//
// Then one executor, whose cache lives through all steps, renders the visible tiles, and every few
// steps also the whole preview and a mask view. All are compared bit for bit with a new executor
// without a cache.
//
// Seeds are fixed; a failure prints seed, step and edits, so it can be replayed. Some seeds have a
// very small budget (constant eviction), some simulate the memory floor on Android, where the cache
// may not grow or is cleared. RANDOM_STEPS sets the number of steps (default 90) for each of 4
// seeds. Also in the cache group of the device suite.
import 'dart:math' as math;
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
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/random_session.dart';
import '../../helpers/render_helpers.dart';

const int _w = 480, _h = 320;
const int _steps = int.fromEnvironment('RANDOM_STEPS', defaultValue: 90);

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    source = CanonicalSource(image, sourceOf(_w, _h));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  EditDocument start() {
    final d = sampleDocs(_w, _h)['locals']!;
    return d.copyWith(
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_c0', [const Vec2(120, 90), const Vec2(150, 110)], radius: 12),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(90, 40)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// [start] with 40 short strokes before those of the first brush component, so that a changed
  /// stroke has strokes before and after it that touch it.
  EditDocument crowded() {
    final rnd = math.Random(1), d = start();
    final l = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final b = l.components.whereType<BrushComponent>().first;
    final more = [
      for (var i = 0; i < 40; i++)
        () {
          final p = Vec2(rnd.nextDouble() * _w, rnd.nextDouble() * _h);
          return strokeOf('s_m$i', [p, p + Vec2(20, 30 * rnd.nextDouble())], radius: 6 + 20 * rnd.nextDouble(), flow: 0.6);
        }(),
    ];
    return d.updateLocal(l.id, (l) => l.updateComponent(b.id, (_) => b.copyWith(strokes: [...more, ...b.strokes])));
  }

  /// Runs a random session with the cache from [make]. [memory] gives the available memory of the
  /// system after every step, to simulate the hard floor on Android. [gated] adds Auto Mask
  /// parameters to the brush component of the first document.
  Future<void> session(
    int seed, {
    required TileCache Function(RandomEditSession s, int? Function() avail) make,
    int componentKinds = 5,
    bool strokeEdits = false,
    bool gated = false,
  }) async {
    final first = strokeEdits ? crowded() : start();
    final s = RandomEditSession(
      seed,
      gated ? withAutoMask(first) : first,
      w: _w,
      h: _h,
      componentKinds: componentKinds,
      strokeEdits: strokeEdits,
    );
    int? avail;
    final cache = make(s, () => avail);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final plain = DocRenderExecutor(shaders);
    var tilesCompared = 0, wholes = 0, masks = 0, lives = 0;

    String where(int i) => 'seed $seed, step $i (${s.log.isEmpty ? 'start' : s.log.last})\nlast edits: ${s.log.skip(math.max(0, s.log.length - 12)).join(' → ')}';

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor e, List<TileId> ids, {bool transient = false}) async {
      final images = <TileId, ui.Image>{};
      await e.renderTiles(
        DocRenderRequest(
          document: s.doc,
          purpose: DocPurpose.viewport,
          source: source,
          outputLod: s.lod,
          transient: transient,
        ),
        ids,
        (id, img) => images[id] = img,
      );
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<void> whole(int i, DocPurpose purpose, {NodeId? mask, int lod = 1}) async {
      final r = DocRenderRequest(document: s.doc, purpose: purpose, source: source, outputLod: lod, maskLocal: mask);
      final a = await ex.render(r);
      final b = await plain.render(r);
      try {
        expect(listEquals(await _pixels(a.image), await _pixels(b.image)), isTrue, reason: '${purpose.name} whole image: ${where(i)}');
      } finally {
        a.dispose();
        b.dispose();
      }
    }

    /// Paints a live stroke. Returns false when the document has no brush component and nothing was
    /// done.
    Future<bool> liveStroke() async {
      final at = s.brushTarget();
      if (at == null) return false;
      final p = placeInto(at.local, at.comp);
      final ids = s.visible();
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, s.lod);
      final req = DocRenderRequest(document: s.doc, purpose: DocPurpose.viewport, source: source, outputLod: s.lod);
      // Images of the targets: all, half or none. The session draws targets without an image as a
      // whole.
      final images = <TileId, ui.Image>{};
      final give = s.rnd.nextInt(3);
      if (give < 2) await ex.renderTiles(req, ids, (id, img) => images[id] = img);
      final LiveSession session;
      try {
        session = await ex.beginLive(
          req,
          apply: p.apply,
          targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: give == 0 || id.ix.isEven ? images[id] : null),
          ],
        );
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
      final points = 3 + s.rnd.nextInt(44);
      final stroke = s.liveStroke(points);
      for (var n = 0; n < points;) {
        n = math.min(points, n + 1 + s.rnd.nextInt(15));
        (await session.update(strokePrefix(stroke, n)))?.dispose();
      }
      if (s.rnd.nextInt(4) == 0) {
        session.cancel();
        s.log.add('live stroke: cancelled');
        return true;
      }
      final fin = strokeCommitted(stroke);
      final promo = await session.commit(fin);
      await promo.coverageStored;
      promo.dispose();
      lives++;
      s.commit('live stroke ($points points, ${promo.finals.length} tiles promoted)', p.apply(s.doc, fin));
      return true;
    }

    for (var i = 0; i <= _steps; i++) {
      if (i > 0 && !(s.rnd.nextInt(6) == 0 && await liveStroke())) s.step();
      // Simulated memory: now and then below the limits where the cache may not grow or is cleared,
      // then back up.
      avail = switch (s.rnd.nextInt(12)) {
        0 => 1800 << 20,
        1 => 1200 << 20,
        _ => 6000 << 20,
      };
      cache.debugForgetMemoryReading();

      final ids = s.visible();
      // Transient and final renders may differ (with denoise, the first denoises on the level
      // itself and the second downsamples from full size), so the cold render uses the same
      // request. Steps that keep changing the same stroke alternate between the two.
      final dragging = s.strokeEditsLeft > 0 ? s.strokeEditsLeft.isOdd : s.rnd.nextInt(5) == 0;
      final a = await tiles(ex, ids, transient: dragging);
      final b = await tiles(plain, ids, transient: dragging);
      expect(a.keys.toSet(), ids.toSet(), reason: where(i));
      for (final id in ids) {
        tilesCompared++;
        if (!listEquals(a[id], b[id])) {
          fail('tile $id (LOD ${s.lod}) differs between cached and cold: ${where(i)}');
        }
      }
      if (i % 4 == 0) {
        wholes++;
        await whole(i, DocPurpose.viewport, lod: 1 + s.rnd.nextInt(2));
      }
      if (i % 5 == 0) {
        // Mask view: local adjustments with a mask in the graph, including new ones without an
        // effect yet.
        final shown = [
          for (final l in s.editableLocals)
            if (DocGraphBuilder.build(s.doc, maskLocal: l.id).maskEnd.containsKey(l.id)) l.id,
        ];
        if (shown.isNotEmpty) {
          masks++;
          await whole(i, DocPurpose.maskView, mask: s.pick(shown));
        }
      }
    }
    // ignore: avoid_print
    print(
      'seed $seed: $_steps steps ($lives live strokes committed), compared $tilesCompared tiles, $wholes whole images, $masks mask views;'
      ' cache ${cache.length} entries ${(cache.bytes / (1 << 20)).toStringAsFixed(1)} MB,'
      ' ${cache.hits} hits, ${cache.evictions} evictions, refused by memory ${cache.refusedByMemory} / cleared ${cache.clearedByMemory}',
    );
  }

  for (final seed in [1, 2, 3, 4]) {
    test('random edits (seed $seed): cached matches cold', () async {
      await session(
        seed,
        make: (s, avail) => switch (seed % 4) {
          // A very small budget: constant eviction during a render.
          2 => TileCache(budgetBytes: 600 << 10, availableMemory: () => null),
          // Memory floor on Android: the available memory goes up and down.
          3 => TileCache(
            budgetBytes: 64 << 20,
            stopBelowBytes: TileCache.androidStopBelowBytes,
            clearBelowBytes: TileCache.androidClearBelowBytes,
            availableMemory: avail,
          ),
          _ => TileCache(availableMemory: () => null),
        },
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  for (final seed in [5, 6]) {
    test('random edits (seed $seed, brush component with a color gate): cached matches cold', () async {
      await session(
        seed,
        gated: true,
        strokeEdits: seed == 6,
        make: (s, avail) => seed.isEven
            ? TileCache(budgetBytes: 600 << 10, availableMemory: () => null)
            : TileCache(availableMemory: () => null),
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  test('random edits (seed 5, components include a color range): cached matches cold', () async {
    await session(5, componentKinds: 6, make: (s, avail) => TileCache(availableMemory: () => null));
  }, timeout: const Timeout(Duration(minutes: 30)));

  for (final seed in [6, 7, 8]) {
    test('random edits (seed $seed, changing painted strokes: size, hardness, flow, several times in a row): cached matches cold', () async {
      await session(
        seed,
        strokeEdits: true,
        make: (s, avail) => seed == 7
            ? TileCache(budgetBytes: 600 << 10, availableMemory: () => null)
            : TileCache(availableMemory: () => null),
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }

  // History restore: add / delete it, use another snapshot, change the current develop, add a
  // stroke to its brush, write back a spot heal in the snapshot, undo / redo, with transient and
  // final renders alternating. After every step cached matches cold, for tiles and the whole layer.
  group('history restore', () {
    const hr = NodeId('l_hr'), spotId = NodeId('s_hr_spot');

    EditDocument first() {
      final d = historyRestoreDocs(_w, _h)['restore']!;
      const id = NodeId('h_r1');
      final snap = d.snapshots[id]! as HistorySnapshot;
      final spot = RetouchStroke(
        stroke: strokeOf(spotId.value, [const Vec2(_w / 2 + 20, _h / 2 + 10)], radius: 9),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: SpotHealData.pending,
      );
      final retouch = EditDocument(source: d.source, retouch: snap.retouch).appendRetouchStroke(spot).retouch;
      return d.copyWith(snapshots: {...d.snapshots, id: snap.withRetouch(retouch)});
    }

    // With cells, the snapshot picture is computed in small cells: rectangles of the subgraph are
    // smaller than those of the current document, and checkpoints with equal keys are cut from its
    // entries.
    for (final (seed, cells) in [(1, false), (2, false), (3, false), (4, true), (5, true)]) {
      test('random edits (seed $seed${cells ? ', snapshot picture in cells' : ''}): cached matches cold', () async {
        if (cells) {
          DocRenderExecutor.debugHistoryCropCell = 32;
          DocRenderExecutor.debugSplitSnapshot = true;
          addTearDown(() {
            DocRenderExecutor.debugHistoryCropCell = null;
            DocRenderExecutor.debugSplitSnapshot = null;
          });
        }
        final rnd = math.Random(seed);
        final cache = TileCache();
        final warm = DocRenderExecutor(shaders, cache: cache);
        final history = [first()];
        var at = 0;
        final removed = <LocalAdjustment>[];
        var strokes = 0;
        for (var step = 0; step < 24; step++) {
          var d = history[at];
          final op = rnd.nextInt(7);
          final i = d.locals.indexWhere((l) => l.id == hr);
          EditDocument mapHr(LocalAdjustment Function(LocalAdjustment l) f) =>
              d.copyWith(locals: [for (final l in d.locals) l.id == hr ? f(l) : l]);
          switch (op) {
            case 0: // Delete / put back (in the middle).
              if (i >= 0) {
                removed.add(d.locals[i]);
                d = d.copyWith(locals: [...d.locals]..removeAt(i));
              } else if (removed.isNotEmpty) {
                d = d.copyWith(locals: [...d.locals]..insert(1, removed.removeLast()));
              }
            case 1: // Use another snapshot.
              if (i >= 0) {
                final cur = (d.locals[i].effect as HistoryRestoreEffect).snapshotId.value;
                d = mapHr((l) => l.copyWith(effect: HistoryRestoreEffect(NodeId(cur == 'h_r1' ? 'h_r0' : 'h_r1'))));
              }
            case 2: // Change the current develop.
              d = d.copyWith(develop: d.develop.copyWith(exposure: rnd.nextDouble() * 2 - 1));
            case 3: // Add a stroke to its brush.
              if (i >= 0) {
                final p = Vec2(rnd.nextDouble() * _w, rnd.nextDouble() * _h);
                final stroke = strokeOf('s_hr_x${strokes++}', [p, p + const Vec2(40, 25)], radius: 20 + rnd.nextDouble() * 30);
                d = mapHr((l) {
                  final b = l.components.first as BrushComponent;
                  return l.copyWith(components: [b.copyWith(strokes: [...b.strokes, stroke]), ...l.components.skip(1)]);
                });
              }
            case 4: // Write back the spot heal in the snapshot (only the first time has something to write).
              d = d.withSpotHealOffset(spotId, const Vec2(60, -30));
            case 5: // Undo.
              if (at > 0) at--;
              d = history[at];
            case 6: // Redo.
              if (at < history.length - 1) at++;
              d = history[at];
          }
          if (!identical(d, history[at])) {
            history
              ..removeRange(at + 1, history.length)
              ..add(d);
            at = history.length - 1;
          }
          final transient = rnd.nextInt(4) == 0;
          DocRenderRequest req(DocPurpose purpose, int lod) =>
              DocRenderRequest(document: d, purpose: purpose, source: source, outputLod: lod, transient: transient);
          final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
          final ids = [for (final t in layer.tiles) if (rnd.nextInt(3) > 0) t];
          Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex) async {
            final out = <TileId, Uint8List>{};
            final images = <TileId, ui.Image>{};
            await ex.renderTiles(req(DocPurpose.viewport, 0), ids, (id, img) => images[id] = img);
            for (final e in images.entries) {
              out[e.key] = await _pixels(e.value);
              e.value.dispose();
            }
            return out;
          }

          final a = await tiles(warm), b = await tiles(DocRenderExecutor(shaders));
          expect(a.keys.toSet(), b.keys.toSet());
          for (final id in ids) {
            expect(a[id], b[id], reason: 'seed $seed step $step (edit $op, transient $transient) tile $id');
          }
          final wa = await warm.render(req(DocPurpose.viewport, 1));
          final wb = await DocRenderExecutor(shaders).render(req(DocPurpose.viewport, 1));
          expect(await _pixels(wa.image), await _pixels(wb.image), reason: 'seed $seed step $step (edit $op) whole layer');
          wa.dispose();
          wb.dispose();
        }
        expect(cache.sizesOf(CacheKind.snapshot), isNotEmpty);
        if (cells) expect(warm.debugSnapshotCrops, greaterThan(0));
        cache.clear();
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  });

  // ---- Request properties that affect pixels but are not in the keys ----
  //
  // A request property that affects pixels must either enter the key or be passed on from a request
  // to its child requests. These sequences check it, comparing every step bit for bit with the same
  // request without a cache:
  // - A history brush refers to a snapshot with denoise that the current document lacks: transient
  //   renders (denoise on the level itself) and final ones (full size, then downsample) alternate,
  //   as tiles and whole layer, and tiles match the whole layer for the same request.
  // - Render without full-size pixels first, then attach them to the same image: matches a cold
  //   render that had them from the start.
  // - A final render after a transient one and after `prewarmIntermediates`, which computes like a
  //   transient request and stores normal entries.
  group('request properties and the cache', () {
    const lod = 1;
    final info = sourceOf(_w, _h);

    /// Every call creates new objects. The choice of a spot heal source is memoized per stroke
    /// object, so a really cold render needs another document.
    RetouchStroke clone() => RetouchStroke(
      stroke: strokeOf('s_c', [const Vec2(120, 90), const Vec2(200, 130)], radius: 30),
      toolId: 'clone',
      toolVersion: 1,
      data: const OffsetToolData(Vec2(90, 40)),
    );

    /// A history brush refers to a snapshot with denoise that the current document lacks.
    EditDocument histDoc() => EditDocument(
      source: info,
      develop: const DevelopParams(exposure: 0.3),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r'),
            strokes: [
              clone(),
              RetouchStroke(
                stroke: strokeOf('s_h', [const Vec2(100, 100), const Vec2(380, 220)], radius: 40),
                toolId: 'history',
                toolVersion: 1,
                data: const HistoryToolData(snapshotId: NodeId('h')),
              ),
            ],
          ),
        ],
      ),
      snapshots: {
        const NodeId('h'): HistorySnapshot(
          label: 'h',
          at: DateTime.utc(2026, 11, 1),
          fromRevision: 1,
          develop: const DevelopParams(denoiseLuma: 70, denoiseColor: 50),
        ),
      },
    );

    /// The current document has denoise, retouch and a local adjustment.
    EditDocument denoiseDoc() => EditDocument(
      source: info,
      develop: const DevelopParams(exposure: 0.2, denoiseLuma: 60, denoiseColor: 40),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(id: const NodeId('r'), strokes: [clone()]),
        ],
      ),
      locals: sampleDocs(_w, _h)['locals']!.locals,
    );

    /// Spot heals without a source yet (small radius, searched at full size), spread over the
    /// picture.
    EditDocument spotDoc() => EditDocument(
      source: info,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r'),
            strokes: [
              for (final (i, at) in const [Vec2(101, 77), Vec2(233, 151), Vec2(350, 90), Vec2(160, 250), Vec2(410, 262)].indexed)
                RetouchStroke(
                  stroke: strokeOf('s_sp$i', [at], radius: 5 + i * 0.5),
                  toolId: 'spotHeal',
                  toolVersion: 1,
                  data: SpotHealData.pending,
                ),
            ],
          ),
        ],
      ),
    );

    /// A document that needs resampling and reads a finer canonical level.
    EditDocument straightenDoc() => EditDocument(
      source: info,
      develop: const DevelopParams(exposure: 0.2),
      geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 3)),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(id: const NodeId('r'), strokes: [clone()]),
        ],
      ),
    );

    DocRenderRequest req(EditDocument d, CanonicalSource src, int k, {bool transient = false}) =>
        DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: src, outputLod: k, transient: transient);

    Future<Map<TileId, Uint8List>> tilesOf(DocRenderExecutor e, DocRenderRequest r) async {
      final layer = DocRenderExecutor.outputLayer(r.document, DocPurpose.viewport, r.outputLod!);
      final images = <TileId, ui.Image>{};
      await e.renderTiles(r, layer.tiles, (id, img) => images[id] = img);
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<Uint8List> wholeOf(DocRenderExecutor e, DocRenderRequest r) async {
      final res = await e.render(r);
      try {
        return await _pixels(res.image);
      } finally {
        res.dispose();
      }
    }

    void sameTiles(Map<TileId, Uint8List> a, Map<TileId, Uint8List> b, String what) {
      expect(a.keys.toSet(), b.keys.toSet(), reason: what);
      for (final id in a.keys) {
        if (!listEquals(a[id], b[id])) fail('$what: tile $id differs');
      }
    }

    /// Checks that the tiles match their part of the whole-layer render [whole] bit for bit.
    void tilesMatchWhole(Map<TileId, Uint8List> t, Uint8List whole, DocRenderRequest r, String what) {
      final layer = DocRenderExecutor.outputLayer(r.document, DocPurpose.viewport, r.outputLod!);
      final lw = layer.bounds.width;
      for (final en in t.entries) {
        final rect = layer.rectOf(en.key);
        for (var y = 0; y < rect.height; y++) {
          for (var x = 0; x < rect.width * 4; x++) {
            if (whole[((rect.top + y) * lw + rect.left) * 4 + x] != en.value[y * rect.width * 4 + x]) {
              fail('$what: tile ${en.key} differs from the whole layer at (${rect.left + x ~/ 4}, ${rect.top + y})');
            }
          }
        }
      }
    }

    /// Renders [steps] in order with one cached executor [ex] (each step: transient or not, tiles
    /// or whole layer) and compares each with the same request without a cache.
    ///
    /// [cold] gives the document for the cold render, by default the same one.
    Future<void> sequence(
      String what,
      DocRenderExecutor ex,
      EditDocument d,
      CanonicalSource src,
      List<(bool transient, bool whole)> steps, {
      EditDocument Function()? cold,
      int k = lod,
    }) async {
      for (final (i, (transient, whole)) in steps.indexed) {
        final r = req(d, src, k, transient: transient);
        final c = req(cold?.call() ?? d, src, k, transient: transient);
        final label = '$what, step ${i + 1} (${transient ? 'transient' : 'final'}, ${whole ? 'whole layer' : 'tiles'})';
        if (whole) {
          expect(listEquals(await wholeOf(ex, r), await wholeOf(DocRenderExecutor(shaders), c)), isTrue, reason: label);
        } else {
          sameTiles(await tilesOf(ex, r), await tilesOf(DocRenderExecutor(shaders), c), label);
        }
      }
    }

    TileCache newCache() {
      final c = TileCache(availableMemory: () => null);
      addTearDown(c.clear);
      return c;
    }

    test('history brush of a snapshot with denoise that the current document lacks: with transient and final renders alternating, cached matches cold and tiles match the whole layer', () async {
      final d = histDoc();
      // The two ways to denoise the snapshot do differ at this level, otherwise this measures
      // nothing.
      final a = await wholeOf(DocRenderExecutor(shaders), req(d, source, lod));
      final b = await wholeOf(DocRenderExecutor(shaders), req(d, source, lod, transient: true));
      expect(listEquals(a, b), isFalse, reason: 'content restored by the history brush: denoise at full size and downsample ≠ denoise on the level itself');
      // For the same request, tiles match the whole layer.
      for (final transient in [false, true]) {
        final r = req(d, source, lod, transient: transient);
        tilesMatchWhole(
          await tilesOf(DocRenderExecutor(shaders), r),
          transient ? b : a,
          r,
          transient ? 'transient' : 'final',
        );
      }
      const t = true, f = false;
      for (final (name, steps) in <(String, List<(bool, bool)>)>[
        ('transient, then final (tiles)', [(t, f), (f, f), (t, f)]),
        ('final, then transient (tiles)', [(f, f), (t, f), (f, f)]),
        ('transient, then final (whole layer)', [(t, t), (f, t), (t, t)]),
        ('tiles and whole layer alternating', [(t, f), (f, t), (t, t), (f, f)]),
        ('whole layer first', [(f, t), (t, f), (f, f), (t, t)]),
      ]) {
        await sequence(name, DocRenderExecutor(shaders, cache: newCache()), d, source, steps);
      }
    });

    test('rendering without full-size pixels first and then attaching them to the same image matches a cold render that had them from the start', () async {
      // Like a RAW: the UI holds level 1 of the pyramid and the full-size pixels are in memory (not
      // attached yet).
      final px = await sourcePixelsOf(image);
      final level = await pyramidLevelFromPixels(shaders, px, 1);
      SourcePixels.attach(level, null);
      addTearDown(() {
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final src = CanonicalSource(level, info);
      const f = false, t = true;
      final docs = <(String, EditDocument Function())>[
        ('history brush + snapshot with denoise', histDoc),
        ('document with denoise', denoiseDoc),
        ('spot heals without a source', spotDoc),
        ('document that needs resampling', straightenDoc),
      ];
      // A cache and an executor for every document, which first draw all kinds of requests without
      // the pixels.
      final sessions = <(String, EditDocument, EditDocument Function(), DocRenderExecutor)>[];
      const steps = [(f, f), (f, t), (t, f), (t, t)];
      for (final (name, make) in docs) {
        final d = make();
        final ex = DocRenderExecutor(shaders, cache: newCache());
        expect(src.pixels, isNull);
        for (final k in [1, 2]) {
          await sequence('$name, without pixels, LOD $k', ex, d, src, steps, cold: make, k: k);
        }
        sessions.add((name, d, make, ex));
      }
      // The pixels arrive and are attached to the same image; the identity of the source stays and
      // the cache is not cleared.
      SourcePixels.attach(level, px);
      expect(src.pixels, isNotNull);
      for (final (name, d, make, ex) in sessions) {
        for (final k in [1, 2]) {
          await sequence('$name, with pixels attached, LOD $k', ex, d, src, steps, cold: make, k: k);
        }
      }
    });

    test('final renders after transient ones and after prewarmIntermediates: cached matches cold', () async {
      const f = false, t = true;
      for (final (name, make) in <(String, EditDocument Function())>[
        ('history brush + snapshot with denoise', histDoc),
        ('document with denoise', denoiseDoc),
        ('spot heals without a source', spotDoc),
        ('document that needs resampling', straightenDoc),
      ]) {
        final d = make();
        // Prepare intermediates: computed like a transient request and stored as normal entries.
        final ex = DocRenderExecutor(shaders, cache: newCache());
        final r = req(d, source, lod, transient: true);
        final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
        final warmed = await ex.prewarmIntermediates(r, layer.tiles);
        expect(warmed.rendered, greaterThan(0), reason: name);
        await sequence('$name, after preparation', ex, d, source, [(f, f), (t, f), (f, t), (t, t)], cold: make);
        // Transient whole layer / tiles first.
        await sequence(
          '$name, transient first',
          DocRenderExecutor(shaders, cache: newCache()),
          d,
          source,
          [(t, t), (t, f), (f, f), (f, t)],
          cold: make,
        );
      }
    });

    test('a live session promotes by the request it opened with: when pixels are attached while painting, or for a transient request, cached matches cold after release', () async {
      const f = false, t = true;
      const steps = [(f, f), (f, t), (t, f), (t, t)];
      const local = NodeId('l_brush'), comp = NodeId('c_brush');
      final locals = sampleDocs(_w, _h)['locals']!.locals;
      final place = placeInto(local, comp);
      final docs = <(String, EditDocument Function())>[
        ('document with denoise', denoiseDoc),
        ('document that needs resampling', () => straightenDoc().copyWith(locals: locals)),
      ];

      /// Opens a live session for [d] on [ex] with the properties of [r], paints a stroke (calling
      /// [midway] on the way) and releases it. Returns the committed document.
      Future<EditDocument> paint(
        DocRenderExecutor ex,
        EditDocument d,
        DocRenderRequest r,
        int seed, {
        void Function()? midway,
      }) async {
        final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, r.outputLod!);
        final session = await ex.beginLive(
          r,
          apply: place.apply,
          targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id))],
        );
        final stroke = walkStroke(
          seed,
          const Vec2(_w / 2, _h / 2),
          within: const ui.Rect.fromLTWH(40, 40, _w - 80, _h - 80),
          points: 40,
          radius: 14,
        );
        try {
          (await session.update(strokePrefix(stroke, 20)))?.dispose();
          midway?.call();
          (await session.update(strokePrefix(stroke, 40)))?.dispose();
          final fin = strokeCommitted(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          promo.dispose();
          return place.apply(d, fin);
        } finally {
          session.cancel();
        }
      }

      // This is about the promoted keys, so every frame gives a real result and update waits for
      // what is not ready.
      LiveSession.debugWaitForCoverage = true;
      addTearDown(() => LiveSession.debugWaitForCoverage = false);

      // Pixels are attached while painting (RAW: the UI holds level 1 of the pyramid).
      final px = await sourcePixelsOf(image);
      final level = await pyramidLevelFromPixels(shaders, px, 1);
      addTearDown(() {
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final src = CanonicalSource(level, info);
      for (final (name, make) in docs) {
        SourcePixels.attach(level, null);
        final d = make();
        final ex = DocRenderExecutor(shaders, cache: newCache());
        // The document before the stroke was drawn with all kinds of requests without pixels, so
        // its checkpoints are cached.
        await sequence('$name, without pixels', ex, d, src, steps, cold: make);
        final committed = await paint(ex, d, req(d, src, lod), 81, midway: () => SourcePixels.attach(level, px));
        expect(src.pixels, isNotNull);
        for (final k in [1, 2]) {
          await sequence('$name, pixels attached while painting, after release, LOD $k', ex, committed, src, steps, k: k);
        }
      }

      // Session opened from a transient request, with a full-size standard photo, where the two
      // ways of denoising give different pixels.
      for (final (name, make) in docs) {
        final d = make();
        final ex = DocRenderExecutor(shaders, cache: newCache());
        final committed = await paint(ex, d, req(d, source, lod, transient: true), 82);
        await sequence('$name, session from a transient request, after release', ex, committed, source, steps);
        // The other way round: after a session from a final request, transient requests must not
        // get its pixels.
        final ex2 = DocRenderExecutor(shaders, cache: newCache());
        final committed2 = await paint(ex2, d, req(d, source, lod), 83);
        await sequence('$name, session from a final request, after release', ex2, committed2, source, [(t, f), (t, t), (f, f), (f, t)]);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('full-size pixels attached in the middle of a render: its keys and pixels are those without them, and later renders with them match a cold render', () async {
      // A request reads only once whether there are pixels, so its keys (canonical layer, source
      // levels, child renders of snapshots) and its pixels belong to the same moment. Asking the
      // source again midway would store a level enlarged from the small image under the key with
      // pixels, and later renders would keep hitting it.
      final px = await sourcePixelsOf(image);
      final level = await pyramidLevelFromPixels(shaders, px, 1);
      SourcePixels.attach(level, null);
      addTearDown(() {
        DocRenderExecutor.debugStepDelay = null;
        SourcePixels.attach(level, null);
        level.dispose();
        px.release();
      });
      final src = CanonicalSource(level, info);
      const f = false, t = true;
      for (final (name, make) in <(String, EditDocument Function())>[
        ('document that needs resampling', straightenDoc),
        ('document with denoise', denoiseDoc),
        ('history brush + snapshot with denoise', histDoc),
      ]) {
        for (final whole in [true, false]) {
          for (final k in [0, 1, 2]) {
            final what = '$name, ${whole ? 'whole layer' : 'tiles'}, LOD $k';
            SourcePixels.attach(level, null);
            final d = make();
            // Reference: cold render without pixels.
            final coldWhole = whole ? await wholeOf(DocRenderExecutor(shaders), req(make(), src, k)) : null;
            final coldTiles = whole ? null : await tilesOf(DocRenderExecutor(shaders), req(make(), src, k));
            final ex = DocRenderExecutor(shaders, cache: newCache());
            // Attach the pixels at the first checkpoint of this render, whose execution was created
            // without them.
            var attached = false;
            DocRenderExecutor.debugStepDelay = () async {
              if (attached) return;
              attached = true;
              SourcePixels.attach(level, px);
            };
            final Uint8List? gotWhole;
            final Map<TileId, Uint8List>? gotTiles;
            try {
              gotWhole = whole ? await wholeOf(ex, req(d, src, k)) : null;
              gotTiles = whole ? null : await tilesOf(ex, req(d, src, k));
            } finally {
              DocRenderExecutor.debugStepDelay = null;
            }
            expect(attached, isTrue, reason: '$what: this render passed no checkpoint');
            expect(src.pixels, isNotNull);
            if (whole) {
              expect(listEquals(gotWhole, coldWhole), isTrue, reason: '$what: the render with pixels attached midway ≠ cold render without pixels');
            } else {
              sameTiles(gotTiles!, coldTiles!, '$what: render with pixels attached midway against the cold render without pixels');
            }
            // Later, with the pixels there: all kinds of requests on the same cache match a cold
            // render that had them from the start.
            for (final k2 in [k, if (k != 1) 1]) {
              await sequence('$what, later at LOD $k2', ex, d, src, [(f, whole), (f, !whole), (t, f), (t, t)], cold: make, k: k2);
            }
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}
