// Live sessions: every frame while painting is the final result, and release promotes it into the
// cache.
//
// A synthetic stroke is fed frame by frame to the session from `DocRenderExecutor.beginLive`. The
// picture is the image of every target (tiles, or one for the whole layer) before the stroke,
// replaced by what the session returns (whole images with the patches merged). The tests check:
// - The last frame before commit matches a cold render after it bit for bit, across stroke
//   settings, documents, geometry, LODs and targets.
// - Every few frames the picture matches the cold render of the document with that prefix of the
//   stroke.
// - After commit, rendering the committed document with the cache runs no node and matches the
//   session and the cold render. Coverage in output space and on the canonical layer is promoted
//   too, so changing the amount of the local adjustment runs no warp and draws no strokes.
// - After a cancel the cache has as many entries as after opening the session, no image handles are
//   alive, and the document before the stroke still hits the cache.
// - Undo right after commit shows the original tiles without residue.
// - When the viewport changes while painting (level or targets), another session continues and
//   still matches the cold render.
//
// Other groups cover strokes that change the structure of the graph, neutral local adjustments, the
// mask hint, targets without an image or with an outdated one, strokes that leave the targets, and
// the size of the patches. For history restore, the snapshot picture is a checkpoint held by the
// session: the session is not ready without it, and once ready no frame creates a child execution
// or computes anything in the subgraph.
//
// Also runs on devices (live group of the device suite): `fvm flutter run
// test/render/v2/live_session_test.dart -d <device>`
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/mask_fold.dart' show maskFoldGroups;
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/render/raster/stroke_fold.dart';
import 'package:lightkiln/retouch/retouch_runtime.dart' show healHaloForRadius;

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/test_lut.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;

const int kW = 768, kH = 512;
const _local = NodeId('l_brush'), _comp = NodeId('c_brush');

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// The first [n] points of a stroke, as a view of the same buffer like the sampler hands them over.
Stroke _prefix(Stroke s, int n) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.sublistView(s.points.xy, 0, 2 * n),
    pressure: Uint8List.sublistView(s.points.pressure, 0, n),
    dt: Uint16List.sublistView(s.points.dt, 0, n),
  ),
);

/// The stroke as committed: its points are a copy, as `StrokeInputSampler.toStrokePoints` makes one
/// too.
Stroke _committed(Stroke s) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.fromList(s.points.xy),
    pressure: Uint8List.fromList(s.points.pressure),
    dt: Uint16List.fromList(s.points.dt),
  ),
);

/// [s] with pressure 0.2 → 0.8 → 0.2, and the mapping written for a pen stroke with both options on
/// (gamma curve, minimum for size and flow).
Stroke _pressed(Stroke s, {double minSize = 0.2}) {
  final n = s.points.length;
  return s.copyWith(
    pressure: PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: minSize, minFlow: 0.1),
    points: StrokePoints.fromVecs(
      [...s.points.points],
      pressure01: [for (var i = 0; i < n; i++) 0.2 + 0.6 * (1 - (2 * i / (n - 1) - 1).abs())],
    ),
  );
}

/// Synthetic stroke: a random walk from [from] (C coordinates) with [points] points about [step] C
/// pixels apart and random pressure.
Stroke _walk(
  int seed,
  Vec2 from, {
  int points = 90,
  double step = 5,
  double radius = 12,
  double hardness = 0.7,
  double flow = 1,
  double opacity = 1,
  StrokeMode mode = StrokeMode.paint,
  PressureMapping pressure = PressureMapping.none,
  ui.Rect? within,
}) {
  final r = math.Random(seed);
  final b = within ?? const ui.Rect.fromLTWH(30, 30, kW - 60, kH - 60);
  var x = from.x, y = from.y;
  var th = r.nextDouble() * 2 * math.pi;
  var p = 0.3 + 0.5 * r.nextDouble();
  final pts = <Vec2>[], pr = <double>[];
  for (var i = 0; i < points; i++) {
    pts.add(Vec2(x, y));
    pr.add(p);
    th += (r.nextDouble() - 0.5) * 0.8;
    final s = step * (0.5 + r.nextDouble());
    x += math.cos(th) * s;
    y += math.sin(th) * s;
    if (x < b.left || x > b.right) {
      th = math.pi - th;
      x = x.clamp(b.left, b.right);
    }
    if (y < b.top || y > b.bottom) {
      th = -th;
      y = y.clamp(b.top, b.bottom);
    }
    p = (p + (r.nextDouble() - 0.5) * 0.3).clamp(0.05, 1.0);
  }
  return Stroke(
    id: const NodeId('s_live'),
    mode: mode,
    radius: radius,
    hardness: hardness,
    flow: flow,
    opacity: opacity,
    pressure: pressure,
    points: StrokePoints.fromVecs(pts, pressure01: pr),
  );
}

/// A stroke of 1500 points scribbled in a small area in the middle of the picture (or in [within]),
/// where dozens of blocks overlap.
Stroke _scrub(int seed, {double radius = 14, ui.Rect? within}) => _walk(
  seed,
  const Vec2(kW / 2, kH / 2),
  points: 1500,
  step: 7,
  radius: radius,
  hardness: 0.6,
  flow: 0.4,
  pressure: const PressureMapping(size: true, flow: true, minSize: 0.3),
  within: within ?? const ui.Rect.fromLTWH(kW / 2 - 60, kH / 2 - 45, 120, 90),
);

/// Appends a stroke to brush component [comp] of local adjustment [local], as
/// `LocalAdjustmentActions.addStroke` does.
LiveStrokeApply _into([NodeId local = _local, NodeId comp = _comp]) =>
    (d, s) => d.updateLocal(
      local,
      (l) => l.updateComponent(comp, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
    );

/// Appends a clone stroke with the sampling offset [offset] (C pixels) to the last retouch layer,
/// as the overlay does on commit.
///
/// Without a retouch layer it adds one with a fixed id, because apply must be a pure function.
LiveStrokeApply _clone(Vec2 offset) => (d, s) => d.appendRetouchStroke(
  RetouchStroke(stroke: s, toolId: 'clone', toolVersion: 1, data: OffsetToolData(offset)),
  newLayerId: const NodeId('r_live'),
);

/// Appends a heal stroke with the sampling offset [offset] (C pixels) to the last retouch layer, or
/// to a new one if there is none.
LiveStrokeApply _heal(Vec2 offset) => (d, s) => d.appendRetouchStroke(
  RetouchStroke(stroke: s, toolId: 'heal', toolVersion: 1, data: OffsetToolData(offset)),
  newLayerId: const NodeId('r_live'),
);

LiveStrokeApply _history(NodeId id, HistorySnapshot? snapshot) => (d, s) {
  final next = snapshot == null || d.snapshots.containsKey(id) ? d : d.withSnapshot(id, snapshot);
  return next.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'history', toolVersion: 1, data: HistoryToolData(snapshotId: id)),
    newLayerId: const NodeId('r_live'),
  );
};

/// The picture: images of the targets before the stroke, plus what the session shows now.
class _Screen {
  _Screen(this.targets);

  /// Rectangle of each target → its image before the stroke, or null if it has none.
  final Map<TileRect, ui.Image?> targets;
  LiveOverlay? overlay;

  void show(LiveOverlay? o) {
    if (o == null) return;
    overlay?.dispose();
    overlay = o;
  }

  /// Current pixels of each target: the whole image from the session if there is one, otherwise the
  /// image before the stroke.
  Future<Map<TileRect, Uint8List>> pixels() async {
    final o = overlay;
    final out = <TileRect, Uint8List>{};
    for (final e in targets.entries) {
      final rect = e.key;
      final img = o?.images[rect] ?? e.value;
      if (img == null) continue;
      expect((img.width, img.height), (rect.width, rect.height));
      out[rect] = await _pixels(img);
    }
    return out;
  }

  void dispose() {
    overlay?.dispose();
    overlay = null;
    for (final img in targets.values) {
      img?.dispose();
    }
  }
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final docs = sampleDocs(kW, kH);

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
    LiveSession.debugSettleAfter = null;
    LiveSession.debugCellEdge = null;
    LiveSession.debugTipMargin = null;
    image.dispose();
  });
  // These tests check the real result of every frame, so update waits for what is not ready.
  // Another group at the end of the file covers the fallback to the trace.
  setUp(() => LiveSession.debugWaitForCoverage = true);
  tearDown(() {
    LiveSession.debugSettleAfter = null;
    LiveSession.debugCellEdge = null;
    LiveSession.debugTipMargin = null;
    LiveSession.debugWaitForCoverage = false;
    LiveSession.debugReadMargin = null;
    StrokeFold.debugCellEdge = null;
  });

  TileCache newCache() => TileCache(budgetBytes: 512 << 20, availableMemory: () => null);

  DocRenderRequest req(EditDocument d, int lod, {NodeId? mask}) => DocRenderRequest(
    document: d,
    purpose: mask == null ? DocPurpose.viewport : DocPurpose.maskView,
    maskLocal: mask,
    source: source,
    outputLod: lod,
  );

  /// Cold render without a cache: the pixels of [rects] in the output layer.
  Future<Map<TileRect, Uint8List>> cold(EditDocument d, int lod, Iterable<TileRect> rects, {NodeId? mask}) async {
    final out = <TileRect, Uint8List>{};
    await DocRenderExecutor(shaders).renderRegions(req(d, lod, mask: mask), [rects.toList()], (rect, img) async {
      out[rect] = await _pixels(img);
    });
    return out;
  }

  /// Renders the tiles [ids] of [d] with the cache and returns images and content keys.
  Future<Map<TileId, ({ui.Image image, int key})>> tilesOf(
    DocRenderExecutor ex,
    EditDocument d,
    int lod,
    Iterable<TileId> ids,
  ) async {
    final keys = <TileId, int>{};
    final images = <TileId, ui.Image>{};
    await ex.renderTiles(req(d, lod), ids, (id, img) => images[id] = img, want: (id, key) {
      keys[id] = key;
      return true;
    });
    return {for (final id in images.keys) id: (image: images[id]!, key: keys[id]!)};
  }

  void expectSame(Map<TileRect, Uint8List> got, Map<TileRect, Uint8List> want, String where) {
    expect(got.keys.toSet(), want.keys.toSet(), reason: '$where: targets are missing');
    for (final rect in want.keys) {
      final a = got[rect]!, b = want[rect]!;
      if (listEquals(a, b)) continue;
      var n = 0, worst = 0, first = -1;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) {
          n++;
          worst = math.max(worst, (a[i] - b[i]).abs());
          if (first < 0) first = i;
        }
      }
      final px = first ~/ 4;
      fail('$where: $rect differs from the cold render in $n bytes (largest difference $worst levels, first at'
          ' (${rect.left + px % rect.width}, ${rect.top + px ~/ rect.width}))');
    }
  }

  /// Runs a whole scenario: renders the targets of [base] with the cache, opens a session, feeds
  /// [stroke] frame by frame with checks on the way, commits, and checks the promotion.
  ///
  /// [whole] uses one target for the whole layer (the base), otherwise the tiles [ids], by default
  /// all tiles of the level.
  Future<({LiveSession session, int frames})> scenario(
    String name, {
    required EditDocument base,
    required Stroke stroke,
    required int lod,
    LiveStrokeApply? apply,
    bool whole = false,
    List<TileId> Function(TileLayer layer)? ids,
    int seed = 7,
    int checkEvery = 9,
    bool expectRebase = false,
    Future<void> Function(LiveSession s)? beforeFrames,
    Future<void> Function(LiveSession s)? afterFrames,
    bool dropCoverage = false,
    Future<void> Function(int frame, LiveSession s)? onFrame,
    bool retouch = false,
    bool canonPromoted = true,
    void Function(DocRenderExecutor ex)? executor,
  }) async {
    final put = apply ?? _into();
    final cache = newCache();
    final ex = DocRenderExecutor(shaders, cache: cache);
    executor?.call(ex);
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
    final tileIds = whole ? const <TileId>[] : (ids?.call(layer) ?? layer.tiles);
    final liveTargets = <LiveTarget>[];
    final screen = _Screen({});
    if (whole) {
      final r = await ex.render(req(base, lod));
      screen.targets[layer.bounds] = r.image;
      liveTargets.add(LiveTarget(layer.bounds, image: r.image));
    } else {
      final tiles = await tilesOf(ex, base, lod, tileIds);
      for (final id in tileIds) {
        final rect = layer.rectOf(id);
        screen.targets[rect] = tiles[id]!.image;
        liveTargets.add(LiveTarget(rect, image: tiles[id]!.image, key: tiles[id]!.key));
      }
    }
    final rects = screen.targets.keys.toList();
    // The committed coverage of this component is not in the cache before the stroke, as on a phone
    // with a full cache. Clear it, so that the session computes the checkpoints.
    if (dropCoverage) cache.clear();
    final refPoints = ex.debugRefPoints;
    final session = await ex.beginLive(req(base, lod), apply: put, targets: liveTargets);
    expect(session.affects, isTrue, reason: '$name: the stroke should change the picture');
    expect(session.rebases, expectRebase, reason: '$name: the structure of the graph ${expectRebase ? 'should' : 'should not'} change');
    final n = stroke.points.length;
    final r = math.Random(seed);
    var have = 0, frame = 0;
    try {
      await beforeFrames?.call(session);
      while (have < n) {
        // Each frame brings 1–5 points. Input at 120 Hz with frames at 60 Hz gives 2, a stutter
        // gives several.
        have = math.min(n, have + 1 + r.nextInt(5));
        screen.show(await session.update(_prefix(stroke, have)));
        frame++;
        await onFrame?.call(frame, session);
        if (frame % checkEvery == 0 && have < n) {
          // Frames on the way match the cold render of the document with that prefix of the stroke.
          expectSame(
            await screen.pixels(),
            await cold(put(base, _prefix(stroke, have)), lod, rects),
            '$name, frame $frame ($have / $n points)',
          );
        }
      }
      // No new points: another update changes nothing.
      expect(await session.update(_prefix(stroke, n)), isNull, reason: '$name: no new patch without new points');
      await afterFrames?.call(session);
      // The last frame before commit matches a cold render after it.
      final fin = _committed(stroke);
      final committed = put(base, fin);
      final want = await cold(committed, lod, rects);
      expectSame(await screen.pixels(), want, '$name, last frame');

      // Promotion.
      final canonStoredBefore = LiveSession.debugCanonStored;
      final levelReads = ex.debugRefLevelReads;
      final promo = await session.commit(fin);
      await promo.coverageStored;
      expect(DocRenderExecutor.debugLiveSessions, 0);
      // Returned images: the committed pixels of targets whose key changed.
      for (final e in promo.finals.entries) {
        expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '$name: promoted ${e.key} ≠ cold render');
      }
      // With a cleared cache (dropCoverage), targets that the stroke does not touch and whose key
      // stays are not promoted and have to be rendered again, so compare only their pixels.
      final runsBefore = Map.of(ex.debugNodeRuns);
      final strokesBefore = ex.debugStrokesDrawn;
      final after = <TileRect, Uint8List>{};
      if (whole) {
        final res = await ex.render(req(committed, lod));
        after[layer.bounds] = await _pixels(res.image);
        res.dispose();
      } else {
        final tiles = await tilesOf(ex, committed, lod, tileIds);
        for (final id in tileIds) {
          final rect = layer.rectOf(id);
          after[rect] = await _pixels(tiles[id]!.image);
          final f = promo.finals[rect];
          if (f != null) expect(tiles[id]!.key, f.key, reason: '$name: promoted key ≠ key of the committed document ($rect)');
          tiles[id]!.image.dispose();
        }
      }
      if (!dropCoverage) {
        expect(ex.debugNodeRuns, runsBefore, reason: '$name: after promotion, rendering the committed document should run no node');
        expect(ex.debugStrokesDrawn, strokesBefore, reason: '$name: no strokes should be drawn after promotion');
      }
      expectSame(after, want, '$name, rendered with the cache after promotion');
      // Color gate: at release and in later renders, the layer with the reference colors and the
      // reference color of each point come from the session.
      expect(ex.debugRefLevelReads, levelReads, reason: '$name: the layer with the reference colors should not be read back again after release');
      expect(ex.debugRefPoints - refPoints, lessThanOrEqualTo(n), reason: '$name: each point of the stroke should take its reference color only once');
      promo.dispose();

      // Retouch stroke: the canonical side is stored too. With [canonPromoted] false (layer opacity
      // < 1) it is not and is computed later as usual.
      if (retouch && !canonPromoted) {
        expect(LiveSession.debugCanonStored, canonStoredBefore, reason: name);
        final tweaked = committed.copyWith(develop: committed.develop.copyWith(exposure: committed.develop.exposure + 0.2));
        final got = <TileRect, Uint8List>{};
        if (whole) {
          final res = await ex.render(req(tweaked, lod));
          got[layer.bounds] = await _pixels(res.image);
          res.dispose();
        } else {
          final tiles = await tilesOf(ex, tweaked, lod, tileIds);
          for (final id in tileIds) {
            got[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
            tiles[id]!.image.dispose();
          }
        }
        expectSame(got, await cold(tweaked, lod, rects), '$name, develop changed after promotion');
      }
      if (retouch && canonPromoted) {
        expect(LiveSession.debugCanonStored, canonStoredBefore + 1, reason: '$name: the canonical side was not stored');
        // Session for the next stroke: all checkpoints, of the targets and in canonical space, come
        // from the cache without preparation.
        final again = await ex.beginLive(req(committed, lod), apply: put, targets: [
          for (final t in liveTargets) LiveTarget(t.rect),
        ]);
        expect(again.debugCanonPinned, isTrue, reason: '$name: canonical checkpoints for the next stroke should be in the cache');
        expect(again.readyToStart, isTrue, reason: '$name: the next stroke should need no preparation');
        again.cancel();
        // A later develop change does not draw this or other retouch strokes again: with only the
        // base no retouch segment runs, with tiles no patch is computed.
        final tweaked = committed.copyWith(develop: committed.develop.copyWith(exposure: committed.develop.exposure + 0.2));
        final before = Map.of(ex.debugNodeRuns);
        final patches = ex.debugPatchesComputed, drawn = ex.debugStrokesDrawn;
        final got = <TileRect, Uint8List>{};
        if (whole) {
          final res = await ex.render(req(tweaked, lod));
          got[layer.bounds] = await _pixels(res.image);
          res.dispose();
        } else {
          final tiles = await tilesOf(ex, tweaked, lod, tileIds);
          for (final id in tileIds) {
            got[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
            tiles[id]!.image.dispose();
          }
        }
        int delta(DocNodeKind k) => (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0);
        expect(delta(DocNodeKind.retouchSegment), 0, reason: '$name: a develop change should not run retouch segments again');
        expect(ex.debugPatchesComputed, patches, reason: '$name: a develop change should not compute retouch patches again');
        expect(ex.debugStrokesDrawn, drawn, reason: '$name: a develop change should not draw strokes again');
        expectSame(got, await cold(tweaked, lod, rects), '$name, develop changed after promotion');
      }

      // Coverage is promoted too: after a change of the amount of the local adjustment, warp
      // results and coverage are still there and only local_apply (and sharpen) runs.
      if (!retouch && !whole && !dropCoverage && committed.localById(_local) != null) {
        final tweaked = committed.updateLocal(_local, (l) => l.copyWith(amount: 0.6));
        final before = Map.of(ex.debugNodeRuns);
        final drawn = ex.debugStrokesDrawn;
        final tiles = await tilesOf(ex, tweaked, lod, tileIds);
        final got = <TileRect, Uint8List>{};
        for (final id in tileIds) {
          got[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
          tiles[id]!.image.dispose();
        }
        int delta(DocNodeKind k) => (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0);
        expect(delta(DocNodeKind.geometryWarp), 0, reason: '$name: a changed amount should not run warp again');
        expect(delta(DocNodeKind.coverageWarp), 0, reason: '$name: the coverage of this component in output space should be promoted');
        expect(ex.debugStrokesDrawn, drawn, reason: '$name: a changed amount should not draw strokes again');
        expectSame(got, await cold(tweaked, lod, rects), '$name, amount changed after promotion');
      }

      // Undo right after commit: the picture of the document before the stroke is the original,
      // without residue.
      final undone = <TileRect, Uint8List>{};
      if (whole) {
        final res = await ex.render(req(base, lod));
        undone[layer.bounds] = await _pixels(res.image);
        res.dispose();
      } else {
        final tiles = await tilesOf(ex, base, lod, tileIds);
        for (final id in tileIds) {
          undone[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
          tiles[id]!.image.dispose();
        }
      }
      expectSame(undone, await cold(base, lod, rects), '$name, undone after commit');
    } finally {
      session.cancel();
      screen.dispose();
      cache.clear();
    }
    return (session: session, frames: frame);
  }

  final cx = kW / 2, cy = kH / 2;

  /// The everything document with sharpen. The local adjustment of the stroke also gets a brush
  /// component that subtracts and a luminance range that intersects ([range] replaces it with
  /// another range component).
  EditDocument rich({MaskComponent? range}) {
    final d = docs['everything']!;
    return d.copyWith(
      develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2),
      locals: [
        for (final l in d.locals)
          if (l.id == _local)
            l.copyWith(
              components: [
                ...l.components,
                BrushComponent(
                  id: const NodeId('c_sub'),
                  op: MaskOp.subtract,
                  opacity: 0.7,
                  strokes: [strokeOf('s_sub', [Vec2(cx - 90, cy - 20), Vec2(cx + 40, cy + 30)], radius: 22)],
                ),
                range ??
                    const LuminanceRangeComponent(
                      id: NodeId('c_range'),
                      op: MaskOp.intersect,
                      curve: LumPresetCurve(LumPreset.midtones),
                    ),
              ],
            )
          else
            l,
      ],
    );
  }

  EditDocument withLocals(String geometry) =>
      docs[geometry]!.copyWith(develop: docs['locals']!.develop, locals: docs['locals']!.locals);

  group('a stroke painted frame by frame: frames match the cold render of the prefix, the last frame matches the commit, everything hits the cache after promotion', () {
    test('no geometry, L0, tiles: paint', () async {
      final r = await scenario(
        'no geometry L0',
        base: docs['locals']!,
        stroke: _walk(1, Vec2(cx - 120, cy - 30)),
        lod: 0,
        afterFrames: (s) async {
          // Patches are really small: no target is drawn as a whole again, none falls back to a
          // full target, and a frame has one or two.
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
          expect(s.debugPatches, lessThanOrEqualTo(s.debugFrames * 4));
          // A frame patches on average less than 1/20 of the level: a small area around the tip
          // (radius 12, 32 points per block), not the tiles it touches.
          expect(s.debugPatchPixels / s.debugFrames, lessThan(kW * kH / 20));
          expect(s.debugSettles, greaterThan(0), reason: 'the stroke is long enough to settle midway');
        },
      );
      expect(r.frames, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('another component of the same local adjustment has edge refinement (resampling geometry, L0 / L1): painting in the one without it opens a session as usual', () async {
      DocGraphBuilder.debugEdgeRefine = true;
      addTearDown(() => DocGraphBuilder.debugEdgeRefine = false);
      for (final lod in [0, 1]) {
        await scenario(
          'neighbor with edge refinement L$lod',
          base: docs['refine']!,
          stroke: _walk(21 + lod, Vec2(cx + 30, cy + 40), radius: 18),
          lod: lod,
          apply: _into(const NodeId('l_refine'), const NodeId('c_plain')),
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('painting in a component with a color gate (resampling geometry, L0 / L1)', () async {
      for (final lod in [0, 1]) {
        await scenario(
          'component with a color gate L$lod',
          base: docs['refine']!,
          stroke: _walk(131 + lod, Vec2(cx - 60, cy - 40), radius: 18),
          lod: lod,
          apply: _into(const NodeId('l_refine'), const NodeId('c_refine')),
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('no geometry, L1, tiles: erase, opacity 0.6, soft edge', () async {
      await scenario(
        'erase L1',
        base: docs['locals']!,
        stroke: _walk(2, Vec2(cx - 150, cy - 50), radius: 26, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('no geometry, L2, base only (one image for the whole layer): pressure controls size', () async {
      await scenario(
        'base L2',
        base: docs['locals']!,
        stroke: _walk(3, Vec2(cx - 100, cy), radius: 30, pressure: const PressureMapping(size: true, minSize: 0.2)),
        lod: 2,
        whole: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('rotate 90° + straighten 3° + crop, L0, tiles: flow 0.5, pressure controls flow', () async {
      await scenario(
        'straighten L0',
        base: withLocals('crop'),
        stroke: _walk(4, Vec2(cx - 60, cy - 40), radius: 16, hardness: 0.4, flow: 0.5, pressure: const PressureMapping(flow: true)),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('perspective, L0, tiles: pressure controls size and flow', () async {
      await scenario(
        'perspective L0',
        base: withLocals('perspective'),
        stroke: _walk(
          5, Vec2(cx - 140, cy - 60), //
          radius: 18, flow: 0.7, pressure: const PressureMapping(size: true, flow: true, minSize: 0.3),
        ),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('no geometry, L0, tiles: pen stroke (gamma curve, minimum size and flow, pressure 0.2 → 0.8 → 0.2)', () async {
      await scenario(
        'pen L0',
        base: docs['locals']!,
        stroke: _pressed(_walk(8, Vec2(cx - 120, cy - 30), radius: 16, hardness: 0.6)),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('no geometry, L1, tiles: pen stroke with a small brush (a thin line at this level where it is lightest)', () async {
      await scenario(
        'thin pen L1',
        base: docs['locals']!,
        stroke: _pressed(_walk(9, Vec2(cx - 80, cy + 20), radius: 3, hardness: 0.2), minSize: 0.05),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('lens correction, L1, tiles: hard edge', () async {
      await scenario(
        'lens L1',
        base: withLocals('lens'),
        stroke: _walk(6, Vec2(cx + 60, cy - 80), radius: 20, hardness: 1),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('everything (retouch layers, brush that subtracts, luminance range that intersects, sharpen, lens + perspective + rotation + crop), L0, tiles', () async {
      await scenario(
        'everything L0',
        base: rich(),
        stroke: _walk(7, Vec2(cx - 40, cy - 20), radius: 14, hardness: 0.5, opacity: 0.8),
        lod: 0,
        checkEvery: 13,
      );
    }, timeout: const Timeout(Duration(minutes: 30)));

    test('everything, L1, base only', () async {
      await scenario(
        'everything base L1',
        base: rich(),
        stroke: _walk(8, Vec2(cx + 20, cy + 10), radius: 24, hardness: 0.3),
        lod: 1,
        whole: true,
        checkEvery: 13,
      );
    }, timeout: const Timeout(Duration(minutes: 30)));

    test('sharpen radius 3 (large halo), hard stroke, L0, tiles: patches include the margin that sharpen adds', () async {
      final d = docs['locals']!;
      await scenario(
        'sharpen L0',
        base: d.copyWith(develop: d.develop.copyWith(sharpenAmount: 100, sharpenRadius: 3)),
        stroke: _walk(24, Vec2(cx - 60, cy - 10), radius: 10, hardness: 1),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    // The smallest brush is 0.1% of the output width, divided by the zoom: about 0.75 C pixels of
    // radius in a 6000 px wide photo at the largest zoom, a fraction of a pixel on coarse levels,
    // and less with pressure on size. The redrawn range, the bounds of the stroke and the coverage
    // region must still be right.
    test('smallest brush (radius 0.75 C pixels), L0, tiles', () async {
      final r = await scenario(
        'smallest brush L0',
        base: docs['locals']!,
        stroke: _walk(31, Vec2(cx - 110, cy - 20), radius: 0.75, hardness: 0.7),
        lod: 0,
        afterFrames: (s) async {
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
        },
      );
      expect(r.frames, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('smallest brush, L2, base only (0.19 pixels on the level)', () async {
      await scenario(
        'smallest brush base L2',
        base: docs['locals']!,
        stroke: _walk(32, Vec2(cx - 80, cy + 30), radius: 0.75, hardness: 0.7),
        lod: 2,
        whole: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('smaller than the smallest (radius 0.3 C pixels, pressure down to 0.2 of the size, erase), perspective, L1, tiles', () async {
      await scenario(
        'very thin erase perspective L1',
        base: withLocals('perspective'),
        stroke: _walk(
          33, Vec2(cx - 130, cy - 50), //
          radius: 0.3, hardness: 1, mode: StrokeMode.erase, pressure: const PressureMapping(size: true, minSize: 0.2),
        ),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('settling every 2 blocks does not change the result', () async {
      LiveSession.debugSettleAfter = 2;
      await scenario(
        'settle every 2 blocks',
        base: withLocals('crop'),
        stroke: _walk(9, Vec2(cx - 30, cy + 20), points: 60),
        lod: 1,
        afterFrames: (s) async => expect(s.debugSettles, greaterThan(5)),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    // For a whole-layer target, each batch of patches detaches only the cells it touches. Every
    // frame composes the image from the underlay, cells and patches, and the whole image is
    // detached once at release. With cells of 96 and settling every 4 blocks, a stroke settles
    // several times and touches several cells.
    for (final (name, lod, doc) in [('locals L0', 0, 'locals'), ('everything L1', 1, 'rich')]) {
      test('base only, settled by cells ($name): a stroke settles more than twice, the whole image is detached once at release, the result does not change', () async {
        LiveSession.debugSettleAfter = 4;
        LiveSession.debugCellEdge = 96;
        final r = await scenario(
          'by cells $name',
          base: doc == 'rich' ? rich() : docs[doc]!,
          stroke: _walk(41 + lod, Vec2(cx - 140, cy - 20), points: 110, radius: 16),
          lod: lod,
          whole: true,
          checkEvery: 7,
          afterFrames: (s) async {
            expect(s.debugSettles, greaterThanOrEqualTo(2), reason: 'the stroke should settle at least twice');
            expect(s.debugCellSettles, greaterThan(1), reason: 'should be settled by cells');
            expect(s.debugWholeDetaches, 0, reason: 'the whole image should not be detached before release');
          },
        );
        expect(r.session.debugWholeDetaches, 1, reason: 'the whole image is detached once at release');
      }, timeout: const Timeout(Duration(minutes: 30)));
    }

    // The full committed coverage is not in the cache before the stroke. The session does not draw
    // it all in the background, but prepares a block around the tip (drawing the committed strokes
    // that touch it once and caching it), and another one when the stroke leaves it. With a margin
    // of 8 and an alignment of 128 a stroke leaves several blocks. In every frame the current block
    // matches that part of the full coverage, and every 3 frames the picture matches the cold
    // render.
    Future<void> blockSameAsFull(int frame, LiveSession s) async {
      final c = await s.debugCompareWithFull();
      if (c != null) expect(c.differing, 0, reason: 'frame $frame: the block around the tip ${c.valid} differs from the full coverage');
    }

    Future<void> leftBlocks(LiveSession s) async {
      expect(s.debugTipBlocks, greaterThanOrEqualTo(2), reason: 'the stroke should leave the first block and prepare another');
      expect(s.debugUsedCoverage.length, greaterThanOrEqualTo(2));
      // Once the session holds (and has cached) the prepared blocks and the canonical regions and
      // coverage used for the checkpoints, the execution that lives until the end of the session
      // keeps no copy of them, as those would not count toward the cache budget.
      expect(s.debugRunLeftovers, 0, reason: 'the execution of the session still holds images used during preparation');
    }

    for (final (name, lod, whole) in [('tile L0', 0, false), ('base L1', 1, true), ('everything tiles L1', 1, false)]) {
      test('no committed coverage in the cache before the stroke ($name): prepares a block around the tip and another when the stroke leaves it; each block matches the full coverage, each frame the cold render', () async {
        LiveSession.debugTipMargin = 8;
        await scenario(
          'blocks around the tip $name',
          base: whole || name.startsWith('everything') ? rich() : docs['locals']!,
          stroke: _walk(51 + lod, Vec2(cx - 60, cy + 10), points: 70, radius: 18, step: 7),
          lod: lod,
          whole: whole,
          checkEvery: 3,
          dropCoverage: true,
          onFrame: blockSameAsFull,
          afterFrames: leftBlocks,
        );
      }, timeout: const Timeout(Duration(minutes: 30)));
    }

    test('promotion does not wait for the full coverage: at release only this stroke is added to the used blocks, and the next stroke nearby uses the stored blocks without preparation', () async {
      LiveSession.debugTipMargin = 8;
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final ids = layer.tiles;
      var doc = base;
      var tiles = await tilesOf(ex, doc, 0, ids);
      // The committed coverage is not in the cache.
      cache.clear();
      try {
        final s1 = _walk(61, Vec2(cx - 40, cy), points: 30, radius: 14).copyWith(id: const NodeId('s_live1'));
        // The second stroke starts near the end of the first and is short, so it stays in the block
        // used by the first.
        final end = s1.points[s1.points.length - 1];
        final s2 = _walk(62, Vec2(end.x, end.y), points: 6, step: 2, radius: 10).copyWith(id: const NodeId('s_live2'));
        for (final (k, stroke) in [(1, s1), (2, s2)]) {
          final session = await ex.beginLive(req(doc, 0), apply: _into(), targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          for (var have = 3; have <= stroke.points.length; have += 3) {
            (await session.update(_prefix(stroke, have)))?.dispose();
          }
          (await session.update(stroke))?.dispose();
          if (k == 1) {
            expect(session.debugTipBlocks, greaterThan(0), reason: 'first stroke: nothing cached, should prepare a block around the tip');
          } else {
            expect(session.debugTipBlocks, 0, reason: 'second stroke: the block stored by the last stroke should be a hit');
            expect(session.debugCoverageHits, greaterThan(0));
          }
          final regions = ex.debugCoverageRegionsDrawn, strokes = ex.debugStrokesDrawn;
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final dr = ex.debugCoverageRegionsDrawn - regions, ds = ex.debugStrokesDrawn - strokes;
          // Each block adds only this stroke. Drawing the full coverage would draw all strokes of
          // the component in a block.
          expect(ds, dr, reason: 'stroke $k: each stored block should add only this stroke');
          expect(dr, lessThanOrEqualTo(session.debugUsedCoverage.length));
          promo.dispose();
          doc = _into()(doc, fin);
          for (final t in tiles.values) {
            t.image.dispose();
          }
          tiles = await tilesOf(ex, doc, 0, ids);
        }
        final got = {for (final id in ids) layer.rectOf(id): await _pixels(tiles[id]!.image)};
        expectSame(got, await cold(doc, 0, got.keys), 'after two strokes');
      } finally {
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('stroke leaves the targets (only some of the tiles): the picture on the targets still matches the cold render', () async {
      await scenario(
        'leaves the targets',
        base: docs['locals']!,
        stroke: _walk(10, Vec2(cx - 20, cy - 10), points: 120, step: 9, radius: 18),
        lod: 0,
        // The 2×2 tiles in the middle.
        ids: (layer) => [for (final t in layer.tiles) if (t.ix >= 2 && t.ix <= 3 && t.iy >= 1 && t.iy <= 2) t],
      );
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  group('scribbling 1500 points: continues on the folded part, frames match the cold render, hits the cache after release and matches the cold render', () {
    for (final (name, lod, whole, edge) in [
      ('L0, tiles', 0, false, null), ('L0, tiles, fold cells of 64', 0, false, 64.0), ('L2, base only', 2, true, null), //
    ]) {
      test(name, () async {
        StrokeFold.debugCellEdge = edge;
        var kept = 0;
        await scenario(
          'scribble $name',
          base: docs['locals']!,
          stroke: _scrub(31),
          lod: lod,
          whole: whole,
          checkEvery: 50,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(edge == null ? 0 : 1), reason: '$name: nothing was folded');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    for (final (name, base, put, lod, whole) in [
      ('clone, L0, tiles', docs['develop']!, _clone(const Vec2(90, -50)), 0, false),
      ('clone, L1, base only, fold cells of 64', docs['develop']!, _clone(const Vec2(90, -50)), 1, true),
      (
        'history brush, L0, tiles',
        docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        _history(const NodeId('h_before'), null),
        0,
        false,
      ),
    ]) {
      test(name, () async {
        StrokeFold.debugCellEdge = whole ? 64 : null;
        var kept = 0;
        await scenario(
          'scribble $name',
          base: base,
          stroke: _scrub(35),
          apply: put,
          lod: lod,
          whole: whole,
          checkEvery: 50,
          retouch: true,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(whole ? 1 : 0), reason: '$name: nothing was folded');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('the committed coverage at hand is a block around the tip that is replaced several times, L0, tiles', () async {
      LiveSession.debugTipMargin = 8;
      var kept = 0;
      var blocks = 0;
      await scenario(
        'scribble, committed blocks replaced',
        base: docs['locals']!,
        stroke: _scrub(32, within: ui.Rect.fromLTWH(cx - 150, cy - 60, 300, 120)),
        lod: 0,
        checkEvery: 50,
        dropCoverage: true,
        onFrame: (_, s) async {
          kept = math.max(kept, s.debugFoldImages);
          blocks = s.debugTipBlocks;
        },
      );
      expect(kept, greaterThan(0));
      expect(blocks, greaterThan(1), reason: 'no block was replaced');
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('viewport changes midway: the first frame of the new session has the 750 points drawn so far, and the result still matches the cold render', () async {
      final base = withLocals('crop');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final stroke = _scrub(33);
      var have = 0;
      try {
        for (final (lod, until) in [(0, 750), (1, 1500)]) {
          final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
          final tiles = await tilesOf(ex, base, lod, layer.tiles);
          final rects = [for (final id in layer.tiles) layer.rectOf(id)];
          final screen = _Screen({for (final id in layer.tiles) layer.rectOf(id): tiles[id]!.image});
          final session = await ex.beginLive(req(base, lod), apply: _into(), targets: [
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          try {
            var frame = 0;
            while (have < until) {
              have += 3;
              screen.show(await session.update(_prefix(stroke, have)));
              if (frame++ % 60 != 0 && have != until) continue;
              expectSame(
                await screen.pixels(),
                await cold(_into()(base, _prefix(stroke, have)), lod, rects),
                'L$lod, first $have points',
              );
            }
            expect(session.debugFoldImages, greaterThan(0));
            if (until < 1500) continue;
            final promo = await session.commit(_committed(stroke));
            await promo.coverageStored;
            promo.dispose();
          } finally {
            session.cancel();
            screen.dispose();
          }
        }
      } finally {
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  // Brush component with a color gate (Auto Mask). `scenario` also checks that nothing is read back
  // and no reference color is taken after release.
  group('brush component with a color gate: frames match the cold render of the prefix, the last frame matches the commit, everything hits the cache after promotion', () {
    EditDocument retouched({bool denoise = false}) => docs['retouch']!.copyWith(
      develop: denoise ? docs['locals']!.develop.copyWith(denoiseLuma: 40, denoiseColor: 40) : docs['locals']!.develop,
      locals: docs['locals']!.locals,
    );

    for (final (name, base, lod, whole, stroke) in [
      ('no geometry, L0, tiles: paint', docs['locals']!, 0, false, _walk(201, Vec2(cx - 120, cy - 30), radius: 24)),
      (
        'no geometry, L1, tiles: erase, opacity 0.6, soft edge',
        docs['locals']!,
        1,
        false,
        _walk(202, Vec2(cx - 150, cy - 50), radius: 30, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
      ),
      (
        'rotation + straighten + crop, L1, base only: pressure controls size',
        withLocals('crop'),
        1,
        true,
        _walk(203, Vec2(cx - 60, cy + 20), radius: 28, pressure: const PressureMapping(size: true)),
      ),
      (
        'brush that subtracts and luminance range that intersects, lens + perspective + rotation + crop, L0, tiles: flow 0.3',
        rich(),
        0,
        false,
        _walk(204, Vec2(cx - 40, cy - 30), radius: 26, flow: 0.3),
      ),
      ('with retouch strokes, L0, tiles: painted to the edge of the image', retouched(), 0, false, _walk(205, const Vec2(40, 30), radius: 30, step: 8)),
      ('with retouch strokes and denoise, L1, tiles', retouched(denoise: true), 1, false, _walk(206, Vec2(cx + 60, cy), radius: 24)),
      (
        'a tap, L0, tiles',
        docs['locals']!,
        0,
        false,
        _walk(207, Vec2(cx + 30, cy + 40), points: 1, radius: 34, hardness: 0.4),
      ),
    ]) {
      test(name, () async {
        await scenario(name, base: withAutoMask(base), stroke: stroke, lod: lod, whole: whole);
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    for (final (name, lod, edge) in [('L0, fold cells of 64', 0, 64.0), ('L2', 2, null)]) {
      test('scribbling 500 points ($name)', () async {
        StrokeFold.debugCellEdge = edge;
        var kept = 0;
        await scenario(
          'scribble $name',
          base: withAutoMask(docs['locals']!),
          stroke: _prefix(_scrub(211, radius: 26), 500),
          lod: lod,
          whole: lod == 2,
          checkEvery: 30,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(edge == null ? 0 : 1), reason: '$name: nothing was folded');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('no committed coverage in the cache before the stroke: prepares blocks around the tip and more when the stroke leaves them, each matches the full coverage, L1, tiles', () async {
      LiveSession.debugTipMargin = 8;
      await scenario(
        'blocks around the tip',
        base: withAutoMask(rich()),
        stroke: _walk(52, Vec2(cx - 60, cy + 10), points: 70, radius: 24, step: 7),
        lod: 1,
        checkEvery: 3,
        dropCoverage: true,
        onFrame: (frame, s) async {
          final c = await s.debugCompareWithFull();
          if (c != null) expect(c.differing, 0, reason: 'frame $frame: ${c.valid} differs from the full coverage');
        },
        afterFrames: (s) async {
          expect(s.debugTipBlocks, greaterThanOrEqualTo(2));
          expect(s.debugRunLeftovers, 0, reason: 'the execution of the session still holds images used during preparation');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('the prepared guide grows when it is too small (one tile as the target, range left too small on purpose), L0', () async {
      LiveSession.debugReadMargin = -60;
      StrokeFold.debugCellEdge = 64;
      var kept = 0;
      await scenario(
        'guide grows',
        base: withAutoMask(docs['locals']!),
        // First scribble inside the prepared range, then leave it.
        stroke: _walk(213, const Vec2(320, 256), points: 420, step: 7, radius: 16, within: const ui.Rect.fromLTRB(300, 225, 345, 385)),
        lod: 0,
        checkEvery: 20,
        ids: (layer) => [for (final t in layer.tiles) if (t.ix == 2 && t.iy >= 1 && t.iy <= 2) t],
        onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        afterFrames: (s) async => expect(s.debugGuideExtends, greaterThan(0)),
      );
      expect(kept, greaterThan(1));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('first stroke in an empty brush component, L1, tiles', () async {
      await scenario(
        'first stroke',
        base: docs['develop']!.copyWith(
          locals: [
            localOf('l_brush', const [
              BrushComponent(id: _comp, refine: EdgeRefine(tolerance: 0.2, edgeStrength: 0.5)),
            ], const {'exposure': 0.7}),
          ],
        ),
        stroke: _walk(214, Vec2(cx - 80, cy - 20), radius: 26),
        lod: 1,
        expectRebase: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// Feeds prefixes of [stroke] and then all of it to [s]; [shown] receives the picture.
    Future<void> feed(LiveSession s, Stroke stroke, _Screen shown, {int step = 4}) async {
      for (var n = step; n < stroke.points.length; n += step) {
        shown.show(await s.update(_prefix(stroke, n)));
      }
      shown.show(await s.update(stroke));
    }

    /// Replaces the cached layers for reference colors with other content.
    void evictRefLevels(TileCache cache) {
      for (var i = 1; i <= TileCache.refLevelsKept; i++) {
        cache.putRefLevelBytes(-i, Uint8List(0));
      }
    }

    test('three strokes in a row: the layer with the reference colors is read back once, not again when it is evicted before release; each point takes its color once; no node runs after release', () async {
      final base = withAutoMask(docs['locals']!);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      var doc = base;
      try {
        (await ex.render(req(doc, 1))).dispose();
        await ex.prewarmCoverage(req(doc, 1), layer.tiles, _local);
        final refPoints = ex.debugRefPoints;
        var points = 0;
        for (var k = 0; k < 3; k++) {
          final stroke = _walk(221 + k, Vec2(cx - 80 + 60 * k, cy), points: 40, radius: 24).copyWith(id: NodeId('s_$k'));
          points += stroke.points.length;
          final screen = _Screen({layer.bounds: (await ex.render(req(doc, 1))).image});
          final session = await ex.beginLive(
            req(doc, 1),
            apply: _into(),
            targets: [LiveTarget(layer.bounds, image: screen.targets[layer.bounds])],
          );
          try {
            if (k == 0) await session.prepareAhead();
            expect(session.readyToStart, isTrue, reason: 'stroke $k');
            await feed(session, stroke, screen);
            if (k == 2) evictRefLevels(cache);
            final fin = _committed(stroke);
            final promo = await session.commit(fin);
            await promo.coverageStored;
            promo.dispose();
            doc = _into()(doc, fin);
            final runs = Map.of(ex.debugNodeRuns);
            final res = await ex.render(req(doc, 1));
            expect(ex.debugNodeRuns, runs, reason: 'stroke $k');
            expectSame({layer.bounds: await _pixels(res.image)}, await cold(doc, 1, [layer.bounds]), 'after stroke $k');
            res.dispose();
          } finally {
            session.cancel();
            screen.dispose();
          }
        }
        expect(ex.debugRefLevelReads, 1);
        expect(ex.debugRefPoints - refPoints, points);
      } finally {
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cached committed coverage of another gate is not used: other tolerance, or a retouch that changed a reference color outside the block', () async {
      final base = docs['develop']!.copyWith(
        locals: [
          localOf('l_brush', [
            BrushComponent(
              id: _comp,
              strokes: [strokeOf('s_long', [Vec2(60, cy), Vec2(kW - 60, cy + 20)], radius: 45, hardness: 0.5)],
            ),
          ], const {'exposure': 0.9}),
        ],
      );
      // The clone covers the start of that stroke, far from the tile being checked.
      final moved = _clone(const Vec2(250, 150))(base, strokeOf('s_c', [Vec2(60, cy), Vec2(80, cy)], radius: 30));
      for (final (name, from, to) in [
        ('tolerance', withAutoMask(base, tolerance: 0.5), withAutoMask(base, tolerance: 0.08)),
        ('reference color', withAutoMask(base, tolerance: 0.12), withAutoMask(moved, tolerance: 0.12)),
      ]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(from, DocPurpose.viewport, 0);
        final ids = [for (final t in layer.tiles) if (t.ix == 1 && t.iy == 1) t];
        final rects = [for (final id in ids) layer.rectOf(id)];
        final want = await cold(to, 0, rects);
        expect(listEquals(want[rects.single], (await cold(from, 0, rects))[rects.single]), isFalse, reason: name);
        try {
          for (final t in (await tilesOf(ex, from, 0, ids)).values) {
            t.image.dispose();
          }
          final screen = _Screen({for (final r in rects) r: null});
          final session = await ex.beginLive(req(to, 0), apply: _into(), targets: [for (final r in rects) LiveTarget(r)]);
          final stroke = _walk(231, Vec2(190, cy - 60), points: 12, radius: 14, within: const ui.Rect.fromLTWH(140, 150, 100, 90));
          try {
            screen.show(await session.update(stroke));
            expectSame(await screen.pixels(), await cold(_into()(to, stroke), 0, rects), name);
          } finally {
            session.cancel();
            screen.dispose();
          }
        } finally {
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('denoise in full-size blocks with a guide that spans several: once prepared, a new session is ready at once, and preparing does not denoise again, L1', () async {
      DocRenderExecutor.debugSourceBlock = 256;
      addTearDown(() => DocRenderExecutor.debugSourceBlock = null);
      final plain = withAutoMask(docs['locals']!);
      final base = plain.copyWith(develop: plain.develop.copyWith(denoiseLuma: 50, denoiseColor: 50));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final screen = _Screen({layer.bounds: (await ex.render(req(base, 1))).image});
      Future<LiveSession> open() => ex.beginLive(
        req(base, 1),
        apply: _into(),
        targets: [LiveTarget(layer.bounds, image: screen.targets[layer.bounds])],
      );
      try {
        final blocks = ex.debugFullDenoiseBlocks;
        expect(blocks, greaterThan(1));
        final first = await open();
        await first.prepareAhead();
        expect(first.readyToStart, isTrue);
        first.cancel();
        expect(ex.debugFullDenoiseBlocks, blocks);
        final session = await open();
        try {
          expect(session.readyToStart, isTrue);
          final stroke = _walk(232, Vec2(cx - 60, cy), points: 30, radius: 26);
          await feed(session, stroke, screen);
          expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, [layer.bounds]), 'last frame');
        } finally {
          session.cancel();
        }
      } finally {
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cancel: the cache keeps its number of entries and no image handles are alive', () async {
      final base = withAutoMask(withLocals('crop'));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final stroke = _walk(234, Vec2(cx - 60, cy), points: 60, radius: 22);
      Future<LiveSession> open() => ex.beginLive(req(base, 1), apply: _into(), targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      // Open and cancel once first, so that things shared by the process, such as the placeholder
      // image, do not count as leaks.
      (await open()).cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await open();
        for (var n = 4; n <= 40; n += 4) {
          (await session.update(_prefix(stroke, n)))?.dispose();
        }
        // An update is still in progress.
        final last = session.update(stroke);
        session.cancel();
        (await last)?.dispose();
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect((cache.length, cache.bytes), (entries, bytes));
        await live.settle();
        expect(live.count, 0, reason: live.describe());
      } finally {
        live.stop();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('the session is not ready when the layer with the reference colors is evicted; once prepared, the first frame is a real result', () async {
      final base = withAutoMask(docs['locals']!);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final screen = _Screen({layer.bounds: (await ex.render(req(base, 1))).image});
      try {
        evictRefLevels(cache);
        final session = await ex.beginLive(
          req(base, 1),
          apply: _into(),
          targets: [LiveTarget(layer.bounds, image: screen.targets[layer.bounds])],
        );
        final stroke = _walk(233, Vec2(cx - 60, cy), points: 30, radius: 26);
        try {
          LiveSession.debugWaitForCoverage = false;
          expect(session.readyToStart, isFalse);
          expect((await session.update(_prefix(stroke, 2)))?.pending, isTrue);
          await session.prepareAhead();
          expect(session.readyToStart, isTrue);
          final o = await session.update(_prefix(stroke, 5));
          expect(o?.pending ?? false, isFalse);
          screen.show(o);
          expectSame(
            await screen.pixels(),
            await cold(_into()(base, _prefix(stroke, 5)), 1, [layer.bounds]),
            'first frame after preparation',
          );
        } finally {
          session.cancel();
        }
      } finally {
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  // Retouch strokes in a document with a brush component that has a color gate: as usual while they
  // do not write near its strokes; once they do, the session throws `LiveGateTouched`.
  group('retouch strokes in a document with a color-gated brush component', () {
    // All brush strokes of the sample are at x < 550.
    const free = ui.Rect.fromLTRB(590, 60, 735, 450);
    EditDocument gated({bool snapshot = false}) =>
        withAutoMask(docs['locals']!).copyWith(snapshots: snapshot ? docs['retouch']!.snapshots : null);

    for (final (name, put, lod, whole) in [
      ('clone, L0, tiles', _clone(const Vec2(-160, 40)), 0, false),
      ('clone, L1, base only', _clone(const Vec2(-160, 40)), 1, true),
      ('heal, L1, tiles', _heal(const Vec2(-120, 30)), 1, false),
      ('history brush, L0, tiles', _history(const NodeId('h_before'), null), 0, false),
    ]) {
      test('away from the gated strokes: frames match the cold render of the prefix, promotes as usual, the next stroke needs no preparation ($name)', () async {
        await scenario(
          name,
          base: name.startsWith('history') ? _clone(const Vec2(-200, 0))(gated(snapshot: true), strokeOf('s_c0', const [Vec2(660, 200), Vec2(680, 330)], radius: 25)) : gated(),
          stroke: _walk(251, const Vec2(660, 220), points: 60, radius: 14, within: free),
          apply: put,
          lod: lod,
          whole: whole,
          retouch: true,
        );
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(
      DocRenderExecutor ex,
      EditDocument base,
      LiveStrokeApply put,
    ) async {
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final tiles = await tilesOf(ex, base, 0, layer.tiles);
      final screen = _Screen({for (final id in layer.tiles) layer.rectOf(id): tiles[id]!.image});
      final session = await ex.beginLive(req(base, 0), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      return (session: session, screen: screen, rects: screen.targets.keys.toList());
    }

    test('touching midway: every frame before matches the cold render, then throws LiveGateTouched; nothing enters the cache', () async {
      final base = gated();
      // From an empty area to the left into the gated stroke.
      final stroke = strokeOf('s_live', [for (var i = 0; i < 40; i++) Vec2(690 - 6.0 * i, 200)], radius: 12);
      for (final put in [_clone(const Vec2(0, 60)), _heal(const Vec2(0, 60))]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final v = await open(ex, base, put);
        try {
          var n = 0, shown = 0;
          final entries = cache.length;
          await expectLater(() async {
            while (n < 40) {
              n += 4;
              v.screen.show(await v.session.update(_prefix(stroke, n)));
              shown = n;
              expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, n)), 0, v.rects), 'first $n points');
            }
          }(), throwsA(isA<LiveGateTouched>()));
          expect(shown, inInclusiveRange(12, 28));
          v.session.cancel();
          expect(cache.length, entries);
        } finally {
          v.session.cancel();
          v.screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('touching at once: covering a point of the gated stroke, or writing at the edge of the image with the gated stroke outside it', () async {
      final outside = docs['develop']!.copyWith(
        locals: [
          localOf('l_brush', [
            BrushComponent(id: _comp, strokes: [strokeOf('s_out', const [Vec2(kW + 60, 100), Vec2(kW + 60, 200)], radius: 30)]),
          ], const {'exposure': 0.9}),
        ],
      );
      for (final (name, base, at) in [
        ('a point', gated(), Vec2(cx + 120, cy - 40)),
        ('outside the edge', withAutoMask(outside), const Vec2(kW - 6, 150)),
      ]) {
        final cache = newCache();
        final v = await open(DocRenderExecutor(shaders, cache: cache), base, _clone(const Vec2(-60, 90)));
        try {
          await expectLater(
            v.session.update(strokeOf('s_live', [at], radius: 8)),
            throwsA(isA<LiveGateTouched>()),
            reason: name,
          );
        } finally {
          v.session.cancel();
          v.screen.dispose();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('when the check per frame misses it: the reference color changed, release does not promote, and no wrong image is in the cache', () async {
      LiveSession.debugGateReach = -100000;
      addTearDown(() => LiveSession.debugGateReach = null);
      final base = gated();
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final put = _clone(const Vec2(-60, 90));
      final v = await open(ex, base, put);
      final stroke = strokeOf('s_live', [Vec2(cx + 120, cy - 40)], radius: 8);
      try {
        (await v.session.update(stroke))?.dispose();
        final promo = await v.session.commit(stroke);
        expect(promo.promoted, isFalse);
        await promo.coverageStored;
        promo.dispose();
        final after = put(base, stroke);
        final tiles = await tilesOf(ex, after, 0, DocRenderExecutor.outputLayer(after, DocPurpose.viewport, 0).tiles);
        final layer = DocRenderExecutor.outputLayer(after, DocPurpose.viewport, 0);
        final got = {for (final e in tiles.entries) layer.rectOf(e.key): await _pixels(e.value.image)};
        for (final t in tiles.values) {
          t.image.dispose();
        }
        expectSame(got, await cold(after, 0, got.keys), 'after release');
      } finally {
        v.session.cancel();
        v.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('the stroke changes the structure of the graph', () {
    /// A local adjustment with an effect but an empty brush component: the first stroke brings it
    /// into the graph, which also changes the dither of develop.
    EditDocument emptyBrush({Map<String, double> params = const {'exposure': 0.7}}) => docs['develop']!.copyWith(
      locals: [localOf('l_brush', const [BrushComponent(id: _comp)], params)],
    );

    test('first stroke in an empty brush component: the first frame draws every target as a whole, later frames as usual', () async {
      await scenario(
        'first stroke',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        expectRebase: true,
        afterFrames: (s) async {
          expect(s.debugFullTargets, 6, reason: 'each of the 6 tiles at L1 is drawn once as a whole');
          expect(s.debugPatches, greaterThan(10), reason: 'patches after the first frame');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('the stroke creates a brush component (the local adjustment had only a gradient)', () async {
      final base = docs['develop']!.copyWith(locals: [docs['locals']!.locals[1]]);
      const comp = NodeId('c_new');
      await scenario(
        'new component',
        base: base,
        stroke: _walk(12, Vec2(cx - 60, cy + 30)),
        lod: 1,
        apply: (d, s) => d.updateLocal(
          const NodeId('l_grad'),
          (l) => l.addComponent(BrushComponent(id: comp, strokes: [s])),
        ),
        expectRebase: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('underlay prepared before the stroke: the first frame draws only patches, with as many passes as in a local adjustment that already has strokes; every frame matches the cold render', () async {
      final passes = <int>[];
      for (final fresh in [true, false]) {
        // One without strokes, and one with a stroke and all checkpoints prepared.
        final base = fresh ? emptyBrush() : _into()(emptyBrush(), _walk(19, Vec2(cx - 300, cy - 200), points: 3));
        final stroke = _walk(11, Vec2(cx - 80, cy - 20));
        var before = 0;
        await scenario(
          'underlay prepared ($fresh)',
          base: base,
          stroke: stroke,
          lod: 1,
          expectRebase: fresh,
          beforeFrames: (s) async {
            await s.prepareAhead();
            expect(s.lacksUnderlays, fresh);
            if (!fresh) await s.prepare(stroke);
            expect(s.readyToStart, isTrue, reason: 'being ready does not depend on the underlay');
            await s.prepareUnderlays();
            expect(s.lacksUnderlays, isFalse);
            expect(s.debugFullTargets, fresh ? 6 : 0);
            before = debugPassCount;
          },
          onFrame: (frame, s) async {
            if (frame == 1) passes.add(debugPassCount - before);
          },
          afterFrames: (s) async => expect(s.debugFullTargets, fresh ? 6 : 0, reason: 'the first frame draws nothing as a whole'),
        );
      }
      expect(passes[0], passes[1]);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('underlay prepared before the stroke: one target for the whole layer, settled by cells', () async {
      LiveSession.debugSettleAfter = 4;
      LiveSession.debugCellEdge = 96;
      await scenario(
        'whole layer',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        whole: true,
        expectRebase: true,
        beforeFrames: (s) async {
          await s.prepareAhead();
          await s.prepareUnderlays();
        },
        afterFrames: (s) async {
          expect(s.debugFullTargets, 1);
          expect(s.debugCellSettles, greaterThan(1));
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('stroke starts with the underlay half prepared: the rest is drawn in the first frame, each target only once', () async {
      await scenario(
        'half',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        expectRebase: true,
        beforeFrames: (s) async {
          await s.prepareAhead();
          await s.prepareUnderlays(stop: () => s.debugFullTargets == 2);
          expect(s.debugFullTargets, 2);
          expect(s.lacksUnderlays, isTrue);
        },
        onFrame: (frame, s) async {
          if (frame == 1) expect(s.debugFullTargets, 6);
        },
        afterFrames: (s) async => expect(s.debugFullTargets, 6),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// Starts preparing the underlay and stops while the first target is half drawn (there are only
    /// microtasks within a target).
    Future<({Future<void> done})> midUnderlay(LiveSession s) async {
      final before = debugPassCount;
      final done = s.prepareUnderlays();
      for (var i = 0; i < 1000 && debugPassCount == before; i++) {
        await null;
      }
      expect(debugPassCount, greaterThan(before));
      expect(s.debugFullTargets, 0, reason: 'the first target is not finished yet');
      return (done: done);
    }

    test('stroke starts while the underlay of a target is being drawn: waits for it, and the others are not drawn in the background', () async {
      addTearDown(() => LiveSession.debugBeforeRender = null);
      late Future<void> drawing;
      await scenario(
        'stroke while drawing',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        expectRebase: true,
        beforeFrames: (s) async {
          await s.prepareAhead();
          drawing = (await midUnderlay(s)).done;
          // Pause before the first frame draws: if the background still wanted to draw, it would do
          // so now.
          LiveSession.debugBeforeRender = () => Future<void>.delayed(const Duration(milliseconds: 20));
        },
        onFrame: (frame, s) async {
          if (frame == 1) await drawing;
          expect(s.debugFullTargets, 6, reason: 'each target exactly once');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('session ends or an error occurs while the underlay is prepared: all images are released, and after an error the first frame draws the rest', () async {
      final base = emptyBrush();
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final rects = [for (final id in layer.tiles) layer.rectOf(id)];
      final stroke = _walk(11, Vec2(cx - 80, cy - 20), points: 8);
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      for (final fails in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        // Open and cancel once first, so that things shared by the process do not count.
        (await ex.beginLive(req(base, 1), apply: _into(), targets: const [])).cancel();
        final live = LiveImages(traces: true);
        final screen = _Screen({for (final r in rects) r: null});
        try {
          final session = await ex.beginLive(
            req(base, 1),
            apply: _into(),
            targets: [for (final r in rects) LiveTarget(r)],
          );
          expect(session.needsPrepare, isTrue);
          await session.prepareUnderlays();
          expect(session.debugFullTargets, 0, reason: 'checkpoints not ready yet: draws nothing');
          await session.prepareAhead();
          if (fails) {
            DocRenderExecutor.debugStepDelay = () async => throw StateError('failed to prepare the underlay');
            await session.prepareUnderlays();
            DocRenderExecutor.debugStepDelay = null;
            expect(session.debugFullTargets, 0);
            screen.show(await session.update(stroke));
            expect(session.debugFullTargets, 6);
            expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), 'first frame after the error');
            session.cancel();
          } else {
            final drawing = (await midUnderlay(session)).done;
            session.cancel();
            await drawing;
            expect(session.debugFullTargets, 1, reason: 'stops after the target being drawn');
          }
          expect(DocRenderExecutor.debugLiveSessions, 0);
          screen.dispose();
          cache.clear();
          await live.settle();
          expect(live.count, 0, reason: '$fails: ${live.describe()}');
        } finally {
          live.stop();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('the stroke does not reach the picture yet: the first update still returns all targets with the new underlay, prepared or not', () async {
      final base = emptyBrush();
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final rects = [for (final id in layer.tiles) layer.rectOf(id)];
      final outside = _walk(11, const Vec2(-900, -900), points: 4, radius: 5);
      final want = await cold(_into()(base, outside), 1, rects);
      for (final prepared in [false, true]) {
        final cache = newCache();
        final session = await DocRenderExecutor(shaders, cache: cache).beginLive(
          req(base, 1),
          apply: _into(),
          targets: [for (final r in rects) LiveTarget(r)],
        );
        final screen = _Screen({for (final r in rects) r: null});
        try {
          await session.prepareAhead();
          if (prepared) await session.prepareUnderlays();
          screen.show(await session.update(outside));
          expectSame(await screen.pixels(), want, 'stroke outside the picture (prepared: $prepared)');
          expect(await session.update(outside), isNull, reason: 'no new points');
        } finally {
          session.cancel();
          screen.dispose();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('neutral local adjustment: the stroke does not change the picture, gives no patches and leaves the committed keys the same', () async {
      final base = emptyBrush(params: const {});
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final session = await ex.beginLive(
        req(base, 1),
        apply: _into(),
        targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)],
      );
      try {
        expect(session.affects, isFalse);
        final stroke = _walk(13, Vec2(cx, cy), points: 20);
        expect(await session.update(_prefix(stroke, 5)), isNull);
        expect(await session.update(stroke), isNull);
        final promo = await session.commit(_committed(stroke));
        expect(promo.finals, isEmpty);
        final after = await tilesOf(ex, _into()(base, stroke), 1, layer.tiles);
        for (final id in layer.tiles) {
          expect(after[id]!.key, tiles[id]!.key, reason: 'a neutral local adjustment is not in the graph: same keys');
          after[id]!.image.dispose();
        }
      } finally {
        session.cancel();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    });
  });

  group('sessions for the mask hint (maskView)', () {
    Future<void> maskScenario(
      String name,
      EditDocument base,
      Stroke stroke,
      int lod, {
      bool expectRebase = false,
      void Function(LiveSession s)? afterCommit,
      bool dropCoverage = false,
      Future<void> Function(int frame, LiveSession s)? onFrame,
      int checkEvery = 8,
    }) async {
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.maskView, lod).bounds;
      final first = await ex.render(req(base, lod, mask: _local));
      final screen = _Screen({layer: first.image});
      if (dropCoverage) cache.clear();
      final session = await ex.beginLive(
        req(base, lod, mask: _local),
        apply: _into(),
        targets: [LiveTarget(layer, image: first.image)],
      );
      try {
        expect(session.affects, isTrue);
        expect(session.rebases, expectRebase);
        final n = stroke.points.length;
        final r = math.Random(3);
        var have = 0, frame = 0;
        while (have < n) {
          have = math.min(n, have + 1 + r.nextInt(5));
          screen.show(await session.update(_prefix(stroke, have)));
          await onFrame?.call(frame + 1, session);
          if (++frame % checkEvery == 0 || have == n) {
            expectSame(
              await screen.pixels(),
              await cold(_into()(base, _prefix(stroke, have)), lod, [layer], mask: _local),
              '$name, frame $frame',
            );
          }
        }
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        afterCommit?.call(session);
        final committed = _into()(base, fin);
        final before = Map.of(ex.debugNodeRuns);
        final res = await ex.render(req(committed, lod, mask: _local));
        expect(ex.debugNodeRuns, before, reason: '$name: the mask hint is a cache hit after promotion');
        expectSame({layer: await _pixels(res.image)}, await cold(committed, lod, [layer], mask: _local), '$name, after promotion');
        res.dispose();
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }

    test('local adjustment with a brush, L1: every frame matches the cold render of the mask, hits the cache after promotion', () async {
      await maskScenario('mask L1', withLocals('crop'), _walk(14, Vec2(cx - 70, cy - 10), radius: 20, hardness: 0.4), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('neutral effect and an empty brush component (painting the mask first in a new one): the mask hint still updates every frame', () async {
      final base = docs['develop']!.copyWith(
        locals: [localOf('l_brush', const [BrushComponent(id: _comp)], const {})],
      );
      await maskScenario('neutral mask L2', base, _walk(15, Vec2(cx - 90, cy + 20), radius: 28), 2);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('whole-image mask hint settled by cells (cells of 96, settling every 4 blocks), L0', () async {
      LiveSession.debugSettleAfter = 4;
      LiveSession.debugCellEdge = 96;
      await maskScenario(
        'mask settled by cells L0',
        withLocals('crop'),
        _walk(17, Vec2(cx - 120, cy - 10), points: 110, radius: 16),
        0,
        afterCommit: (s) {
          expect(s.debugSettles, greaterThanOrEqualTo(2));
          expect(s.debugCellSettles, greaterThan(1));
          expect(s.debugWholeDetaches, 1);
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('no committed coverage in the cache before the stroke: a mask hint session also prepares blocks around the tip and more when the stroke leaves them, each matches the full coverage, L1', () async {
      LiveSession.debugTipMargin = 8;
      await maskScenario(
        'mask blocks around the tip L1',
        withLocals('crop'),
        _walk(18, Vec2(cx - 70, cy - 10), points: 60, radius: 20, step: 7),
        1,
        dropCoverage: true,
        onFrame: (frame, s) async {
          final c = await s.debugCompareWithFull();
          if (c != null) expect(c.differing, 0, reason: 'frame $frame: ${c.valid} differs from the full coverage');
        },
        afterCommit: (s) {
          expect(s.debugTipBlocks, greaterThanOrEqualTo(2));
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('scribbling 1500 points, L1: continues on the folded part, every frame matches the cold render of the mask, hits the cache after promotion', () async {
      StrokeFold.debugCellEdge = 64;
      var kept = 0;
      await maskScenario(
        'mask scribble L1',
        withLocals('crop'),
        _scrub(34),
        1,
        checkEvery: 50,
        onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
      );
      expect(kept, greaterThan(1));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('brush component with a color gate (Auto Mask): prepares blocks around the tip and more when the stroke leaves them, every frame matches the cold render of the mask, L1', () async {
      LiveSession.debugTipMargin = 8;
      await maskScenario(
        'gated mask L1',
        withAutoMask(withLocals('crop')),
        _walk(241, Vec2(cx - 70, cy - 10), points: 60, radius: 26, step: 7),
        1,
        dropCoverage: true,
        checkEvery: 4,
        afterCommit: (s) => expect(s.debugTipBlocks, greaterThanOrEqualTo(2)),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('brush that subtracts and luminance range that intersects (the mask reads the image after develop), L1', () async {
      await maskScenario('luminance range mask L1', rich(), _walk(16, Vec2(cx - 30, cy - 30), radius: 18), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('brush that subtracts and color range that intersects (color from the center of the picture), L1', () async {
      final plain = rich().copyWith(locals: const []);
      final bounds = DocRenderExecutor.outputLayer(plain, DocPurpose.viewport, 1).bounds;
      final px = (await cold(plain, 1, [bounds]))[bounds]!;
      final at = ((bounds.height ~/ 2) * bounds.width + bounds.width ~/ 2) * 4;
      final picked = [px[at] / 255, px[at + 1] / 255, px[at + 2] / 255];
      final d = rich(
        range: ColorRangeComponent(id: const NodeId('c_range'), op: MaskOp.intersect, samples: [picked]),
      );
      // Precondition: the color range alone gives masks of 0, in between and 1.
      final only = (await cold(
        d.updateLocal(
          _local,
          (l) => l.copyWith(
            components: [
              ColorRangeComponent(id: const NodeId('c_range'), op: MaskOp.add, samples: [picked]),
            ],
          ),
        ),
        1,
        [bounds],
        mask: _local,
      ))[bounds]!;
      var zero = 0, mid = 0, one = 0;
      for (var i = 0; i < only.length; i += 4) {
        only[i] == 0 ? zero++ : (only[i] == 255 ? one++ : mid++);
      }
      expect([zero, mid, one], everyElement(greaterThan(100)), reason: 'numbers of mask pixels that are 0 / in between / 1');
      await maskScenario('color range mask L1', d, _walk(16, Vec2(cx - 30, cy - 30), radius: 18), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  group('kinds of targets', () {
    test('targets without an image or with one of another document: the session draws them as a whole, and the picture matches the cold render', () async {
      final base = docs['locals']!;
      final other = base.copyWith(develop: base.develop.copyWith(exposure: -1));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final ids = layer.tiles;
      final good = await tilesOf(ex, base, 1, ids);
      final stale = await tilesOf(ex, other, 1, ids);
      final screen = _Screen({});
      final targets = <LiveTarget>[];
      for (var i = 0; i < ids.length; i++) {
        final rect = layer.rectOf(ids[i]);
        switch (i % 3) {
          case 0:
            screen.targets[rect] = good[ids[i]]!.image.clone();
            targets.add(LiveTarget(rect, image: good[ids[i]]!.image, key: good[ids[i]]!.key));
          case 1:
            // No image.
            screen.targets[rect] = null;
            targets.add(LiveTarget(rect));
          default:
            // The tile on screen is from another document and its key does not match, so it cannot
            // be the underlay.
            screen.targets[rect] = stale[ids[i]]!.image.clone();
            targets.add(LiveTarget(rect, image: stale[ids[i]]!.image, key: stale[ids[i]]!.key));
        }
      }
      final session = await ex.beginLive(req(base, 1), apply: _into(), targets: targets);
      try {
        final stroke = _walk(17, Vec2(cx - 100, cy - 40), points: 50);
        screen.show(await session.update(_prefix(stroke, 3)));
        expect(session.debugFullTargets, 4, reason: '4 of the 6 targets have no usable image');
        final rects = [for (final id in ids) layer.rectOf(id)];
        // Targets without an image now have one drawn by the session.
        expect((await screen.pixels()).keys.toSet(), rects.toSet());
        expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, 3)), 1, rects), 'first frame');
        screen.show(await session.update(stroke));
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), 'last frame');
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        // Targets that had no usable image are all promoted, since the session drew them. Those
        // with an image that the stroke does not touch need not be.
        final fresh = {
          for (var i = 0; i < ids.length; i++)
            if (i % 3 != 0) layer.rectOf(ids[i]),
        };
        expect(promo.finals.keys.toSet().containsAll(fresh), isTrue, reason: 'targets without an image should be promoted too: ${promo.finals.keys}');
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        for (final t in [...good.values, ...stale.values]) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('images that a live session puts into the cache are detached (independent, without their draw record)', () async {
      // This matters only with toImageSync (Skia: host, Windows). On Impeller images are
      // independent anyway.
      if (ui.ImageFilter.isShaderFilterSupported) return;
      // Record where each image handle is created: images straight from toImageSync carry their
      // draw record and the images it reads, detached ones (toImage) do not.
      final created = <(ui.Image, String)>[];
      final prev = ui.Image.onCreate;
      ui.Image.onCreate = (img) {
        created.add((img, StackTrace.current.toString()));
        prev?.call(img);
      };
      addTearDown(() => ui.Image.onCreate = prev);
      bool raw(ui.Image img) => created.firstWhere((c) => img.isCloneOf(c.$1), orElse: () => (img, '')).$2.contains('toImageSync');
      final base = docs['locals']!;
      // Third round: a whole-layer target settled by cells, which are composed and detached as one
      // image only at release.
      for (final (whole, cells) in [(false, false), (true, false), (true, true)]) {
        LiveSession.debugSettleAfter = cells ? 1 : null;
        LiveSession.debugCellEdge = cells ? 96 : null;
        created.clear();
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
        // No target has an image, so the first frame draws them all as a whole. The stroke touches
        // only a small part, so other targets get no patch until release.
        final rects = whole ? [layer.bounds] : [for (final id in layer.tiles) layer.rectOf(id)];
        final session = await ex.beginLive(req(base, 1), apply: _into(), targets: [for (final r in rects) LiveTarget(r)]);
        final stroke = _walk(
          31,
          Vec2(cx - 100, cy - 40),
          points: 12,
          radius: 8,
          within: ui.Rect.fromLTWH(cx - 130, cy - 70, 60, 60),
        );
        (await session.update(_prefix(stroke, 2)))?.dispose();
        (await session.update(stroke))?.dispose();
        expect(session.debugFullTargets, rects.length);
        if (cells) expect(session.debugCellSettles, greaterThan(0));
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        var checked = 0;
        for (final (kind, img) in cache.debugImages) {
          // Source levels are not detached: that costs more than reducing them again, and their
          // chain has only the source and the levels in between.
          if (kind == CacheKind.sourceLevel) continue;
          expect(
            raw(img),
            isFalse,
            reason: 'a ${kind.name} image in the cache (${img.width}×${img.height}, ${whole ? 'whole-layer target' : 'tile target'}) is not detached:'
                ' it comes straight from toImageSync',
          );
          checked++;
        }
        expect(checked, greaterThan(rects.length), reason: 'the final images of the targets and the coverage of the component should be in the cache');
        for (final f in promo.finals.values) {
          expect(raw(f.image), isFalse, reason: 'an image handed to the caller is not detached');
        }
        promo.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('cancel: the cache keeps its number of entries, no image handles are alive, and the document before the stroke still hits the cache', () async {
      final base = withLocals('crop');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final stroke = _walk(18, Vec2(cx - 60, cy), points: 60);
      // Open and cancel once first, so that things shared by the process, such as the placeholder
      // image, do not count as leaks.
      final first = await ex.beginLive(req(base, 1), apply: _into(), targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      first.cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: _into(), targets: [
          for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        expect(cache.length, entries, reason: 'all checkpoints are cached: opening a session adds nothing');
        final overlays = <LiveOverlay>[];
        var have = 0;
        while (have < stroke.points.length) {
          have = math.min(stroke.points.length, have + 4);
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, isNotEmpty);
        session.cancel();
        expect(await session.update(stroke), isNull, reason: 'nothing comes out after the cancel');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: 'after a cancel the cache has as many entries as before the stroke');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.created, greaterThan(30));
        expect(live.count, 0, reason: '${live.count} image handles not disposed\n${live.describe()}');
      } finally {
        live.stop();
      }
      // The document before the stroke still hits the cache.
      final before = Map.of(ex.debugNodeRuns);
      final again = await tilesOf(ex, base, 1, layer.tiles);
      expect(ex.debugNodeRuns, before);
      for (final id in layer.tiles) {
        expect(listEquals(await _pixels(again[id]!.image), await _pixels(tiles[id]!.image)), isTrue);
        again[id]!.image.dispose();
        tiles[id]!.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 20)));

    for (final (gated, note) in [(false, ''), (true, ' (brush component with a color gate)')]) {
      test('the viewport changes while painting: the session is cancelled and another one for the new level and targets continues, still matching the cold render$note', () async {
        final base = gated ? withAutoMask(withLocals('crop')) : withLocals('crop');
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final stroke = _walk(19, Vec2(cx - 90, cy - 30), points: 100);

        Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(int lod, bool Function(TileId t) pick) async {
          final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
          final ids = [for (final t in layer.tiles) if (pick(t)) t];
          final tiles = await tilesOf(ex, base, lod, ids);
          final screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
          final session = await ex.beginLive(req(base, lod), apply: _into(), targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          return (session: session, screen: screen, rects: [for (final id in ids) layer.rectOf(id)]);
        }

        // L0, the tiles at the top left.
        var v = await open(0, (t) => t.ix <= 3 && t.iy <= 2);
        try {
          for (var have = 3; have <= 40; have += 3) {
            v.screen.show(await v.session.update(_prefix(stroke, have)));
          }
          expectSame(await v.screen.pixels(), await cold(_into()(base, _prefix(stroke, 39)), 0, v.rects), 'before the viewport change');
          // Zoom out to L1, with another level and other targets: the old session is cancelled, and
          // the first frame of the new one has everything painted so far.
          v.session.cancel();
          v.screen.dispose();
          v = await open(1, (_) => true);
          v.screen.show(await v.session.update(_prefix(stroke, 42)));
          expectSame(await v.screen.pixels(), await cold(_into()(base, _prefix(stroke, 42)), 1, v.rects), 'first frame at L1');
          for (var have = 45; have <= 70; have += 3) {
            v.screen.show(await v.session.update(_prefix(stroke, have)));
          }
          // Pan: same level, other targets.
          v.session.cancel();
          v.screen.dispose();
          v = await open(1, (t) => t.ix >= 1);
          for (var have = 72; have <= 100; have += 4) {
            v.screen.show(await v.session.update(_prefix(stroke, have)));
          }
          final fin = _committed(stroke);
          expectSame(await v.screen.pixels(), await cold(_into()(base, fin), 1, v.rects), 'last frame');
          final promo = await v.session.commit(fin);
          await promo.coverageStored;
          promo.dispose();
        } finally {
          v.session.cancel();
          v.screen.dispose();
          cache.clear();
        }
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('a second stroke in a row: after the first is promoted, the next session runs no warp and draws no strokes again', () async {
      final base = withLocals('crop');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final ids = layer.tiles;
      var doc = base;
      var tiles = await tilesOf(ex, doc, 0, ids);
      try {
        for (final (k, from) in [(1, Vec2(cx - 100, cy - 40)), (2, Vec2(cx + 10, cy + 20))]) {
          final runs = Map.of(ex.debugNodeRuns);
          final drawn = ex.debugStrokesDrawn;
          final session = await ex.beginLive(req(doc, 0), apply: _into(), targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          if (k == 2) {
            expect(ex.debugNodeRuns, runs, reason: 'second stroke: all checkpoints are cached');
            expect(ex.debugStrokesDrawn, drawn, reason: 'second stroke: the coverage of this component was promoted with the last stroke');
          }
          final stroke = _walk(20 + k, from, points: 40).copyWith(id: NodeId('s_live$k'));
          for (var have = 4; have <= 40; have += 4) {
            (await session.update(_prefix(stroke, have)))?.dispose();
          }
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          promo.dispose();
          doc = _into()(doc, fin);
          for (final t in tiles.values) {
            t.image.dispose();
          }
          final before = Map.of(ex.debugNodeRuns);
          tiles = await tilesOf(ex, doc, 0, ids);
          expect(ex.debugNodeRuns, before, reason: 'everything hits the cache after stroke $k is promoted');
        }
        final got = {for (final id in ids) layer.rectOf(id): await _pixels(tiles[id]!.image)};
        expectSame(got, await cold(doc, 0, got.keys), 'after two strokes');
      } finally {
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('an executor without a cache can open a session (it computes the checkpoints and keeps them)', () async {
      final base = docs['locals']!;
      final ex = DocRenderExecutor(shaders);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 2);
      final first = await ex.render(req(base, 2));
      final screen = _Screen({layer.bounds: first.image});
      final session = await ex.beginLive(req(base, 2), apply: _into(), targets: [LiveTarget(layer.bounds, image: first.image)]);
      try {
        final stroke = _walk(23, Vec2(cx - 50, cy - 20), points: 30, radius: 24);
        for (var have = 5; have <= 30; have += 5) {
          screen.show(await session.update(_prefix(stroke, have)));
        }
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 2, [layer.bounds]), 'without a cache');
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        expect(promo.finals.keys, [layer.bounds]);
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  // ---- Retouch strokes: clone and history brush use the same session as the local brush ----
  //
  // Same checks as above: every frame matches the cold render of the document with that prefix of
  // the stroke, the last frame matches the commit, and after promotion the committed document
  // renders without running any node. The canonical side is stored too, so the next session finds
  // its checkpoints in the cache. With only the base, the retouched whole layer is promoted as
  // well, and a later develop change runs no retouch segment.
  group('retouch strokes: frames match the cold render of the prefix, the last frame matches the commit, everything hits the cache after promotion', () {
    EditDocument sharpened(EditDocument d) =>
        d.copyWith(develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2));

    test('clone, no other retouch (new layer), no geometry, L0, tiles', () async {
      final r = await scenario(
        'clone L0',
        base: docs['develop']!,
        stroke: _walk(41, Vec2(cx - 120, cy - 30), radius: 14),
        apply: _clone(const Vec2(90, -50)),
        lod: 0,
        retouch: true,
        afterFrames: (s) async {
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
          expect(s.debugPatchPixels / s.debugFrames, lessThan(kW * kH / 20));
        },
      );
      expect(r.frames, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('clone on top of existing retouch strokes, with the source on them too, L0, tiles', () async {
      await scenario(
        'clone, existing retouch L0',
        base: docs['retouch']!,
        // The existing clone is at (cx − 120, cy + 10)–(cx − 60, cy + 30), the history brush at (cx
        // ± 30, cy − 120).
        stroke: _walk(42, Vec2(cx - 140, cy + 20), radius: 16, step: 6),
        apply: _clone(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('clone away from the strokes of a color-gated component in the document (resampling geometry), L0 / L1, tiles', () async {
      for (final lod in [0, 1]) {
        await scenario(
          'clone, with a color-gated component L$lod',
          base: docs['refine']!,
          // Stays inside the preimage of the crop frame: a unit that leaves the prepared region is
          // not detached as a patch at release.
          stroke: _walk(133 + lod, Vec2(cx + 120, cy + 120), radius: 14, within: const ui.Rect.fromLTWH(420, 330, 200, 90)),
          apply: _clone(const Vec2(-110, 70)),
          lod: lod,
          retouch: true,
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('clone with a distant source (prepared as a separate region), L1, tiles', () async {
      await scenario(
        'clone, distant source L1',
        base: docs['retouch']!,
        stroke: _walk(43, const Vec2(100, 100), radius: 12, within: const ui.Rect.fromLTWH(40, 40, 160, 160)),
        apply: _clone(const Vec2(500, 300)),
        lod: 1,
        ids: (layer) => [layer.tiles.first],
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('clone, L2, base only (one image for the whole layer): the retouched whole layer is promoted too', () async {
      await scenario(
        'clone L2 base',
        base: docs['retouch']!,
        stroke: _walk(44, Vec2(cx - 100, cy + 40), radius: 18),
        apply: _clone(const Vec2(-120, -80)),
        lod: 2,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('clone, everything (lens + chromatic aberration + perspective + rotation + crop, local adjustments, sharpen), L0, tiles', () async {
      await scenario(
        'clone, everything L0',
        base: sharpened(docs['everything']!),
        stroke: _walk(45, Vec2(cx - 60, cy - 20), radius: 14),
        apply: _clone(const Vec2(80, 60)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('clone, everything, L1, base only', () async {
      await scenario(
        'clone, everything L1 base',
        base: sharpened(docs['everything']!),
        stroke: _walk(46, Vec2(cx + 40, cy + 30), radius: 20),
        apply: _clone(const Vec2(-90, 40)),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('clone at the edge of the image (sample positions are clamped; the rotated picture shows areas outside the source), L0, tiles', () async {
      final d = docs['develop']!.copyWith(
        geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 8)),
      );
      await scenario(
        'clone, edge of the image',
        base: d,
        stroke: _walk(47, Vec2(20, cy), radius: 16, within: const ui.Rect.fromLTWH(0, 40, 80, kH - 80.0)),
        apply: _clone(const Vec2(200, 10)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('clone with denoise, L1, tiles', () async {
      await scenario(
        'clone, denoise L1',
        base: docs['denoise']!,
        stroke: _walk(48, Vec2(cx - 80, cy), radius: 14),
        apply: _clone(const Vec2(100, 30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('history brush on top of an existing clone, snapshot already in the document, L0, tiles', () async {
      await scenario(
        'history brush L0',
        base: docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        stroke: _walk(51, Vec2(cx - 130, cy + 15), radius: 16, hardness: 0.6),
        apply: _history(const NodeId('h_before'), null),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('history brush, first use of a snapshot with retouch strokes (the stroke adds it to the document), L1, base only', () async {
      final base = docs['retouch']!;
      final snap = HistorySnapshot(
        label: 'earlier',
        at: DateTime.utc(2026, 12, 1),
        fromRevision: 2,
        // The snapshot has only the clone stroke; the current document has three more.
        retouch: RetouchStack(
          layers: [base.retouch.layers.first.copyWith(strokes: [base.retouch.layers.first.strokes.first])],
        ),
      );
      await scenario(
        'history brush, new snapshot L1 base',
        base: base,
        stroke: _walk(52, Vec2(cx + 60, cy - 60), radius: 22, hardness: 0.6),
        apply: _history(const NodeId('h_new'), snap),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('retouch strokes: layers, segments and release', () {
    EditDocument layerOpacity(EditDocument d, double opacity) => d.copyWith(
      retouch: RetouchStack(layers: [for (final l in d.retouch.layers) l.copyWith(opacity: opacity)]),
    );

    test('layer opacity 0.6 with existing strokes (one more blend pass per frame, layer input composed on the fly), L0, tiles', () async {
      await scenario(
        'clone, layer opacity 0.6 L0',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(81, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 60),
        apply: _clone(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('layer opacity 0.6, history brush, L1, base only', () async {
      await scenario(
        'history brush, layer opacity 0.6 L1 base',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(82, Vec2(cx - 130, cy + 15), radius: 18, hardness: 0.6, points: 60),
        apply: _history(const NodeId('h_before'), null),
        lod: 1,
        whole: true,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('layer opacity 0.5 without strokes yet, after another layer, L0, tiles', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_top'), opacity: 0.5)]),
      );
      await scenario(
        'clone, empty translucent layer L0',
        base: base,
        stroke: _walk(83, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 60),
        apply: _clone(const Vec2(60, -100)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('two layers: painting on the later one (over the strokes of the earlier one, which the source reads too), L1, tiles', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(
          layers: [
            ...d.retouch.layers,
            RetouchLayer(
              id: const NodeId('r_top'),
              strokes: [
                RetouchStroke(
                  stroke: strokeOf('s_top', [Vec2(cx - 20, cy + 60), Vec2(cx + 70, cy + 40)], radius: 16, hardness: 0.8),
                  toolId: 'clone',
                  toolVersion: 1,
                  data: const OffsetToolData(Vec2(-150, -40)),
                ),
              ],
            ),
          ],
        ),
      );
      await scenario(
        'clone, two layers L1',
        base: base,
        stroke: _walk(84, Vec2(cx - 60, cy + 30), radius: 14),
        apply: _clone(const Vec2(-80, -30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('same segment as the last stroke, but the pixel rectangles touch on a coarse level: the segment input is composed on the fly, every frame matches the cold render', () async {
      // The bounds of the existing clone A end at x = cx − 38 on the right (radius 22). The new
      // stroke reads from 14 C pixels further on. Dependency segments are decided in C with a
      // margin of 4 + 2 pixels each, so the two do not intersect and share a segment. At L2 the
      // pixel rectangles, each grown by two or three pixels (a dozen C pixels), do intersect.
      final base = docs['retouch']!.copyWith(
        retouch: RetouchStack(layers: [docs['retouch']!.retouch.layers.first.copyWith(strokes: [docs['retouch']!.retouch.layers.first.strokes.first])]),
      );
      final a = (base.retouch.layers.first.strokes.first as RetouchStroke).stroke.bounds!;
      // A vertical line of radius 10, far to the right of A. With this offset, the region it reads
      // starts 20 to the right of A.
      final x = cx + 150.0;
      final offset = Vec2(a.right + 20 + 10 - x, 0);
      final stroke = Stroke(
        id: const NodeId('s_live'),
        radius: 10,
        hardness: 0.8,
        points: StrokePoints.fromVecs([for (var i = 0; i < 24; i++) Vec2(x, a.top - 10 + i * 3.0)]),
      );
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 2);
      final res = await ex.render(req(base, 2));
      final screen = _Screen({layer.bounds: res.image});
      final put = _clone(offset);
      final session = await ex.beginLive(req(base, 2), apply: put, targets: [LiveTarget(layer.bounds, image: res.image)]);
      try {
        final composes = ex.debugLiveComposes;
        for (final have in const [1, 4, 9, 16, 24]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 2, [layer.bounds]), 'same segment, intersecting pixels, first $have points');
        }
        expect(ex.debugLiveComposes, greaterThan(composes), reason: 'this test has to take the path that composes the segment input');
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        expect(listEquals(await _pixels(promo.finals[layer.bounds]!.image), (await cold(put(base, fin), 2, [layer.bounds]))[layer.bounds]), isTrue);
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('last retouch layer is off: the stroke does not change the picture, the session returns nothing, and the committed keys stay the same', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_off'), enabled: false)]),
      );
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final put = _clone(const Vec2(60, 40));
      final stroke = _walk(85, Vec2(cx, cy), points: 30);
      final session = await ex.beginLive(req(base, 1), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      expect(session.affects, isFalse);
      expect(session.readyToStart, isTrue, reason: 'nothing to wait for');
      expect(await session.update(_prefix(stroke, 12)), isNull);
      final fin = _committed(stroke);
      final promo = await session.commit(fin);
      expect(promo.finals, isEmpty);
      expect(promo.promoted, isTrue);
      final committed = put(base, fin);
      expect((committed.retouch.layers.last.strokes.single as RetouchStroke).id, stroke.id, reason: 'the stroke is added to that layer as usual');
      final again = await tilesOf(ex, committed, 1, layer.tiles);
      for (final id in layer.tiles) {
        expect(again[id]!.key, tiles[id]!.key, reason: 'a stroke in a layer that is off keeps the keys');
        again[id]!.image.dispose();
        tiles[id]!.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cancel: the cache keeps its number of entries and no image handles are alive; healing tools do not open this kind of session', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      List<LiveTarget> targets() => [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ];
      final put = _clone(const Vec2(-70, 50));
      final stroke = _walk(86, Vec2(cx - 60, cy), points: 60);
      // Open, prepare and cancel once first: the canonical checkpoints are cached and things shared
      // by the process exist.
      final first = await ex.beginLive(req(base, 1), apply: put, targets: targets());
      await first.prepareAhead();
      expect(first.readyToStart, isTrue);
      first.cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: put, targets: targets());
        expect(session.readyToStart, isTrue, reason: 'all checkpoints are cached');
        expect(cache.length, entries, reason: 'opening a session adds nothing to the cache');
        final overlays = <LiveOverlay>[];
        var have = 0;
        while (have < stroke.points.length) {
          have = math.min(stroke.points.length, have + 4);
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, isNotEmpty);
        session.cancel();
        expect(await session.update(stroke), isNull, reason: 'nothing comes out after the cancel');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: 'after a cancel the cache has as many entries as before the stroke');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.count, 0, reason: '${live.count} image handles not disposed\n${live.describe()}');
      } finally {
        live.stop();
      }
      // Spot heal searches its source only after release, so it has no result while painting and
      // opens no session.
      EditDocument spot(EditDocument d, Stroke s) => d.appendRetouchStroke(
        RetouchStroke(stroke: s, toolId: 'spotHeal', toolVersion: 1, data: SpotHealData.pending),
      );
      await expectLater(ex.beginLive(req(base, 1), apply: spot, targets: targets()), throwsUnsupportedError);
      expect(DocRenderExecutor.debugLiveSessions, 0);
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('release after a tap (no update) and before the session is ready: commit draws the missing frame, and the promoted images match the cold render after commit', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      for (final whole in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final lod = whole ? 2 : 0;
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final rects = whole ? [layer.bounds] : [for (final id in layer.tiles) layer.rectOf(id)];
        final wholeRes = whole ? await ex.render(req(base, lod)) : null;
        final tiles = whole ? const <TileId, ({ui.Image image, int key})>{} : await tilesOf(ex, base, lod, layer.tiles);
        // Clear the cache, so that no checkpoints exist and the session is not ready.
        cache.clear();
        final put = _clone(const Vec2(55, -35));
        final session = await ex.beginLive(req(base, lod), apply: put, targets: [
          if (whole)
            LiveTarget(layer.bounds, image: wholeRes!.image)
          else
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        expect(session.readyToStart, isFalse, reason: 'the canonical checkpoints are not in the cache');
        final tap = Stroke(id: const NodeId('s_tap'), radius: 14, hardness: 0.8, points: StrokePoints.fromVecs([Vec2(cx - 20, cy + 10)]));
        final promo = await session.commit(tap);
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        expect(promo.finals, isNotEmpty);
        final want = await cold(put(base, tap), lod, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'tap (whole=$whole): promoted ${e.key} ≠ cold render');
        }
        promo.dispose();
        wholeRes?.dispose();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('the viewport changes while painting: the session is cancelled and another one for the new level and targets continues, still matching the cold render', () async {
      final base = docs['retouch']!.copyWith(geometry: docs['crop']!.geometry, develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final put = _clone(const Vec2(45, 60));
      final stroke = _walk(87, Vec2(cx - 90, cy - 30), points: 100);
      Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(int lod, bool Function(TileId t) pick) async {
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final ids = [for (final t in layer.tiles) if (pick(t)) t];
        final tiles = await tilesOf(ex, base, lod, ids);
        final screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
        final session = await ex.beginLive(req(base, lod), apply: put, targets: [
          for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        return (session: session, screen: screen, rects: [for (final id in ids) layer.rectOf(id)]);
      }

      var v = await open(0, (t) => t.ix <= 3 && t.iy <= 2);
      try {
        for (var have = 3; have <= 40; have += 3) {
          v.screen.show(await v.session.update(_prefix(stroke, have)));
        }
        expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, 39)), 0, v.rects), 'before the viewport change');
        v.session.cancel();
        v.screen.dispose();
        v = await open(1, (_) => true);
        v.screen.show(await v.session.update(_prefix(stroke, 42)));
        expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, 42)), 1, v.rects), 'first frame at L1');
        for (var have = 45; have <= 70; have += 3) {
          v.screen.show(await v.session.update(_prefix(stroke, have)));
        }
        v.session.cancel();
        v.screen.dispose();
        v = await open(1, (t) => t.ix >= 1);
        for (var have = 72; have <= 100; have += 4) {
          v.screen.show(await v.session.update(_prefix(stroke, have)));
        }
        final fin = _committed(stroke);
        expectSame(await v.screen.pixels(), await cold(put(base, fin), 1, v.rects), 'last frame');
        final promo = await v.session.commit(fin);
        await promo.coverageStored;
        promo.dispose();
      } finally {
        v.session.cancel();
        v.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('request properties at release differ from those at the start: nothing is promoted, the canonical side is not stored, and the cache gains nothing', () async {
      addTearDown(() => debugDisableDither = false);
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop, locals: docs['locals']!.locals);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final put = _clone(const Vec2(60, -40));
      final stroke = _walk(88, Vec2(cx - 40, cy), points: 40);
      final session = await ex.beginLive(req(base, 1), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      (await session.update(_prefix(stroke, 20)))?.dispose();
      (await session.update(stroke))?.dispose();
      final entries = cache.length, stored = LiveSession.debugCanonStored, unpromoted = LiveSession.debugUnpromoted;
      // A debug switch that affects pixels changes while the session is open, similar to full-size
      // pixels being attached.
      debugDisableDither = true;
      final promo = await session.commit(_committed(stroke));
      await promo.coverageStored;
      expect(promo.promoted, isFalse);
      expect(promo.finals, isEmpty);
      expect(LiveSession.debugUnpromoted, unpromoted + 1);
      expect(LiveSession.debugCanonStored, stored);
      expect(cache.length, entries);
      debugDisableDither = false;
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  // Healing depends on the border of the whole stroke (the membrane), so every update computes the
  // whole stroke so far. Each result matches the cold render of the document with that prefix, and
  // the one that catches up with the last point matches the committed document. After promotion the
  // committed document renders without running any node, and the patches and both membranes are
  // cached under the committed keys, so a later develop change does not compute them again.
  group('heal: every update matches the cold render of the prefix, matches the commit once caught up, everything hits the cache after promotion', () {
    EditDocument sharpened(EditDocument d) =>
        d.copyWith(develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2));

    test('heal, no other retouch (new layer), no geometry, L0, tiles', () async {
      final r = await scenario(
        'heal L0',
        base: docs['develop']!,
        stroke: _walk(61, Vec2(cx - 120, cy - 30), radius: 14, points: 60),
        apply: _heal(const Vec2(90, -50)),
        lod: 0,
        retouch: true,
        afterFrames: (s) async {
          expect(s.lags, isTrue);
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
          expect(s.debugHealUpdates, s.debugFrames, reason: 'one update computes the whole stroke once');
        },
      );
      expect(r.frames, greaterThan(12));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('heal on top of existing retouch strokes, with the source under patches of earlier clone / heal strokes, L0, tiles', () async {
      await scenario(
        'heal, existing retouch L0',
        base: docs['retouch']!,
        stroke: _walk(62, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 50),
        apply: _heal(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('heal with a distant source (prepared as a separate region), L1, tiles', () async {
      await scenario(
        'heal, distant source L1',
        base: docs['retouch']!,
        stroke: _walk(63, const Vec2(100, 100), radius: 12, points: 50, within: const ui.Rect.fromLTWH(40, 40, 160, 160)),
        apply: _heal(const Vec2(500, 300)),
        lod: 1,
        ids: (layer) => [layer.tiles.first],
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('heal, L2, base only (one image for the whole layer): the retouched whole layer is promoted too', () async {
      await scenario(
        'heal L2 base',
        base: docs['retouch']!,
        stroke: _walk(64, Vec2(cx - 100, cy + 40), radius: 18, points: 50),
        apply: _heal(const Vec2(-120, -80)),
        lod: 2,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('heal, everything (lens + chromatic aberration + perspective + rotation + crop, local adjustments, sharpen), L0, tiles', () async {
      await scenario(
        'heal, everything L0',
        base: sharpened(docs['everything']!),
        stroke: _walk(65, Vec2(cx - 60, cy - 20), radius: 14, points: 45),
        apply: _heal(const Vec2(80, 60)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('heal, everything, L1, base only', () async {
      await scenario(
        'heal, everything L1 base',
        base: sharpened(docs['everything']!),
        stroke: _walk(66, Vec2(cx + 40, cy + 30), radius: 20, points: 45),
        apply: _heal(const Vec2(-90, 40)),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('heal, long diagonal stroke (the coverage rectangle grows with every update, and new pixels with coverage 0 are in the redrawn range too), L0, tiles', () async {
      final pts = [for (var i = 0; i < 48; i++) Vec2(60 + i * 12.0, 50 + i * 8.0)];
      final stroke = Stroke(id: const NodeId('s_live'), radius: 10, hardness: 0.8, points: StrokePoints.fromVecs(pts));
      await scenario(
        'heal, diagonal L0',
        base: docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        stroke: stroke,
        apply: _heal(const Vec2(40, -70)),
        lod: 0,
        retouch: true,
        checkEvery: 5,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('heal at the edge of the image with denoise, L1, tiles', () async {
      final d = docs['denoise']!.copyWith(geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 8)));
      await scenario(
        'heal, edge of the image + denoise',
        base: d,
        stroke: _walk(67, Vec2(20, cy), radius: 16, points: 40, within: const ui.Rect.fromLTWH(0, 40, 80, kH - 80.0)),
        apply: _heal(const Vec2(200, 10)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('heal: layers, segments and release', () {
    EditDocument layerOpacity(EditDocument d, double opacity) => d.copyWith(
      retouch: RetouchStack(layers: [for (final l in d.retouch.layers) l.copyWith(opacity: opacity)]),
    );

    test('layer opacity 0.6 with existing strokes (patches hold blended content and are not stored under the key of the unit), L0, tiles', () async {
      await scenario(
        'heal, layer opacity 0.6 L0',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(91, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 40),
        apply: _heal(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('layer opacity 0.5 without strokes yet, after another layer, L1, base only', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_top'), opacity: 0.5)]),
      );
      await scenario(
        'heal, empty translucent layer L1 base',
        base: base,
        stroke: _walk(92, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 40),
        apply: _heal(const Vec2(60, -100)),
        lod: 1,
        whole: true,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('two layers: painting on the later one (over the strokes of the earlier one, which the source reads too), L1, tiles', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(
          layers: [
            ...d.retouch.layers,
            RetouchLayer(
              id: const NodeId('r_top'),
              strokes: [
                RetouchStroke(
                  stroke: strokeOf('s_top', [Vec2(cx - 20, cy + 60), Vec2(cx + 70, cy + 40)], radius: 16, hardness: 0.8),
                  toolId: 'heal',
                  toolVersion: 1,
                  data: const OffsetToolData(Vec2(-150, -40)),
                ),
              ],
            ),
          ],
        ),
      );
      await scenario(
        'heal, two layers L1',
        base: base,
        stroke: _walk(93, Vec2(cx - 60, cy + 30), radius: 14, points: 45),
        apply: _heal(const Vec2(-80, -30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('same segment as the last stroke, but the pixel rectangles touch on a coarse level: the segment input is composed on the fly, every update matches the cold render, and patches and membranes are not stored under the key of the unit', () async {
      // Same layout as for clone: an existing stroke A and a new stroke whose offset makes it read
      // close to the bounds of A. In C the two do not intersect and share a segment, while at L2
      // their pixel rectangles intersect. Heal reads the bounds of target and source, and the
      // membrane adds another ring, so the gap is larger than for clone.
      final base = docs['retouch']!.copyWith(
        retouch: RetouchStack(layers: [docs['retouch']!.retouch.layers.first.copyWith(strokes: [docs['retouch']!.retouch.layers.first.strokes.first])]),
      );
      final a = (base.retouch.layers.first.strokes.first as RetouchStroke).stroke.bounds!;
      final x = cx + 150.0;
      const r = 10.0;
      final halo = healHaloForRadius(r);
      final stroke = Stroke(
        id: const NodeId('s_live'),
        radius: r,
        hardness: 0.8,
        points: StrokePoints.fromVecs([for (var i = 0; i < 16; i++) Vec2(x, a.bottom + 40 + i * 3.0)]),
      );
      // The stroke is below A to the right. Its source is right above it, and the bounds it reads
      // start 9 C pixels below A, more than the 4 + 2 + 2 kept by the segments.
      final offset = Vec2(0, -(40 - r - halo - 4 - 9));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 2);
      final res = await ex.render(req(base, 2));
      final screen = _Screen({layer.bounds: res.image});
      final put = _heal(offset);
      // Check the layout: the stroke is in the same retouch segment as A.
      final graph = DocGraphBuilder.build(put(base, stroke)).nodesFor(DocTap.retouched);
      final sameSegment = graph.whereType<RetouchSegmentNode>().length == 1;
      final session = await ex.beginLive(req(base, 2), apply: put, targets: [LiveTarget(layer.bounds, image: res.image)]);
      try {
        final composes = ex.debugLiveComposes;
        for (final have in const [1, 4, 9, 16]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 2, [layer.bounds]), 'heal, same segment, first $have points');
        }
        final stored = LiveSession.debugCanonStored;
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        expect(listEquals(await _pixels(promo.finals[layer.bounds]!.image), (await cold(put(base, fin), 2, [layer.bounds]))[layer.bounds]), isTrue);
        promo.dispose();
        if (sameSegment && ex.debugLiveComposes > composes) {
          expect(LiveSession.debugCanonStored, stored, reason: 'when the segment input was composed, patches and membranes are not stored under the key of the unit');
        }
        // A later develop change matches the cold render, whether the canonical side is computed or
        // hit.
        final tweaked = put(base, fin).copyWith(develop: docs['develop']!.develop);
        final after = await ex.render(req(tweaked, 2));
        expect(listEquals(await _pixels(after.image), (await cold(tweaked, 2, [layer.bounds]))[layer.bounds]), isTrue);
        after.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('last retouch layer is off: the stroke does not change the picture, the session returns nothing, and the committed keys stay the same', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_off'), enabled: false)]),
      );
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final put = _heal(const Vec2(60, 40));
      final stroke = _walk(94, Vec2(cx, cy), points: 30);
      final session = await ex.beginLive(req(base, 1), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      expect(session.affects, isFalse);
      expect(session.lags, isFalse, reason: 'a session that does not change the picture has nothing to compute');
      expect(await session.update(_prefix(stroke, 12)), isNull);
      final promo = await session.commit(_committed(stroke));
      expect(promo.finals, isEmpty);
      expect(promo.promoted, isTrue);
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cancel, also during an update: that update returns null, the cache keeps its number of entries and no image handles are alive', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      List<LiveTarget> targets() => [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ];
      final put = _heal(const Vec2(-70, 50));
      final stroke = _walk(95, Vec2(cx - 60, cy), points: 40);
      // Open, prepare, paint and cancel once first: the canonical checkpoints are cached and things
      // shared by the process exist.
      final first = await ex.beginLive(req(base, 1), apply: put, targets: targets(), retouchReach: 30);
      await first.prepareAhead();
      expect(first.readyToStart, isTrue);
      (await first.update(_prefix(stroke, 5)))?.dispose();
      first.cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: put, targets: targets(), retouchReach: 30);
        expect(session.readyToStart, isTrue, reason: 'all checkpoints are cached');
        expect(cache.length, entries, reason: 'opening a session adds nothing to the cache');
        final overlays = <LiveOverlay>[];
        for (final have in const [4, 12, 24]) {
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, hasLength(3));
        // Cancel during the next update, when the membranes and patch of the whole stroke are ready
        // and it is about to render (stopped at debugBeforeRender).
        final reached = Completer<void>(), gate = Completer<void>();
        LiveSession.debugBeforeRender = () {
          if (!reached.isCompleted) reached.complete();
          return gate.future;
        };
        addTearDown(() => LiveSession.debugBeforeRender = null);
        final pending = session.update(_prefix(stroke, 40));
        await reached.future;
        session.cancel();
        gate.complete();
        LiveSession.debugBeforeRender = null;
        expect(await pending, isNull, reason: 'the update cancelled midway returns nothing and does not throw');
        expect(await session.update(stroke), isNull, reason: 'nothing comes out after the cancel');
        expect((await session.commit(_committed(stroke))).finals, isEmpty, reason: 'commit after a cancel has nothing to promote');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: 'after a cancel the cache has as many entries as before the stroke');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.count, 0, reason: '${live.count} image handles not disposed\n${live.describe()}');
      } finally {
        live.stop();
      }
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('release after a tap (no update), before the session is ready, or during an update: commit computes the stroke once more, and the promoted images match the cold render after commit', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      for (final whole in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final lod = whole ? 2 : 0;
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final rects = whole ? [layer.bounds] : [for (final id in layer.tiles) layer.rectOf(id)];
        final wholeRes = whole ? await ex.render(req(base, lod)) : null;
        final tiles = whole ? const <TileId, ({ui.Image image, int key})>{} : await tilesOf(ex, base, lod, layer.tiles);
        List<LiveTarget> targets() => [
          if (whole)
            LiveTarget(layer.bounds, image: wholeRes!.image)
          else
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ];
        // Clear the cache, so that no checkpoints exist and the session is not ready.
        cache.clear();
        final put = _heal(const Vec2(55, -35));
        var session = await ex.beginLive(req(base, lod), apply: put, targets: targets());
        expect(session.readyToStart, isFalse, reason: 'the canonical checkpoints are not in the cache');
        final tap = Stroke(id: const NodeId('s_tap'), radius: 14, hardness: 0.8, points: StrokePoints.fromVecs([Vec2(cx - 20, cy + 10)]));
        var promo = await session.commit(tap);
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        expect(promo.finals, isNotEmpty);
        var want = await cold(put(base, tap), lod, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'tap (whole=$whole): promoted ${e.key} ≠ cold render');
        }
        promo.dispose();

        // Release during an update: commit queues behind it and computes the whole stroke once
        // more.
        final stroke = _walk(96, Vec2(cx + 40, cy - 30), points: 30, radius: 12);
        session = await ex.beginLive(req(base, lod), apply: put, targets: targets());
        (await session.update(_prefix(stroke, 6)))?.dispose();
        final inFlight = session.update(_prefix(stroke, 18));
        final fin = _committed(stroke);
        final committing = session.commit(fin);
        (await inFlight)?.dispose();
        promo = await committing;
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        want = await cold(put(base, fin), lod, rects);
        expect(promo.finals, isNotEmpty);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'release during an update (whole=$whole): promoted ${e.key} ≠ cold render');
        }
        promo.dispose();
        expect(DocRenderExecutor.debugLiveSessions, 0);
        wholeRes?.dispose();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('stroke leaves the prepared range (no margin estimated before the stroke, large brush, painted to the edge of the targets): the range grows, every update matches the cold render, promotes as usual', () async {
      final base = docs['retouch']!.copyWith(geometry: docs['crop']!.geometry, develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      // Only some of the tiles are targets, so they read less than the whole layer.
      final ids = layer.tiles.take(2).toList();
      final tiles = await tilesOf(ex, base, 0, ids);
      final rects = [for (final id in ids) layer.rectOf(id)];
      final put = _heal(const Vec2(120, 90));
      final session = await ex.beginLive(req(base, 0), apply: put, targets: [
        for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      await session.prepareAhead();
      final planned = session.debugCanonPlanned.first;
      // From inside the prepared region to outside, in canonical layer coordinates: with a crop the
      // origin of the output layer is not 0.
      final from = Vec2(planned.right - 30.0, planned.top + 40.0);
      final stroke = Stroke(
        id: const NodeId('s_live'),
        radius: 26,
        hardness: 0.7,
        points: StrokePoints.fromVecs([for (var i = 0; i < 20; i++) Vec2(from.x + i * 4.0, from.y + i * 3.0)]),
      );
      final screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
      try {
        for (final have in const [2, 8, 14, 20]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 0, rects), 'heal, leaves the prepared range, first $have points');
        }
        expect(session.debugHealExtends, greaterThan(0), reason: 'this test has to take the path that grows the range');
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        final want = await cold(put(base, fin), 0, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'promoted ${e.key} ≠ cold render');
        }
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('viewport changes while painting (another session continues); request properties differ at release (no promotion, canonical side not stored)', () async {
      final base = docs['retouch']!.copyWith(geometry: docs['crop']!.geometry, develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final put = _heal(const Vec2(60, -45));
      final stroke = _walk(97, Vec2(cx - 40, cy), points: 60, radius: 10);
      // First paint on tiles at L0 and cancel, then continue on the base at L1.
      final l0 = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final t0 = await tilesOf(ex, base, 0, l0.tiles);
      var session = await ex.beginLive(req(base, 0), apply: put, targets: [
        for (final id in l0.tiles) LiveTarget(l0.rectOf(id), image: t0[id]!.image, key: t0[id]!.key),
      ]);
      var screen = _Screen({for (final id in l0.tiles) l0.rectOf(id): t0[id]!.image});
      screen.show(await session.update(_prefix(stroke, 20)));
      expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, 20)), 0, screen.targets.keys), 'before the viewport change');
      session.cancel();
      screen.dispose();
      final l1 = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final res = await ex.render(req(base, 1));
      session = await ex.beginLive(req(base, 1), apply: put, targets: [LiveTarget(l1.bounds, image: res.image)]);
      screen = _Screen({l1.bounds: res.image});
      try {
        for (final have in const [20, 41, 60]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 1, [l1.bounds]), 'after the viewport change, first $have points');
        }
        final entries = cache.length, stored = LiveSession.debugCanonStored, unpromoted = LiveSession.debugUnpromoted;
        // A debug switch that affects pixels changes while the session is open, similar to
        // full-size pixels being attached.
        debugDisableDither = true;
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        expect(promo.promoted, isFalse);
        expect(promo.finals, isEmpty);
        expect(LiveSession.debugUnpromoted, unpromoted + 1);
        expect(LiveSession.debugCanonStored, stored);
        expect(cache.length, entries);
      } finally {
        debugDisableDither = false;
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group("rasterizing a kept image fails (a real failure, debugFailDeferredPass): the session's call throws and nothing enters the cache", () {
    // The two rasterization paths. null is the backend's own: toImageSync on host and Windows,
    // where kept images are detached, and toImage on phones, where detaching returns the image
    // unchanged. false forces the second one, so the host covers the phone path too.
    final paths = <bool?>[null, if (!ui.ImageFilter.isShaderFilterSupported) false];
    // On the path where detaching returns the image unchanged this check is off by default
    // (`LiveSession.checkKeptOnImpeller`). These tests cover the check itself, so turn it on.
    setUp(() => LiveSession.checkKeptOnImpeller = true);
    tearDown(() {
      LiveSession.checkKeptOnImpeller = false;
      debugUseSyncRaster = null;
      debugFailDeferredPass = null;
    });

    /// Waits until the raster thread has finished the tasks it was given, because a failure is only
    /// visible after the task has run.
    ///
    /// Earlier readbacks may still be missing: checks that the session does not wait for are
    /// readbacks on Impeller (`verifyDeferredPasses`) and can return later than the one here.
    Future<void> rasterIdle() async {
      final rec = ui.PictureRecorder();
      ui.Canvas(rec);
      final pic = rec.endRecording();
      try {
        final img = await pic.toImage(1, 1);
        await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        img.dispose();
      } finally {
        pic.dispose();
      }
    }

    /// Keeps the raster thread busy with a slow task that is not awaited; tasks queued behind it do
    /// not run meanwhile.
    ///
    /// The caller disposes the returned image after use. Disposing it earlier would drop the task.
    ui.Image blockRaster() {
      final rec = ui.PictureRecorder();
      final c = ui.Canvas(rec);
      final paint = ui.Paint()..imageFilter = ui.ImageFilter.blur(sigmaX: 40, sigmaY: 40);
      for (var i = 0; i < 40; i++) {
        c.drawCircle(ui.Offset(100.0 + 45 * i, 100.0 + 45 * i), 300, paint..color = ui.Color(0xFF000000 + i * 4000));
      }
      final pic = rec.endRecording();
      try {
        return pic.toImageSync(2048, 2048);
      } finally {
        pic.dispose();
      }
    }

    /// Values of [failIn]:
    /// - `frame`: a tile merged in the last frame fails, then release.
    /// - `patch`: the patch of the last frame fails, then release. The patch is merged into the
    ///   image of the target in the same frame, before its raster task runs (the test keeps the
    ///   raster thread busy, [blockRaster]), so the merged image itself does not fail. If the task
    ///   runs before the merge, the engine reports it while recording and that `update` throws,
    ///   which also counts.
    /// - `inner`: an intermediate pass before the patch of the last frame fails, then release. The
    ///   patch drawn from it does not fail itself.
    /// - `fold`: the pass that folds the final blocks fails in the last frame, then release. Later
    ///   frames use its result.
    /// - `settle`: an image kept while settling the underlay fails. That frame only schedules a
    ///   check, and an `update` after the check throws. The test waits until it throws and does not
    ///   take another readback as a sign that the check is done.
    /// - `commit`: an image made at release fails: with tiles the coverage of the component in
    ///   output space, with [whole] (one target, settled by cells) the image composed from cells
    ///   and the full coverage.
    ///
    /// The last two run only on the path where detaching returns the image unchanged. With
    /// toImageSync an image is detached right away by drawing it again at its nominal size, which
    /// for the failed image of the hook is not the size of the pass.
    Future<void> run(bool? sync, String failIn, {bool whole = false}) async {
      debugUseSyncRaster = sync;
      final name = '${sync == null ? 'path of the backend' : 'forced toImage'}, $failIn${whole ? ', whole layer' : ''}';
      LiveSession.debugSettleAfter = failIn == 'settle' ? 1 : (whole ? 8 : null);
      LiveSession.debugCellEdge = whole ? 96 : null;
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = whole ? const <TileId, ({ui.Image image, int key})>{} : await tilesOf(ex, base, 1, layer.tiles);
      final wholeImage = whole ? (await ex.render(req(base, 1))).image : null;
      List<LiveTarget> targets() => whole
          ? [LiveTarget(layer.bounds, image: wholeImage)]
          : [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)];
      final rects = [for (final t in targets()) t.rect];
      // For `fold`, 270 points are 9 blocks, 8 of them final. They do not fit into one draw and are
      // folded right away.
      final stroke = _walk(
        31, Vec2(cx - 100, cy - 40), //
        points: failIn == 'fold' ? 270 : 12, radius: 8, within: ui.Rect.fromLTWH(cx - 130, cy - 70, 60, 60),
      );
      final committed = _into()(base, _committed(stroke));
      // Open, paint and cancel once first, so that things shared by the process and the checkpoints
      // for this stroke (coverage around the tip) exist.
      final warm = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
      (await warm.update(stroke))?.dispose();
      warm.cancel();

      // Passes that should fail are recognized by size: merged images and coverage are as large as
      // the target, patches are smaller.
      final size = whole ? (layer.bounds.width, layer.bounds.height) : (128, 128);
      // For `patch`, recognized by order: the patch is the last pass before the first merge in that
      // frame. Run the same frames in another session first and record the sizes of the deferred
      // passes of the last frame.
      int? patchAt;
      if (failIn == 'patch' || failIn == 'inner') {
        final probe = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
        (await probe.update(_prefix(stroke, 4)))?.dispose();
        (await probe.update(_prefix(stroke, 8)))?.dispose();
        final seen = <(int, int)>[];
        debugFailDeferredPass = (w, h) {
          seen.add((w, h));
          return false;
        };
        (await probe.update(stroke))?.dispose();
        debugFailDeferredPass = null;
        probe.cancel();
        patchAt = seen.indexOf(size) - (failIn == 'inner' ? 2 : 1);
        expect(patchAt, greaterThanOrEqualTo(0), reason: '$name: no patch found in the last frame (passes: $seen)');
        expect(seen[patchAt], isNot(size), reason: '$name: $seen');
      }
      var armed = false, failed = 0, nth = 0;
      var folds = 0;
      final blockers = <ui.Image>[];
      debugFailDeferredPass = (w, h) {
        if (!armed) return false;
        if (failIn == 'fold') {
          if (failed > 0 || StrokeFold.debugFolds == folds) return false;
          failed++;
          return true;
        }
        if (patchAt != null ? nth++ != patchAt : (w, h) != size) return false;
        failed++;
        // Queues the raster task of the patch behind a slow one, so that it has not run when the
        // merge is recorded.
        if (patchAt != null) blockers.add(blockRaster());
        return true;
      };
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
        addTearDown(session.cancel); // Do not leave the session to later tests on failure.
        final overlays = <LiveOverlay?>[];
        Object? updateError, commitError;
        overlays.add(await session.update(_prefix(stroke, 4)));
        if (failIn == 'frame' || failIn == 'patch' || failIn == 'inner' || failIn == 'fold') {
          overlays.add(await session.update(_prefix(stroke, 8)));
          folds = StrokeFold.debugFolds;
          armed = true;
          try {
            overlays.add(await session.update(stroke));
          } on ui.PictureRasterizationException {
            // The task of the patch ran before the merge was recorded and the engine reported it.
            // That also counts, and the commit after it still has to throw.
            if (failIn == 'frame') rethrow;
          }
          armed = false;
          await rasterIdle();
          for (final b in blockers) {
            b.dispose();
          }
        } else if (failIn == 'settle') {
          armed = true;
          overlays.add(await session.update(_prefix(stroke, 8)));
          armed = false;
          // Wait for the check itself. It is not awaited (a probe readback on Impeller) and its
          // result is visible only through calls to the session, so keep calling update until it
          // throws; if it never does, the assertion below fails. Waiting for another readback
          // (`rasterIdle`) is not enough, as the order of the two is not guaranteed. The first call
          // has new points and renders a frame, later ones only see whether the session recorded a
          // failure.
          for (var i = 0; i < 200 && updateError == null; i++) {
            await rasterIdle();
            try {
              overlays.add(await session.update(stroke));
            } catch (e) {
              updateError = e;
            }
          }
        } else {
          overlays.add(await session.update(stroke));
          armed = true;
        }
        final entries = cache.length, bytes = cache.bytes;
        LivePromotion? promo;
        try {
          promo = await session.commit(_committed(stroke));
          await promo.coverageStored;
        } catch (e) {
          commitError = e;
        }
        armed = false;
        expect(failed, greaterThan(0), reason: '$name: no pass was made to fail (none with size $size)');
        // Look at the cache first: a failed image stored under the committed key would show up as
        // an extra entry.
        expect(cache.length, entries, reason: '$name: an image failed to rasterize, but the cache has more entries');
        expect(cache.bytes, bytes, reason: name);
        expect(promo, isNull, reason: '$name: the promotion returned a result as usual');
        if (failIn == 'settle') {
          expect(isRasterizationFailure(updateError), isTrue, reason: '$name: the update after settling the underlay should throw ($updateError)');
        }
        expect(isRasterizationFailure(commitError), isTrue, reason: '$name: commit should throw ($commitError)');
        expect(DocRenderExecutor.debugLiveSessions, 0, reason: name);
        for (final o in overlays) {
          o?.dispose();
        }
        await live.settle();
        expect(live.count, 0, reason: '$name: ${live.count} image handles not disposed\n${live.describe()}');
      } finally {
        live.stop();
        debugFailDeferredPass = null;
      }
      // Everything works afterwards: the committed document rendered with the cache matches the
      // cold render, and the same stroke promotes as usual.
      final want = await cold(committed, 1, rects);
      Future<Map<TileRect, Uint8List>> cached() async {
        final out = <TileRect, Uint8List>{};
        if (whole) {
          final res = await ex.render(req(committed, 1));
          out[layer.bounds] = await _pixels(res.image);
          res.dispose();
        } else {
          final got = await tilesOf(ex, committed, 1, layer.tiles);
          for (final id in layer.tiles) {
            out[layer.rectOf(id)] = await _pixels(got[id]!.image);
            got[id]!.image.dispose();
          }
        }
        return out;
      }

      cache.clear();
      final again = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
      (await again.update(stroke))?.dispose();
      final promo = await again.commit(_committed(stroke));
      await promo.coverageStored;
      expect(promo.promoted, isTrue, reason: name);
      expect(promo.finals, isNotEmpty, reason: name);
      promo.dispose();
      expectSame(await cached(), want, '$name, rendered with the cache after the next stroke is promoted');
      wholeImage?.dispose();
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }

    for (final sync in paths) {
      final path = sync == null ? 'path of the backend' : 'forced toImage path';
      test('$path: a tile merged in the last frame fails → commit throws, not in the cache', () => run(sync, 'frame'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path: the patch of the last frame fails (merged into a target image that does not fail itself) → commit throws, not in the cache', () => run(sync, 'patch'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path: the pass that folds the final blocks fails in the last frame → throws, not in the cache', () => run(sync, 'fold'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path: an intermediate pass for the patch of the last frame fails (the patch does not fail itself) → commit throws, not in the cache', () => run(sync, 'inner'),
          timeout: const Timeout(Duration(minutes: 20)));
      if (sync == false || ui.ImageFilter.isShaderFilterSupported) {
        test('$path: an image kept while settling the underlay fails → a later update throws, and so does commit', () => run(sync, 'settle'),
            timeout: const Timeout(Duration(minutes: 20)));
        test('$path: the coverage of the component in output space fails at release → commit throws, not in the cache', () => run(sync, 'commit'),
            timeout: const Timeout(Duration(minutes: 20)));
        test('$path: the whole layer composed from cells fails at release → commit throws, not in the cache', () => run(sync, 'commit', whole: true),
            timeout: const Timeout(Duration(minutes: 20)));
      }
    }
  });

  test('where detaching returns the image unchanged, kept images are not checked by default: no checks while painting, no wait at release, promotes as usual, and renders with the cache match the cold render', () async {
    addTearDown(() {
      debugUseSyncRaster = null;
      LiveSession.debugSettleAfter = null;
    });
    // This is the normal path on phones; force it on host and Windows.
    if (!ui.ImageFilter.isShaderFilterSupported) debugUseSyncRaster = false;
    expect(LiveSession.checkKeptOnImpeller, isFalse, reason: 'default value');
    expect(deferredResultsNeedMark, isTrue);
    // Settle the underlay every frame. With the check on, each time would schedule one.
    LiveSession.debugSettleAfter = 1;
    final base = docs['locals']!;
    final cache = newCache();
    final ex = DocRenderExecutor(shaders, cache: cache);
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
    final tiles = await tilesOf(ex, base, 1, layer.tiles);
    final targets = [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)];
    final stroke = _walk(31, Vec2(cx - 100, cy - 40), points: 12, radius: 8, within: ui.Rect.fromLTWH(cx - 130, cy - 70, 60, 60));
    final committed = _into()(base, _committed(stroke));
    final checks = LiveSession.debugKeptChecks, marks = LiveSession.debugKeptMarks;
    final live = LiveImages();
    try {
      final session = await ex.beginLive(req(base, 1), apply: _into(), targets: targets);
      (await session.update(_prefix(stroke, 4)))?.dispose();
      (await session.update(_prefix(stroke, 8)))?.dispose();
      (await session.update(stroke))?.dispose();
      final promo = await session.commit(_committed(stroke));
      await promo.coverageStored;
      expect(promo.promoted, isTrue);
      expect(promo.finals, isNotEmpty);
      expect(LiveSession.debugKeptMarks, marks, reason: 'a check was scheduled while painting');
      expect(LiveSession.debugKeptChecks, checks, reason: 'release waited for a check');
      promo.dispose();
      expect(DocRenderExecutor.debugLiveSessions, 0);
      // The session has released all its images (without the check, those kept for it are released
      // at once), so only the cached ones are left.
      cache.clear();
      await live.settle();
      expect(live.count, 0, reason: '${live.count} image handles not disposed\n${live.describe()}');
    } finally {
      live.stop();
    }
    // Paint again: what is promoted into the cache matches the cold render.
    final again = await ex.beginLive(req(base, 1), apply: _into(), targets: targets);
    (await again.update(stroke))?.dispose();
    final promo = await again.commit(_committed(stroke));
    await promo.coverageStored;
    promo.dispose();
    final want = await cold(committed, 1, [for (final id in layer.tiles) layer.rectOf(id)]);
    final got = await tilesOf(ex, committed, 1, layer.tiles);
    final out = <TileRect, Uint8List>{};
    for (final id in layer.tiles) {
      out[layer.rectOf(id)] = await _pixels(got[id]!.image);
      got[id]!.image.dispose();
    }
    expectSame(out, want, 'not checked by default: rendered with the cache after promotion');
    for (final t in tiles.values) {
      t.image.dispose();
    }
    cache.clear();
  }, timeout: const Timeout(Duration(minutes: 5)));

  group('request properties: promotion follows the request at the start and is skipped when they no longer match', () {
    // Like a RAW: the UI holds level 1 of the pyramid, and the full-size pixels are attached later
    // (for an image from the decode cache, `ImageNotifier.requestFullSource` decodes for a few
    // seconds). The document needs resampling, so output L1 reads canonical L0, which is finer than
    // that image and depends on whether there are pixels (`DocRenderExecutor.sourceKeyFor`).
    for (final late in [false, true]) {
      test(late ? 'pixels are attached while painting: no promotion, and the committed document rendered with the cache matches the cold render' : 'for comparison: pixels are there from the start, promotes as usual', () async {
        final px = SourcePixels.copyOf(await _pixels(image), kW, kH);
        final level = await pyramidLevelFromPixels(shaders, px, 1);
        SourcePixels.attach(level, late ? null : px);
        addTearDown(() {
          SourcePixels.attach(level, null);
          level.dispose();
          px.release();
        });
        final src = CanonicalSource(level, sourceOf(kW, kH));
        DocRenderRequest rq(EditDocument d) =>
            DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: src, outputLod: 1);
        final base = withLocals('crop');
        final cache = newCache();
        addTearDown(cache.clear);
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
        // Base only (fit): the image of the whole layer with its content key.
        final shown = await ex.render(rq(base));
        addTearDown(shown.dispose);
        final session = await ex.beginLive(
          rq(base),
          apply: _into(),
          targets: [LiveTarget(layer.bounds, image: shown.image, key: shown.contentKey)],
        );
        final stroke = _walk(31, Vec2(cx - 60, cy), points: 40);
        (await session.update(_prefix(stroke, 20)))?.dispose();
        // The pixels arrive and are attached to the same image, which keeps the identity of the
        // source.
        if (late) SourcePixels.attach(level, px);
        expect(src.pixels, isNotNull);
        (await session.update(_prefix(stroke, 40)))?.dispose();
        final fin = _committed(stroke);
        final committed = _into()(base, fin);
        final entries = cache.length;
        final promo = await session.commit(fin);
        await promo.coverageStored;
        expect(promo.finals.isEmpty, late, reason: late ? 'the session computed its pixels without full size, so it must not promote them under the current keys' : 'promotes as usual');
        if (late) expect(cache.length, entries, reason: 'no promotion: nothing enters the cache');
        promo.dispose();
        // The committed document, with the cache and cold.
        final before = Map.of(ex.debugNodeRuns);
        final warm = await ex.render(rq(committed));
        if (!late) expect(ex.debugNodeRuns, before, reason: 'everything hits the cache after promotion');
        final cold = await DocRenderExecutor(shaders).render(rq(committed));
        final a = await _pixels(warm.image), b = await _pixels(cold.image);
        warm.dispose();
        cold.dispose();
        expect(listEquals(a, b), isTrue, reason: 'the committed document rendered with the cache differs from the cold render (equal keys, different pixels)');
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('session opened from a transient request: its checkpoints, frames and promoted keys are transient', () async {
      // With denoise, level 1 as the canonical layer and full size available, final renders denoise
      // at full size and then downsample, while transient ones denoise on the level itself.
      final base = docs['locals']!.copyWith(
        develop: docs['locals']!.develop.copyWith(denoiseLuma: 60, denoiseColor: 40),
      );
      DocRenderRequest rq(EditDocument d, {required bool transient}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: source,
        outputLod: 1,
        transient: transient,
      );
      Future<Uint8List> whole(DocRenderExecutor e, EditDocument d, {required bool transient}) async {
        final r = await e.render(rq(d, transient: transient));
        try {
          return await _pixels(r.image);
        } finally {
          r.dispose();
        }
      }

      final stroke = _walk(52, Vec2(cx - 60, cy), points: 40);
      final fin = _committed(stroke);
      final committed = _into()(base, fin);
      final coldT = await whole(DocRenderExecutor(shaders), committed, transient: true);
      final coldF = await whole(DocRenderExecutor(shaders), committed, transient: false);
      expect(listEquals(coldT, coldF), isFalse, reason: 'the two ways of denoising give different pixels in this document, otherwise this measures nothing');
      final cache = newCache();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final shown = await ex.render(rq(base, transient: true));
      addTearDown(shown.dispose);
      final session = await ex.beginLive(
        rq(base, transient: true),
        apply: _into(),
        targets: [LiveTarget(layer.bounds, image: shown.image, key: shown.contentKey)],
      );
      (await session.update(_prefix(stroke, 20)))?.dispose();
      final last = await session.update(_prefix(stroke, 40));
      expect(listEquals(await _pixels(last!.images[layer.bounds]!), coldT), isTrue, reason: 'the last frame matches the transient cold render');
      last.dispose();
      final promo = await session.commit(fin);
      await promo.coverageStored;
      expect(promo.finals, isNotEmpty);
      promo.dispose();
      // Transient request: hits everything and matches the cold render.
      final before = Map.of(ex.debugNodeRuns);
      expect(listEquals(await whole(ex, committed, transient: true), coldT), isTrue, reason: 'transient request');
      expect(ex.debugNodeRuns, before, reason: 'promoted under transient keys: a transient request runs no node');
      // Final request: must not get transient pixels.
      expect(listEquals(await whole(ex, committed, transient: false), coldF), isTrue, reason: 'final request');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('the test hook debugOutputLod reaches every request of the session (frames and promotion are at that level)', () async {
      final base = docs['locals']!;
      DocRenderRequest rq(EditDocument d) =>
          DocRenderRequest(document: d, purpose: DocPurpose.export, source: source, debugOutputLod: 1);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.export, 1);
      Future<Map<TileRect, Uint8List>> tiles(DocRenderExecutor e, EditDocument d) async {
        final out = <TileRect, Uint8List>{};
        final images = <TileId, ui.Image>{};
        await e.renderTiles(rq(d), layer.tiles, (id, img) => images[id] = img);
        for (final en in images.entries) {
          out[layer.rectOf(en.key)] = await _pixels(en.value);
          en.value.dispose();
        }
        return out;
      }

      final cache = newCache();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final stroke = _walk(53, Vec2(cx - 60, cy), points: 40);
      final fin = _committed(stroke);
      final committed = _into()(base, fin);
      final session = await ex.beginLive(
        rq(base),
        apply: _into(),
        targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id))],
      );
      final screen = _Screen({for (final id in layer.tiles) layer.rectOf(id): null});
      try {
        screen.show(await session.update(_prefix(stroke, 40)));
        final want = await tiles(DocRenderExecutor(shaders), committed);
        expectSame(await screen.pixels(), want, 'last frame');
        final promo = await session.commit(fin);
        await promo.coverageStored;
        promo.dispose();
        final before = Map.of(ex.debugNodeRuns);
        expectSame(await tiles(ex, committed), want, 'after promotion');
        expect(ex.debugNodeRuns, before, reason: 'everything hits the cache after promotion');
      } finally {
        session.cancel();
        screen.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('fallback to the trace', () {
    setUp(() => LiveSession.debugWaitForCoverage = false);

    test('not ready: returns pending, and prepares only when the caller asks; the first frame after that has the whole stroke so far, every later frame matches the cold render, and it promotes as usual', () async {
      for (final whole in [false, true]) {
        final lod = whole ? 2 : 1;
        final base = docs['locals']!;
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        if (whole) {
          final r = await ex.render(req(base, lod));
          screen.targets[layer.bounds] = r.image;
        } else {
          final tiles = await tilesOf(ex, base, lod, layer.tiles);
          for (final e in tiles.entries) {
            screen.targets[layer.rectOf(e.key)] = e.value.image;
          }
        }
        final rects = screen.targets.keys.toList();
        // The committed coverage of this component is not in the cache before the stroke.
        cache.clear();
        final session = await ex.beginLive(
          req(base, lod),
          apply: _into(),
          targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])],
        );
        final stroke = _walk(43, Vec2(cx - 100, cy), points: 70);
        try {
          final first = await session.update(_prefix(stroke, 6));
          expect(first?.pending, isTrue, reason: 'no committed coverage at hand: no frame possible (whole=$whole)');
          expect(session.realShown, isFalse);
          // Another frame is not possible either. The caller (the viewport) starts preparing after
          // the frame that shows the trace; call it directly here.
          expect((await session.update(_prefix(stroke, 12)))?.pending, isTrue);
          expect(session.preparing, isFalse, reason: 'update does not start preparing by itself');
          final p = session.prepare(_prefix(stroke, 12));
          expect(identical(session.prepare(_prefix(stroke, 12)), p), isTrue, reason: 'does not prepare twice at the same time');
          await p;
          expect(session.debugPendingFrames, 2);
          expect(session.debugPrepareMs, isNotNull);
          // Ready: the whole stroke so far.
          screen.show(await session.update(_prefix(stroke, 20)));
          expect(session.realShown, isTrue);
          expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, 20)), lod, rects), 'first frame after preparation (whole=$whole)');
          for (final n in [33, 51, 70]) {
            screen.show(await session.update(_prefix(stroke, n)));
            expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, n)), lod, rects), 'first $n points (whole=$whole)');
          }
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'promoted ${e.key} (whole=$whole)');
          }
          promo.dispose();
        } finally {
          session.cancel();
          screen.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// Session opened with all targets drawn and the cache cleared, so there is no committed
    /// coverage at all. [mask] is the whole-image mask hint, [whole] uses one target for the whole
    /// layer.
    Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(
      DocRenderExecutor ex,
      TileCache cache,
      EditDocument base,
      int lod, {
      bool whole = false,
      bool mask = false,
      bool clear = true,
    }) async {
      final local = mask ? _local : null;
      final layer = DocRenderExecutor.outputLayer(base, mask ? DocPurpose.maskView : DocPurpose.viewport, lod);
      final screen = _Screen({});
      if (whole || mask) {
        screen.targets[layer.bounds] = (await ex.render(req(base, lod, mask: local))).image;
      } else {
        final tiles = await tilesOf(ex, base, lod, layer.tiles);
        for (final e in tiles.entries) {
          screen.targets[layer.rectOf(e.key)] = e.value.image;
        }
      }
      if (clear) cache.clear();
      final rects = screen.targets.keys.toList();
      final session = await ex.beginLive(
        req(base, lod, mask: local),
        apply: _into(),
        targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])],
      );
      return (session: session, screen: screen, rects: rects);
    }

    for (final (name, lod, whole, mask) in [
      ('tiles, L0', 0, false, false),
      ('base only, L1', 1, true, false),
      ('mask hint, L1', 1, true, true),
    ]) {
      test('stroke leaves the block at hand after a real result ($name): update prepares nothing while readyForNext holds, and every frame after prepareNext matches the cold render', () async {
        LiveSession.debugTipMargin = 8;
        final base = docs['locals']!;
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final (:session, :screen, :rects) = await open(ex, cache, base, lod, whole: whole, mask: mask);
        final stroke = _walk(51 + lod, Vec2(cx - 60, cy + 10), points: 80, radius: 18, step: 7);
        final r = math.Random(5);
        try {
          expect(session.readyForNext(_prefix(stroke, 3)), isFalse, reason: 'no block at hand');
          await session.prepare(_prefix(stroke, 3));
          var n = 3, waited = 0, frame = 0;
          screen.show(await session.update(_prefix(stroke, n)));
          expect(session.realShown, isTrue);
          while (n < stroke.points.length) {
            n = math.min(stroke.points.length, n + 1 + r.nextInt(5));
            final p = _prefix(stroke, n);
            if (!session.readyForNext(p)) {
              waited++;
              final had = session.debugTipBlocks;
              final job = session.prepareNext(p);
              expect(session.preparing, isTrue);
              expect(identical(session.prepareNext(p), job), isTrue, reason: 'does not prepare twice at the same time');
              expect(session.readyForNext(p), isFalse, reason: 'preparing');
              await job;
              expect(session.debugTipBlocks, had + 1);
              expect(session.readyForNext(p), isTrue, reason: 'first $n points: ready');
            }
            final had = session.debugTipBlocks;
            screen.show(await session.update(p));
            expect(session.debugTipBlocks, had, reason: 'first $n points: update prepared another block');
            final c = await session.debugCompareWithFull();
            if (c != null) expect(c.differing, 0, reason: 'first $n points: ${c.valid} differs from the full coverage');
            if (++frame % 3 == 0 || n == stroke.points.length) {
              final want = await cold(_into()(base, p), lod, rects, mask: mask ? _local : null);
              expectSame(await screen.pixels(), want, '$name, first $n points');
            }
          }
          expect(waited, greaterThanOrEqualTo(2), reason: 'the stroke should leave two blocks');
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects, mask: mask ? _local : null);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'promoted ${e.key}');
          }
          promo.dispose();
        } finally {
          session.cancel();
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('full committed coverage at hand: readyForNext always holds', () async {
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final (:session, :screen, :rects) = await open(ex, cache, base, 1, whole: true, clear: false);
      final stroke = _walk(61, Vec2(cx - 60, cy + 10), points: 60, radius: 18, step: 7);
      try {
        for (final n in [4, 20, 41, 60]) {
          expect(session.readyForNext(_prefix(stroke, n)), isTrue);
          screen.show(await session.update(_prefix(stroke, n)));
        }
        expect(session.debugTipBlocks, 0);
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), 'last frame');
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    });

    test('stroke leaves the block at hand while the coverage of the last stroke is still being stored: cached blocks that lack only that stroke are used without waiting', () async {
      LiveSession.debugTipMargin = 8;
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final a = await open(ex, cache, base, 1, whole: true);
      final path = _walk(52, Vec2(cx - 60, cy + 10), points: 80, radius: 18, step: 7);
      final gate = Completer<void>();
      LiveSession? second;
      try {
        // The last stroke left several blocks. They are still cached, without the stroke itself.
        final prev = _committed(path).copyWith(id: const NodeId('s_prev'));
        for (var n = 4; ; n = math.min(80, n + 4)) {
          final p = _prefix(prev, n);
          if (!a.session.realShown) await a.session.prepare(p);
          if (a.session.realShown && !a.session.readyForNext(p)) await a.session.prepareNext(p);
          a.screen.show(await a.session.update(p));
          if (n == 80) break;
        }
        expect(a.session.debugTipBlocks, greaterThanOrEqualTo(3));
        LiveSession.debugBeforeStore = () => gate.future;
        final promo = await a.session.commit(prev);
        promo.finals.forEach((rect, f) => a.screen.targets[rect] = f.image.clone());
        final doc = _into()(base, prev);
        final s = second = await ex.beginLive(
          req(doc, 1),
          apply: _into(),
          targets: [for (final r in a.rects) LiveTarget(r, image: a.screen.targets[r])],
        );
        // This stroke takes the same path and is thinner, so everything it reads is in those
        // blocks.
        final stroke = path.copyWith(radius: 15);
        for (var n = 4; ; n = math.min(80, n + 4)) {
          final p = _prefix(stroke, n);
          expect(n == 4 ? s.readyFor(p) : s.readyForNext(p), isTrue, reason: 'first $n points');
          a.screen.show(await s.update(p).timeout(const Duration(seconds: 20)));
          if (n == 80) break;
        }
        expect(gate.isCompleted, isFalse);
        expect(s.debugTipBlocks, 0);
        expectSame(await a.screen.pixels(), await cold(_into()(doc, stroke), 1, a.rects), 'last stroke still being stored');
        gate.complete();
        await promo.coverageStored;
        promo.dispose();
      } finally {
        LiveSession.debugBeforeStore = null;
        if (!gate.isCompleted) gate.complete();
        a.session.cancel();
        second?.cancel();
        a.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('two sessions need the same block on the same level: it is drawn once; when the one drawing it closes midway, the other draws it', () async {
      LiveSession.debugTipMargin = 8;
      final base = docs['locals']!;
      for (final closeFirst in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final a = await open(ex, cache, base, 1);
        final b = await open(ex, cache, base, 1, mask: true);
        final stroke = _walk(52, Vec2(cx - 60, cy + 10), points: 80, radius: 18, step: 7);
        try {
          var n = 3;
          await Future.wait([for (final s in [a, b]) s.session.prepare(_prefix(stroke, n))]);
          for (final s in [a, b]) {
            s.screen.show(await s.session.update(_prefix(stroke, n)));
            expect(s.session.realShown, isTrue);
          }
          while (a.session.readyForNext(_prefix(stroke, n)) || b.session.readyForNext(_prefix(stroke, n))) {
            for (final s in [a, b]) {
              if (s.session.readyForNext(_prefix(stroke, n))) s.screen.show(await s.session.update(_prefix(stroke, n)));
            }
            n++;
          }
          final p = _prefix(stroke, n);
          int blocks() => a.session.debugTipBlocks + b.session.debugTipBlocks;
          final had = blocks();
          final gate = Completer<void>();
          LiveSession.debugWhileDrawing = (_) => gate.future;
          final jobs = [for (final s in [a, b]) s.session.prepareNext(p)];
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(LiveSession.debugDrawingBlocks(ex), 1, reason: 'the later one waits for the first instead of drawing it again');
          if (closeFirst) a.session.cancel();
          gate.complete();
          await Future.wait(jobs);
          LiveSession.debugWhileDrawing = null;
          expect(LiveSession.debugDrawingBlocks(ex), 0);
          expect(blocks(), had + 1);
          expect(b.session.prepareFailed, isFalse);
          expect(b.session.readyForNext(p), isTrue);
          for (final s in [if (!closeFirst) a, b]) {
            s.screen.show(await s.session.update(p));
            final mask = identical(s, b) ? _local : null;
            expectSame(await s.screen.pixels(), await cold(_into()(base, p), 1, s.rects, mask: mask), 'first $n points');
          }
        } finally {
          LiveSession.debugWhileDrawing = null;
          for (final s in [a, b]) {
            s.session.cancel();
            s.screen.dispose();
          }
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('ready (readyToStart) means that the first update is a real result: without any one of the checkpoints or the committed coverage the session is not ready', () async {
      for (final (name, docName, lod, whole) in [
        ('tile L1', 'locals', 1, false),
        ('base L2', 'locals', 2, true),
        ('rotation + straighten + crop, tiles L0', 'crop', 0, false),
        // The local adjustment of this stroke has another brush component that subtracts; its
        // coverage in output space is a checkpoint too.
        ('everything, tiles L1', 'rich', 1, false),
      ]) {
        final base = switch (docName) {
          'locals' => docs['locals']!,
          'rich' => rich(),
          _ => withLocals(docName),
        };
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        if (whole) {
          final r = await ex.render(req(base, lod));
          screen.targets[layer.bounds] = r.image;
        } else {
          final tiles = await tilesOf(ex, base, lod, layer.tiles);
          for (final e in tiles.entries) {
            screen.targets[layer.rectOf(e.key)] = e.value.image;
          }
        }
        final rects = screen.targets.keys.toList();
        Future<LiveSession> open() =>
            ex.beginLive(req(base, lod), apply: _into(), targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])]);
        // Preparation when idle: the committed coverage that all targets together need.
        Future<void> prewarm() => ex.prewarmCoverage(req(base, lod), layer.tiles, _local);
        // A stroke at the edge of a target whose tip reaches outside the layer counts too: ready
        // means ready for any stroke on the targets.
        final strokes = [
          _walk(61, Vec2(cx - 60, cy - 10), points: 30),
          _walk(62, Vec2(6, cy), points: 12, radius: 30),
        ];
        try {
          await prewarm();
          // Everything at hand: ready, and the first frame is a real result.
          for (final stroke in strokes) {
            final s = await open();
            try {
              expect(s.readyToStart, isTrue, reason: 'checkpoints and committed coverage are all there ($name)');
              final o = await s.update(_prefix(stroke, 1));
              expect(o?.pending ?? false, isFalse, reason: 'ready, but the first frame is pending ($name)');
              expect(s.realShown, isTrue, reason: name);
              expect(s.debugTipBlocks, 0, reason: 'ready, but the first frame prepares coverage around the tip ($name)');
              o?.dispose();
            } finally {
              s.cancel();
            }
          }
          // A checkpoint of the targets is evicted: the image after `warp`, or the coverage of
          // other components in output space.
          for (final kind in [CacheKind.warped, if (docName == 'rich') CacheKind.mask]) {
            cache.clearKind(kind);
            final s = await open();
            try {
              expect(s.readyToStart, isFalse, reason: '${kind.name} not in the cache: not ready ($name)');
              expect((await s.update(_prefix(strokes[0], 1)))?.pending, isTrue, reason: name);
              await s.prepare(_prefix(strokes[0], 1));
              final o = await s.update(_prefix(strokes[0], 6));
              expect(o?.pending ?? false, isFalse, reason: 'after preparation ($name)');
              final shown = _Screen(Map.of(screen.targets))..show(o);
              expectSame(
                await shown.pixels(),
                await cold(_into()(base, _prefix(strokes[0], 6)), lod, rects),
                'first frame after preparing ${kind.name} ($name)',
              );
              shown.overlay?.dispose();
            } finally {
              s.cancel();
            }
            // The checkpoints computed now are cached, so another session is ready at once.
            final again = await open();
            try {
              expect(again.readyToStart, isTrue, reason: 'after ${kind.name} was prepared ($name)');
            } finally {
              again.cancel();
            }
          }
          // The committed coverage is not in the cache.
          cache.clearKind(CacheKind.coverage);
          final s = await open();
          try {
            expect(s.readyToStart, isFalse, reason: 'committed coverage not in the cache: not ready ($name)');
            expect((await s.update(_prefix(strokes[0], 1)))?.pending, isTrue, reason: name);
            await prewarm();
            expect(s.readyToStart, isTrue, reason: 'after preparation has drawn it ($name)');
            final o = await s.update(_prefix(strokes[0], 6));
            expect(o?.pending ?? false, isFalse, reason: name);
            o?.dispose();
          } finally {
            s.cancel();
          }
          // Only some tiles are targets (those visible in the viewport), and the prepared coverage
          // has only the part they need. For a stroke at the edge of a target whose tip reaches
          // outside, the first frame is still a real result, as each frame draws only the part
          // inside the targets.
          if (docName == 'locals' && !whole) {
            cache.clearKind(CacheKind.coverage);
            final id = layer.tiles.first;
            final r = layer.rectOf(id);
            await ex.prewarmCoverage(req(base, lod), [id], _local);
            final one = await ex.beginLive(req(base, lod), apply: _into(), targets: [LiveTarget(r, image: screen.targets[r])]);
            try {
              expect(one.readyToStart, isTrue, reason: 'one tile as the target ($name)');
              // The sample document has no geometry: output layer pixels × 2^lod are C.
              final k = (1 << lod).toDouble();
              final edge = strokeOf('s_edge', [Vec2((r.right - 2) * k, (r.top + r.height / 2) * k)], radius: 24);
              final o = await one.update(edge);
              expect(o?.pending ?? false, isFalse, reason: 'the tip reaches outside the target: ready, but the first frame is pending ($name)');
              expect(one.debugTipBlocks, 0, reason: name);
              final shown = _Screen({r: screen.targets[r]})..show(o);
              expectSame(await shown.pixels(), await cold(_into()(base, edge), lod, [r]), 'the tip reaches outside the target ($name)');
              shown.overlay?.dispose();
            } finally {
              one.cancel();
            }
          }
        } finally {
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('preparation before the stroke (prepareAhead): the checkpoints that targets lack are computed as one batch and cached, then the session is ready; every frame matches the cold render, promotes as usual', () async {
      for (final (name, docName, lod) in [('everything, tiles L1', 'rich', 1), ('rotation + straighten + crop, tiles L0', 'crop', 0)]) {
        final base = docName == 'rich' ? rich() : withLocals(docName);
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        final tiles = await tilesOf(ex, base, lod, layer.tiles);
        for (final e in tiles.entries) {
          screen.targets[layer.rectOf(e.key)] = e.value.image;
        }
        final rects = screen.targets.keys.toList();
        expect(rects.length, greaterThan(2), reason: 'there should be several targets ($name)');
        await ex.prewarmCoverage(req(base, lod), layer.tiles, _local);
        // The cache was under pressure and all checkpoints of the targets are gone.
        cache.clearKind(CacheKind.warped);
        cache.clearKind(CacheKind.mask);
        final session = await ex.beginLive(
          req(base, lod),
          apply: _into(),
          targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])],
        );
        final stroke = _walk(71, Vec2(cx - 80, cy - 20), points: 48);
        try {
          expect(session.debugUnpinnedTargets, rects.length, reason: name);
          expect(session.readyToStart, isFalse, reason: name);
          final keys = session.checkpointKeys;
          expect(keys, isNotEmpty, reason: name);
          expect(keys.any((k) => cache.contains(k.$1, k.$2)), isFalse, reason: 'no checkpoints in the cache ($name)');
          final warps = ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0;
          final p = session.prepareAhead();
          expect(session.preparing, isTrue);
          expect(session.readyToStart, isFalse, reason: 'still preparing ($name)');
          expect(identical(session.prepareAhead(), p), isTrue, reason: 'does not prepare twice at the same time');
          expect(identical(session.prepare(_prefix(stroke, 1)), p), isTrue, reason: 'a stroke starting now waits for this same preparation ($name)');
          await p;
          expect(session.debugUnpinnedTargets, 0, reason: name);
          expect(session.readyToStart, isTrue, reason: 'ready after preparation ($name)');
          expect((ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0) - warps, rects.length, reason: 'warp runs once per target ($name)');
          expect(keys.every((k) => cache.contains(k.$1, k.$2)), isTrue, reason: 'all computed checkpoints are cached ($name)');
          expect(session.debugRunLeftovers, 0, reason: 'after preparation the execution holds no images of the batch ($name)');
          await session.prepareAhead();
          expect((ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0) - warps, rects.length, reason: 'everything at hand: nothing more to prepare ($name)');
          // Ready, so the first frame is a real result. The checkpoints were computed as one batch,
          // and the picture still matches the cold render.
          for (final n in [1, 9, 24, 48]) {
            final o = await session.update(_prefix(stroke, n));
            expect(o?.pending ?? false, isFalse, reason: 'first $n points ($name)');
            screen.show(o);
            expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, n)), lod, rects), 'first $n points ($name)');
          }
          expect(session.debugPendingFrames, 0, reason: name);
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'promoted ${e.key} ($name)');
          }
          promo.dispose();
          // Another session takes the checkpoints from the cache without preparation.
          final again = await ex.beginLive(
            req(_into()(base, fin), lod),
            apply: _into(),
            targets: [for (final r in rects) LiveTarget(r)],
          );
          expect(again.debugUnpinnedTargets, 0, reason: 'checkpoints are cached ($name)');
          again.cancel();
        } finally {
          session.cancel();
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    // After the release of a stroke its coverage is still being stored
    // (`LivePromotion.coverageStored`). The next session does not wait: it has the version before
    // that stroke and draws the missing stroke on top in every frame.
    for (final whole in [false, true]) {
      test('session for the next stroke while the coverage of the last one is still being stored (${whole ? 'base L1' : 'tiles L0'}): ready without waiting, every frame matches the cold render;'
          ' uses the complete block once stored', () async {
        final gates = [Completer<void>(), Completer<void>()];
        var stores = 0;
        LiveSession.debugBeforeStore = () => gates[stores++].future;
        addTearDown(() {
          LiveSession.debugBeforeStore = null;
          for (final g in gates) {
            if (!g.isCompleted) g.complete();
          }
        });
        final lod = whole ? 1 : 0;
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final base = docs['locals']!;
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        // Replaces the picture with the targets of [d] rendered with the cache.
        Future<void> showDoc(EditDocument d) async {
          screen.dispose();
          screen.targets.clear();
          if (whole) {
            screen.targets[layer.bounds] = (await ex.render(req(d, lod))).image;
          } else {
            final tiles = await tilesOf(ex, d, lod, layer.tiles);
            for (final e in tiles.entries) {
              screen.targets[layer.rectOf(e.key)] = e.value.image;
            }
          }
        }

        final sessions = <LiveSession>[];
        Future<LiveSession> begin(EditDocument d) async {
          final s = await ex.beginLive(
            req(d, lod),
            apply: _into(),
            targets: [for (final e in screen.targets.entries) LiveTarget(e.key, image: e.value)],
          );
          sessions.add(s);
          return s;
        }

        // Paints [stroke] up to the given numbers of points: every frame is a real result and
        // matches the cold render.
        Future<void> frames(LiveSession s, EditDocument on, Stroke stroke, List<int> counts, String where) async {
          for (final n in counts) {
            final o = await s.update(_prefix(stroke, n));
            expect(o?.pending ?? false, isFalse, reason: '$where, first $n points: should be a real result');
            screen.show(o);
            expectSame(
              await screen.pixels(),
              await cold(_into()(on, _prefix(stroke, n)), lod, screen.targets.keys),
              '$where, first $n points',
            );
          }
        }

        Future<void> sameAsFull(LiveSession s, String where) async {
          final c = await s.debugCompareWithFull();
          expect(c, isNotNull, reason: '$where: no committed coverage at hand');
          expect(c!.differing, 0, reason: '$where: the block at hand ${c.valid} (with the missing strokes added) differs from drawing it from the start');
        }

        try {
          await showDoc(base);
          await ex.prewarmCoverage(req(base, lod), layer.tiles, _local);
          // First stroke: painted and released as usual, with storing held up.
          final s1 = _walk(91, Vec2(cx - 70, cy - 10), points: 40).copyWith(id: const NodeId('s_behind_1'));
          final a = await begin(base);
          expect(a.readyToStart, isTrue, reason: 'first stroke: committed coverage prepared');
          expect(a.debugBaseBehind, 0);
          await frames(a, base, s1, const [1, 20, 40], 'first stroke');
          final f1 = _committed(s1);
          final promo1 = await a.commit(f1);
          final stored1 = promo1.coverageStored;
          promo1.dispose();
          final d1 = _into()(base, f1);
          await showDoc(d1);

          // Session for the second stroke: the cache has only the block without the first stroke.
          final s2 = _walk(92, Vec2(cx - 20, cy + 15), points: 40).copyWith(id: const NodeId('s_behind_2'));
          final b = await begin(d1);
          expect(stores, 1, reason: 'storing the first stroke should be held at the gate of the test');
          expect(b.readyToStart, isTrue, reason: 'the coverage of the last stroke is still being stored: the next stroke should be ready without waiting');
          expect(b.debugBaseBehind, 1, reason: 'the block at hand lacks the last stroke');
          await sameAsFull(b, 'before the second stroke');
          await frames(b, d1, s2, const [1, 15], 'second stroke (last one still being stored)');
          // The last stroke is stored while this one is being painted, which keeps using the block
          // at hand.
          gates[0].complete();
          await stored1;
          expect(b.debugBaseBehind, 1);
          await frames(b, d1, s2, const [28, 40], 'second stroke (last one stored)');
          expect(b.debugPendingFrames, 0);
          expect(b.debugTipBlocks, 0, reason: 'the second stroke should not prepare coverage');
          final f2 = _committed(s2);
          final promo2 = await b.commit(f2);
          final stored2 = promo2.coverageStored;
          promo2.dispose();
          final d2 = _into()(d1, f2);
          await showDoc(d2);

          // The session for the third stroke opens while the second is being stored. Once stored,
          // and before the stroke starts, it switches to the complete block.
          final c = await begin(d2);
          expect(stores, 2);
          expect(c.readyToStart, isTrue, reason: 'the coverage of the second stroke is still being stored: the third should be ready without waiting');
          expect(c.debugBaseBehind, 1);
          gates[1].complete();
          await stored2;
          expect(c.readyToStart, isTrue);
          expect(c.debugBaseBehind, 0, reason: 'once stored and before the stroke starts it should switch to the complete block');
          await sameAsFull(c, 'after both strokes are stored');
          final s3 = _walk(93, Vec2(cx - 50, cy + 5), points: 24).copyWith(id: const NodeId('s_behind_3'));
          await frames(c, d2, s3, const [1, 24], 'third stroke');
          expect(c.debugTipBlocks, 0, reason: 'the third stroke should not prepare coverage');
        } finally {
          for (final s in sessions) {
            s.cancel();
          }
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }, timeout: const Timeout(Duration(minutes: 20)));
    }
  });

  group('history restore: frames match the cold render of the prefix, the last frame matches the commit, everything hits the cache after promotion; the snapshot picture is a checkpoint held by the session', () {
    const hist = NodeId('h_s'), early = NodeId('h_e');
    const param = NodeId('l_p'), paramComp = NodeId('c_p');
    const twenty = Timeout(Duration(minutes: 20));

    tearDown(() {
      DocRenderExecutor.debugHistoryCropCell = null;
      DocRenderExecutor.debugSplitSnapshot = null;
    });

    RetouchStroke cloneOf(String id, List<Vec2> pts, Vec2 offset, {double radius = 24}) => RetouchStroke(
      stroke: strokeOf(id, pts, radius: radius, hardness: 0.7),
      toolId: 'clone',
      toolVersion: 1,
      data: OffsetToolData(offset),
    );

    RetouchStack retouch(bool both) {
      var d = EditDocument(source: sourceOf(kW, kH)).appendRetouchStroke(
        cloneOf('s_k1', const [Vec2(300, 200), Vec2(380, 240)], const Vec2(140, 40)),
        newLayerId: const NodeId('r_clone'),
      );
      if (both) {
        d = d.appendRetouchStroke(
          cloneOf('s_k2', const [Vec2(560, 380), Vec2(600, 400)], const Vec2(-90, -60), radius: 18),
        );
      }
      return d.retouch;
    }

    LocalAdjustment own(bool both) => localOf(param.value, [
      BrushComponent(
        id: paramComp,
        strokes: [
          strokeOf('s_p1', const [Vec2(60, 260), Vec2(700, 240)], radius: 50),
          if (both) strokeOf('s_p2', const [Vec2(100, 200), Vec2(140, 220)], radius: 25),
        ],
      ),
    ], const {'saturation': 60});

    final retouchBoth = retouch(true), retouchOne = retouch(false);

    /// Snapshot [kind]: a differs only in develop, b also has denoise, c lacks the second clone
    /// stroke and the second stroke of the parametric local adjustment. [nested] adds a history
    /// restore of an earlier snapshot.
    HistorySnapshot snapshot(String kind, {bool nested = false}) => HistorySnapshot(
      label: 's',
      at: DateTime.utc(2026, 3, 1),
      fromRevision: 2,
      develop: DevelopParams(exposure: -0.4, contrast: 20, denoiseLuma: kind == 'b' ? 30 : 0),
      retouch: kind == 'c' ? retouchOne : retouchBoth,
      locals: [
        own(kind != 'c'),
        if (nested)
          LocalAdjustment(
            id: const NodeId('l_n'),
            components: [
              BrushComponent(
                id: const NodeId('c_n'),
                strokes: [strokeOf('s_n', const [Vec2(100, 100), Vec2(700, 420)], radius: 130)],
              ),
            ],
            effect: const HistoryRestoreEffect(early),
          ),
      ],
    );

    /// Snapshot a whose develop also uses a LUT file.
    HistorySnapshot withLut(TestLut lut) {
      final plain = snapshot('a');
      return HistorySnapshot(
        label: plain.label,
        at: plain.at,
        fromRevision: plain.fromRevision,
        develop: plain.develop.copyWith(lutNameA: lut.name),
        retouch: plain.retouch,
        locals: plain.locals,
      );
    }

    final earlier = HistorySnapshot(
      label: 'e',
      at: DateTime.utc(2026, 1, 1),
      fromRevision: 1,
      develop: const DevelopParams(exposure: -1.5, saturation: -40),
    );

    /// Current document: develop, two clone strokes, a parametric local adjustment and the history
    /// restore [_local] (brush component [_comp] with one stroke).
    ///
    /// With [restore] false that local adjustment is missing and the snapshot is not in the
    /// document yet. [range] adds a luminance range that intersects after its brush, and [invert]
    /// inverts it.
    EditDocument doc(
      String kind, {
      bool nested = false,
      DocumentGeometry? geometry,
      double sharpen = 0,
      bool restore = true,
      bool range = false,
      bool invert = false,
    }) => EditDocument(
      source: sourceOf(kW, kH),
      develop: DevelopParams(exposure: 0.3, sharpenAmount: sharpen, sharpenRadius: 1.2),
      geometry: geometry ?? const DocumentGeometry(),
      retouch: retouchBoth,
      locals: [
        own(true),
        if (restore)
          LocalAdjustment(
            id: _local,
            components: [
              BrushComponent(
                id: _comp,
                strokes: [strokeOf('s_h1', [Vec2(cx - 150, cy - 60), Vec2(cx - 60, cy + 10)], radius: 40)],
              ),
              if (range)
                const LuminanceRangeComponent(
                  id: NodeId('c_lum'),
                  op: MaskOp.intersect,
                  curve: LumCustomCurve(lo: 0.52, hi: 0.57, feather: 0.05),
                ),
            ],
            invert: invert,
            effect: const HistoryRestoreEffect(hist),
          ),
      ],
      snapshots: restore ? {hist: snapshot(kind, nested: nested), if (nested) early: earlier} : const {},
    );

    /// Mask of the history restore of [d] for the whole layer, one byte per pixel.
    Future<Uint8List> maskOf(EditDocument d, int lod) async {
      final bounds = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod).bounds;
      final px = (await cold(d, lod, [bounds], mask: _local))[bounds]!;
      return Uint8List.fromList([for (var i = 0; i < px.length; i += 4) px[i]]);
    }

    /// Precondition: where the brush covers fully, the luminance range gives masks of 0, in between
    /// and 1.
    Future<void> expectRanged(EditDocument d, int lod) async {
      final mask = await maskOf(d, lod);
      final brush = await maskOf(
        d.updateLocal(_local, (l) => l.copyWith(components: [...l.components.whereType<BrushComponent>()])),
        lod,
      );
      var zero = 0, mid = 0, one = 0;
      for (var i = 0; i < mask.length; i++) {
        if (brush[i] != 255) continue;
        mask[i] == 0 ? zero++ : (mask[i] == 255 ? one++ : mid++);
      }
      expect([zero, mid, one], everyElement(greaterThan(50)), reason: 'numbers of mask pixels that are 0 / in between / 1');
    }

    /// Checks that every frame after the first one, when the checkpoints are ready, creates no
    /// child execution and computes nothing in the subgraph.
    ({void Function(DocRenderExecutor) executor, Future<void> Function(int, LiveSession) onFrame}) noSubGraph() {
      late DocRenderExecutor ex;
      var runs = 0, rects = 0;
      return (
        executor: (e) => ex = e,
        onFrame: (frame, s) async {
          if (frame > 1) {
            expect(ex.debugSnapshotRuns, runs, reason: 'frame $frame created a child execution');
            expect(ex.debugSnapshotRects, rects, reason: 'frame $frame computed the snapshot picture');
          }
          runs = ex.debugSnapshotRuns;
          rects = ex.debugSnapshotRects;
        },
      );
    }

    test('snapshot that differs only in develop, tiles, L0: painting in the mask of the history restore', () async {
      final hook = noSubGraph();
      final r = await scenario(
        'only develop',
        base: doc('a'),
        stroke: _walk(3, Vec2(cx + 40, cy - 30)),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
      expect(r.frames, greaterThan(10));
    }, timeout: twenty);

    test('snapshot with denoise, base only, L1: erase', () async {
      final hook = noSubGraph();
      await scenario(
        'with denoise',
        base: doc('b'),
        stroke: _walk(5, Vec2(cx - 120, cy - 40), mode: StrokeMode.erase, radius: 18),
        lod: 1,
        whole: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('snapshot without one clone stroke and one brush stroke, straighten + sharpen, tiles, L0', () async {
      final hook = noSubGraph();
      await scenario(
        'two strokes less',
        base: doc('c', geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 2)), sharpen: 60),
        stroke: _walk(8, Vec2(cx + 150, cy + 80), radius: 16),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('snapshot with a nested history restore, tiles, L1', () async {
      final hook = noSubGraph();
      await scenario(
        'nested',
        base: doc('a', nested: true),
        stroke: _walk(9, Vec2(cx - 40, cy + 70)),
        lod: 1,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    for (final prepared in [false, true]) {
      test('the stroke creates the history restore and adds the snapshot to the document: ${prepared ? 'underlay prepared before the stroke' : 'the first frame draws everything'}, later frames as usual', () async {
        final snap = snapshot('c');
        final hook = noSubGraph();
        var full = 0;
        await scenario(
          'new',
          base: doc('c', restore: false),
          stroke: _walk(12, Vec2(cx - 60, cy - 10)),
          lod: 0,
          expectRebase: true,
          executor: hook.executor,
          onFrame: hook.onFrame,
          apply: (d, s) {
            final next = d.snapshots.containsKey(hist) ? d : d.withSnapshot(hist, snap);
            if (next.localById(_local) != null) return _into()(next, s);
            return next.addLocal(
              LocalAdjustment(
                id: _local,
                components: [BrushComponent(id: _comp, strokes: [s])],
                effect: const HistoryRestoreEffect(hist),
              ),
            );
          },
          beforeFrames: (s) async {
            if (!prepared) return;
            await s.prepareAhead();
            await s.prepareUnderlays();
            expect(s.lacksUnderlays, isFalse);
            full = s.debugFullTargets;
          },
          afterFrames: (s) async {
            expect(s.debugFullTargets, prepared ? full : greaterThan(0));
            expect(s.debugPatches, greaterThan(10), reason: 'patches after the first frame');
          },
        );
      }, timeout: twenty);
    }

    for (final whole in [false, true]) {
      test('parametric brush in a document with a history restore (${whole ? 'base only, snapshot picture in cells' : 'tiles'})', () async {
        if (whole) {
          DocRenderExecutor.debugHistoryCropCell = 64;
          DocRenderExecutor.debugSplitSnapshot = true;
        }
        final hook = noSubGraph();
        await scenario(
          'parametric brush',
          base: doc('c', sharpen: whole ? 0 : 40),
          stroke: _walk(14, Vec2(cx - 130, cy - 50), radius: 20),
          lod: whole ? 1 : 0,
          whole: whole,
          apply: _into(param, paramComp),
          executor: hook.executor,
          onFrame: hook.onFrame,
        );
      }, timeout: twenty);
    }

    test('clone in a document with a history restore', () async {
      final hook = noSubGraph();
      await scenario(
        'clone',
        base: doc('a'),
        stroke: _walk(15, Vec2(cx - 140, cy - 30), radius: 14, points: 60),
        lod: 0,
        apply: _clone(const Vec2(90, -40)),
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('heal in a document with a history restore', () async {
      final hook = noSubGraph();
      await scenario(
        'heal',
        base: doc('a'),
        stroke: _walk(36, Vec2(cx - 140, cy - 30), radius: 14, points: 60),
        lod: 0,
        apply: _heal(const Vec2(90, -40)),
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('history brush in a document with a history restore, both using the same snapshot', () async {
      // The snapshot lacks the second clone stroke, so the history brush has something to restore
      // there, and the mask of the history restore covers it too.
      final base = _into()(
        doc('c'),
        strokeOf('s_h2', const [Vec2(540, 360), Vec2(620, 410)], radius: 30, hardness: 0.5),
      );
      final put = _history(hist, null);
      final stroke = _walk(37, const Vec2(560, 380), radius: 14, points: 60);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      expect(
        listEquals(
          (await cold(base, 0, [layer.bounds]))[layer.bounds],
          (await cold(put(base, stroke), 0, [layer.bounds]))[layer.bounds],
        ),
        isFalse,
        reason: 'the stroke should be visible',
      );
      final hook = noSubGraph();
      await scenario(
        'history brush',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('mask of a brush intersected with a luminance range: painting in the parametric brush before it, tiles, L0', () async {
      final base = doc('a', range: true);
      final stroke = _walk(31, Vec2(cx - 130, cy - 50), radius: 20);
      await expectRanged(_into(param, paramComp)(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        'luminance range, parametric brush',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: _into(param, paramComp),
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('mask of a brush intersected with a luminance range: cloning changes the mask every frame, base only, L1', () async {
      DocRenderExecutor.debugHistoryCropCell = 64;
      DocRenderExecutor.debugSplitSnapshot = true;
      final base = doc('c', range: true);
      final put = _clone(const Vec2(170, 90));
      final stroke = _walk(32, Vec2(cx - 140, cy - 40), radius: 18, points: 60);
      final after = put(base, stroke);
      await expectRanged(after, 1);
      final before = await maskOf(base, 1), then = await maskOf(after, 1);
      expect([for (var i = 0; i < then.length; i++) if (then[i] != before[i]) i].length, greaterThan(100),
          reason: 'the stroke should change the mask');
      final hook = noSubGraph();
      await scenario(
        'luminance range, clone',
        base: base,
        stroke: stroke,
        lod: 1,
        whole: true,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('mask of a brush intersected with a luminance range: painting in it, tiles, L0', () async {
      final base = doc('b', range: true);
      final stroke = _walk(33, Vec2(cx + 40, cy - 30), radius: 18);
      await expectRanged(_into()(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        'luminance range, painting in it',
        base: base,
        stroke: stroke,
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('mask folded in groups (brush that subtracts, a fourth coverage, luminance range in the first group): painting in it, tiles, L0', () async {
      BrushComponent more(String id, List<Vec2> pts, {MaskOp op = MaskOp.add, double opacity = 1}) =>
          BrushComponent(id: NodeId(id), op: op, opacity: opacity, strokes: [strokeOf('s_$id', pts, radius: 30)]);
      final base = doc('c', range: true).updateLocal(
        _local,
        (l) => l.copyWith(
          components: [
            ...l.components,
            more('c_m1', [Vec2(cx + 20, cy - 40), Vec2(cx + 160, cy + 40)]),
            more('c_m2', [Vec2(cx - 120, cy - 40), Vec2(cx + 80, cy - 20)], op: MaskOp.subtract, opacity: 0.7),
            more('c_m3', [Vec2(cx + 60, cy + 60), Vec2(cx + 200, cy + 90)]),
          ],
        ),
      );
      expect(maskFoldGroups(base.localById(_local)!.components), hasLength(2));
      await expectRanged(base, 0);
      final hook = noSubGraph();
      await scenario(
        'folded in groups',
        base: base,
        stroke: _walk(38, Vec2(cx + 10, cy - 40), radius: 24),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('the viewport changes while painting: the new session takes the snapshot picture from the cache and continues, every part matches the cold render', () async {
      final base = doc('c');
      final put = _into();
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final stroke = _walk(39, Vec2(cx - 60, cy - 20), radius: 18);
      LiveSession? session;
      _Screen? screen;
      Future<void> segment(int lod, bool Function(TileId t) pick, int from, int to) async {
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final ids = [for (final t in layer.tiles) if (pick(t)) t];
        final tiles = await tilesOf(ex, base, lod, ids);
        final shown = screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
        final s = session = await ex.beginLive(req(base, lod), apply: put, targets: [
          for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        for (var have = from; have <= to; have += 3) {
          shown.show(await s.update(_prefix(stroke, have)));
        }
        expectSame(await shown.pixels(), await cold(put(base, _prefix(stroke, to)), lod, shown.targets.keys), 'up to point $to');
      }

      try {
        await segment(0, (t) => t.ix <= 3, 3, 30);
        session!.cancel();
        screen!.dispose();
        await segment(1, (_) => true, 33, 60);
        session!.cancel();
        screen!.dispose();
        // Back to a level shown before: all snapshot pictures are cached.
        final rects = ex.debugSnapshotRects;
        await segment(0, (t) => t.ix <= 3, 63, 90);
        expect(ex.debugSnapshotRects, rects);
        final promo = await session!.commit(_committed(stroke));
        await promo.coverageStored;
        expect(promo.finals, isNotEmpty);
        promo.dispose();
      } finally {
        session?.cancel();
        screen?.dispose();
        cache.clear();
      }
    }, timeout: twenty);

    /// Precondition: once inverted, more than half of the picture is in the mask, and it is 0 where
    /// the brush covers fully.
    Future<void> expectInverted(EditDocument d, int lod) async {
      final mask = await maskOf(d, lod);
      expect(mask.where((v) => v == 255).length, greaterThan(mask.length ~/ 2));
      expect(mask.where((v) => v == 0).length, greaterThan(100));
    }

    test('inverted: clone, tiles without the brush read the snapshot picture too, tiles, L0', () async {
      // Cells smaller than a tile, so that the bounds are found by cells.
      DocRenderExecutor.debugHistoryCropCell = 32;
      final base = doc('a', invert: true);
      final put = _clone(const Vec2(90, -40));
      final stroke = _walk(34, Vec2(cx - 140, cy - 30), radius: 14, points: 60);
      await expectInverted(put(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        'inverted, clone',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('inverted: painting in it, base only, L1', () async {
      final base = doc('c', invert: true);
      final stroke = _walk(35, Vec2(cx + 40, cy + 20), radius: 20);
      await expectInverted(_into()(base, stroke), 1);
      final hook = noSubGraph();
      await scenario(
        'inverted, painting in it',
        base: base,
        stroke: stroke,
        lod: 1,
        whole: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('the session is not ready without the snapshot picture; once prepared it stays in the cache and another session takes it from there', () async {
      final base = doc('c');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final tiles = await tilesOf(ex, base, 0, layer.tiles);
      final targets = [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ];
      final running = DocRenderExecutor.debugLiveRuns;
      final session = await ex.beginLive(req(base, 0), apply: _into(), targets: targets);
      LiveSession? again;
      try {
        // The snapshot picture was never computed on tiles that the existing stroke does not touch.
        expect(session.debugUnpinnedTargets, inExclusiveRange(0, targets.length));
        expect(session.readyToStart, isFalse);
        expect(session.needsPrepare, isTrue);
        final rects = ex.debugSnapshotRects;
        await session.prepareAhead();
        expect(ex.debugSnapshotRects, greaterThan(rects));
        expect(session.debugUnpinnedTargets, 0);
        expect(session.needsPrepare, isFalse);
        final held = [for (final k in session.checkpointKeys) if (k.$1 == CacheKind.snapshot) k];
        expect(held.where((k) => cache.contains(k.$1, k.$2)).length, greaterThanOrEqualTo(targets.length));
        expect(session.debugRunLeftovers, 0);
        expect(DocRenderExecutor.debugLiveRuns, running, reason: 'a session that is ready and waits for a stroke, with its child execution, does not count as a running render');

        final runs = ex.debugSnapshotRuns, before = ex.debugSnapshotRects;
        final stroke = _walk(21, Vec2(cx + 150, cy + 90));
        final screen = _Screen({for (final t in targets) t.rect: t.image!.clone()});
        try {
          for (var have = 3; have <= stroke.points.length; have += 3) {
            screen.show(await session.update(_prefix(stroke, have)));
          }
          expect(session.realShown, isTrue);
          expectSame(
            await screen.pixels(),
            await cold(_into()(base, stroke), 0, screen.targets.keys),
            'a stroke painted after preparation',
          );
        } finally {
          screen.dispose();
        }
        expect(ex.debugSnapshotRuns, runs);
        expect(ex.debugSnapshotRects, before);
        session.cancel();

        again = await ex.beginLive(req(base, 0), apply: _into(), targets: [for (final t in targets) LiveTarget(t.rect)]);
        expect(again.debugUnpinnedTargets, 0, reason: 'another session only reads the cache');
        expect(ex.debugSnapshotRects, before);
      } finally {
        session.cancel();
        again?.cancel();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
      expect(DocRenderExecutor.debugLiveSessions, 0);
      expect(DocRenderExecutor.debugLiveRuns, running);
    }, timeout: twenty);

    test('prepareAhead is called while the commit prepares checkpoints for the missing frame: it waits for the same preparation, and everything is computed once', () async {
      final base = doc('c');
      final stroke = _walk(40, Vec2(cx - 60, cy - 10), points: 40);
      final committed = _committed(stroke);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final want = await cold(_into()(base, committed), 0, [for (final id in layer.tiles) layer.rectOf(id)]);

      /// Releases before any checkpoint is prepared. With [again], calls prepareAhead once more
      /// when that preparation reaches its first checkpoint.
      Future<({Map<DocNodeKind, int> runs, int rects, int strokes, bool? preparing})> release({required bool again}) async {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final tiles = await tilesOf(ex, base, 0, layer.tiles);
        cache.clear();
        final live = LiveImages(traces: true);
        bool? preparing;
        Future<void>? second;
        try {
          final session = await ex.beginLive(req(base, 0), apply: _into(), targets: [
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          expect(session.debugUnpinnedTargets, layer.tiles.length, reason: 'precondition: no checkpoint is prepared yet');
          final runs = Map.of(ex.debugNodeRuns), rects = ex.debugSnapshotRects, strokes = ex.debugStrokesDrawn;
          if (again) {
            DocRenderExecutor.debugStepDelay = () async {
              if (second != null) return;
              preparing = session.preparing;
              // Do not await it here: it waits for the preparation that is stopped at this
              // checkpoint.
              second = session.prepareAhead();
            };
          }
          final promo = await session.commit(committed);
          DocRenderExecutor.debugStepDelay = null;
          await second;
          await promo.coverageStored;
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: 'promoted ${e.key} matches the cold render');
          }
          expect(promo.finals, isNotEmpty);
          promo.dispose();
          cache.clear();
          await live.settle();
          expect(live.count, 0, reason: live.describe());
          return (
            runs: {for (final e in ex.debugNodeRuns.entries) e.key: e.value - (runs[e.key] ?? 0)},
            rects: ex.debugSnapshotRects - rects,
            strokes: ex.debugStrokesDrawn - strokes,
            preparing: preparing,
          );
        } finally {
          DocRenderExecutor.debugStepDelay = null;
          live.stop();
          for (final t in tiles.values) {
            t.image.dispose();
          }
          cache.clear();
        }
      }

      final once = await release(again: false);
      expect(once.rects, greaterThan(0));
      final twice = await release(again: true);
      expect(twice.preparing, isTrue, reason: 'preparing for the missing frame should count as preparing');
      expect(twice.runs, once.runs);
      expect(twice.rects, once.rects);
      expect(twice.strokes, once.strokes);
      expect(DocRenderExecutor.debugLiveSessions, 0);
    }, timeout: twenty);

    test('preparing for the missing frame fails: commit throws the error, and prepareAhead waiting for the same preparation does not', () async {
      final base = doc('a');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final live = LiveImages(traces: true);
      Future<void>? second;
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      try {
        final session = await ex.beginLive(req(base, 0), apply: _into(), targets: [
          for (final id in layer.tiles) LiveTarget(layer.rectOf(id)),
        ]);
        expect(session.needsPrepare, isTrue);
        DocRenderExecutor.debugStepDelay = () async {
          if (second != null) return;
          second = session.prepareAhead();
          throw StateError('failed to prepare');
        };
        await expectLater(session.commit(_walk(41, Vec2(cx, cy), points: 10)), throwsStateError);
        DocRenderExecutor.debugStepDelay = null;
        expect(second, isNotNull);
        await second;
        expect(session.preparing, isFalse);
        expect(session.prepareFailed, isFalse);
        expect(DocRenderExecutor.debugLiveSessions, 0);
        cache.clear();
        await live.settle();
        expect(live.count, 0, reason: live.describe());
      } finally {
        live.stop();
        cache.clear();
      }
    }, timeout: twenty);

    test('the memo by rectangle in the keyer does not grow with the number of frames', () async {
      final base = doc('c', nested: true, sharpen: 40);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final tiles = await tilesOf(ex, base, 0, layer.tiles);
      final session = await ex.beginLive(
        req(base, 0),
        apply: _into(),
        targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)],
      );
      try {
        final stroke = _walk(23, Vec2(cx - 100, cy + 40), points: 160);
        final sizes = <int>[];
        var frames = 0;
        for (var have = 2; have <= stroke.points.length; have += 2) {
          (await session.update(_prefix(stroke, have)))?.dispose();
          frames++;
          if (frames == 10 || frames == 40 || frames == 80) sizes.add(session.debugKeyerRectMemo);
        }
        expect(frames, 80);
        expect(session.debugPatches, greaterThan(40));
        expect(sizes[1], sizes[0], reason: 'after frames 10 and 40');
        expect(sizes[2], sizes[0], reason: 'after frames 10 and 80');
      } finally {
        session.cancel();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: twenty);

    /// Feeds [stroke] in 80 frames to a session with only the base. Returns the number of
    /// rectangles in the memo after frames 10, 40 and 80, and the passes of each frame.
    Future<({List<int> memo, List<int> passes})> eightyFrames(
      EditDocument base,
      LiveStrokeApply apply,
      Stroke stroke,
    ) async {
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final shown = await ex.render(req(base, 0));
      final session = await ex.beginLive(
        req(base, 0),
        apply: apply,
        targets: [LiveTarget(layer.bounds, image: shown.image)],
      );
      final memo = <int>[], passes = <int>[];
      try {
        await session.prepareAhead();
        for (var frame = 1; frame <= 80; frame++) {
          final before = debugPassCount;
          (await session.update(_prefix(stroke, 2 * frame)))?.dispose();
          passes.add(debugPassCount - before);
          if (frame == 10 || frame == 40 || frame == 80) memo.add(session.debugKeyerRectMemo);
        }
        expect(session.debugPatches, greaterThan(40));
      } finally {
        session.cancel();
        shown.dispose();
        cache.clear();
      }
      return (memo: memo, passes: passes);
    }

    for (final (name, apply) in [('parametric brush', _into(param, paramComp)), ('clone', _clone(const Vec2(150, 90)))]) {
      test('large brush$name, patches wider than two cells: the memo does not grow with the number of frames, and another history restore adds only the pass that cuts the snapshot', () async {
        DocRenderExecutor.debugHistoryCropCell = 64;
        final base = doc('c');
        final other = base.updateLocal(_local, (l) => localOf(l.id.value, l.components, const {'saturation': 40}));
        // Back and forth on the mask of the history restore all the time.
        final stroke = _walk(
          31,
          Vec2(cx - 110, cy - 30),
          points: 160,
          radius: 70,
          within: ui.Rect.fromLTRB(cx - 170, cy - 80, cx - 40, cy + 30),
        );
        final h = await eightyFrames(base, apply, stroke);
        expect(h.memo, everyElement(h.memo.first), reason: 'after frames 10, 40 and 80');
        final q = await eightyFrames(other, apply, stroke);
        expect(q.memo, everyElement(q.memo.first));
        expect([for (var i = 1; i < 80; i++) h.passes[i] - q.passes[i]], everyElement(1));
      }, timeout: twenty);
    }

    test('develop of the snapshot uses a LUT file, the current document does not: the promoted keys match', () async {
      final lut = await TestLut.create();
      final hook = noSubGraph();
      await scenario(
        'snapshot with a LUT',
        base: doc('a').withSnapshot(hist, withLut(lut)),
        stroke: _walk(17, Vec2(cx + 40, cy - 30)),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
      expect(lut.loaded, isTrue, reason: 'the LUT is not loaded');
    }, timeout: twenty);

    test('the LUT file of the snapshot changes after the session opens and before the snapshot picture is computed: the stroke is not promoted, and later renders match the cold render', () async {
      final lut = await TestLut.create();
      final base = doc('a').withSnapshot(hist, withLut(lut));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final rects = [for (final id in layer.tiles) layer.rectOf(id)];
      final stroke = _walk(42, Vec2(cx + 40, cy - 30), points: 40);
      for (final change in [false, true]) {
        final tiles = await tilesOf(ex, base, 0, layer.tiles);
        cache.clear();
        final session = await ex.beginLive(req(base, 0), apply: _into(), targets: [
          for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        try {
          expect(lut.loaded, isTrue);
          final computed = ex.debugSnapshotRects;
          if (change) lut.replace((0.3, 1.0, 0.5));
          for (var have = 5; have <= stroke.points.length; have += 5) {
            (await session.update(_prefix(stroke, have)))?.dispose();
          }
          expect(ex.debugSnapshotRects, greaterThan(computed), reason: 'precondition: the snapshot picture is computed while the session is open');
          final fin = _committed(stroke);
          final committed = _into()(base, fin);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          expect(promo.promoted, !change);
          expect(promo.finals.isEmpty, change);
          promo.dispose();
          final after = await tilesOf(ex, committed, 0, layer.tiles);
          final got = <TileRect, Uint8List>{};
          for (final id in layer.tiles) {
            got[layer.rectOf(id)] = await _pixels(after[id]!.image);
            after[id]!.image.dispose();
          }
          expectSame(got, await cold(committed, 0, rects), change ? 'content changed' : 'not changed');
        } finally {
          session.cancel();
          for (final t in tiles.values) {
            t.image.dispose();
          }
          cache.clear();
        }
      }
      expect(DocRenderExecutor.debugLiveSessions, 0);
    }, timeout: twenty);
  });

  test('the sample documents include PerspectiveParams (the geometry used is not the identity)', () {
    expect(docs['perspective']!.geometry.perspective, isNot(PerspectiveParams.identity));
    expect(docs['crop']!.chain.resamples, isTrue);
    expect(docs['lens']!.chain.resamples, isTrue);
  });
}
