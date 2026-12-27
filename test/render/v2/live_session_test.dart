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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/mask_fold.dart' show maskFoldGroups;
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/render/raster/stroke_fold.dart';
import 'package:e4pix/retouch/retouch_runtime.dart' show healHaloForRadius;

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
    expect(got.keys.toSet(), want.keys.toSet(), reason: '$where：目标不全');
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
      fail('$where：$rect 有 $n 个字节与冷渲染不同（最大差 $worst 级；第一处在 '
          '(${rect.left + px % rect.width}, ${rect.top + px ~/ rect.width})）');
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
    expect(session.affects, isTrue, reason: '$name：这一笔应当影响画面');
    expect(session.rebases, expectRebase, reason: '$name：渲染图的结构${expectRebase ? '应当' : '不应当'}变');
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
            '$name，第 $frame 帧（$have / $n 个点）',
          );
        }
      }
      // No new points: another update changes nothing.
      expect(await session.update(_prefix(stroke, n)), isNull, reason: '$name：没有新的点时不该有新的补丁');
      await afterFrames?.call(session);
      // The last frame before commit matches a cold render after it.
      final fin = _committed(stroke);
      final committed = put(base, fin);
      final want = await cold(committed, lod, rects);
      expectSame(await screen.pixels(), want, '$name，最后一帧');

      // Promotion.
      final canonStoredBefore = LiveSession.debugCanonStored;
      final levelReads = ex.debugRefLevelReads;
      final promo = await session.commit(fin);
      await promo.coverageStored;
      expect(DocRenderExecutor.debugLiveSessions, 0);
      // Returned images: the committed pixels of targets whose key changed.
      for (final e in promo.finals.entries) {
        expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '$name：晋升的 ${e.key} ≠ 冷渲染');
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
          if (f != null) expect(tiles[id]!.key, f.key, reason: '$name：晋升的键 ≠ 提交后的文档的键（$rect）');
          tiles[id]!.image.dispose();
        }
      }
      if (!dropCoverage) {
        expect(ex.debugNodeRuns, runsBefore, reason: '$name：晋升之后渲染提交后的文档，不该再执行任何节点');
        expect(ex.debugStrokesDrawn, strokesBefore, reason: '$name：晋升之后不该再画笔画');
      }
      expectSame(after, want, '$name，晋升之后带缓存渲染');
      // Color gate: at release and in later renders, the layer with the reference colors and the
      // reference color of each point come from the session.
      expect(ex.debugRefLevelReads, levelReads, reason: '$name：松手之后不该再读回参照色取的那一层');
      expect(ex.debugRefPoints - refPoints, lessThanOrEqualTo(n), reason: '$name：这一笔的每个点只该取一次参照色');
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
        expectSame(got, await cold(tweaked, lod, rects), '$name，晋升之后改调色');
      }
      if (retouch && canonPromoted) {
        expect(LiveSession.debugCanonStored, canonStoredBefore + 1, reason: '$name：规范空间那一侧没有存回去');
        // Session for the next stroke: all checkpoints, of the targets and in canonical space, come
        // from the cache without preparation.
        final again = await ex.beginLive(req(committed, lod), apply: put, targets: [
          for (final t in liveTargets) LiveTarget(t.rect),
        ]);
        expect(again.debugCanonPinned, isTrue, reason: '$name：下一笔的规范空间检查点应当直接在缓存里');
        expect(again.readyToStart, isTrue, reason: '$name：下一笔应当不用备');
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
        expect(delta(DocNodeKind.retouchSegment), 0, reason: '$name：改调色不该重跑修饰段');
        expect(ex.debugPatchesComputed, patches, reason: '$name：改调色不该重算修饰的补丁');
        expect(ex.debugStrokesDrawn, drawn, reason: '$name：改调色不该重画笔画');
        expectSame(got, await cold(tweaked, lod, rects), '$name，晋升之后改调色');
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
        expect(delta(DocNodeKind.geometryWarp), 0, reason: '$name：改数量不该重新 warp');
        expect(delta(DocNodeKind.coverageWarp), 0, reason: '$name：这个组件在输出空间的覆盖率应当已经晋升');
        expect(ex.debugStrokesDrawn, drawn, reason: '$name：改数量不该重画笔画');
        expectSame(got, await cold(tweaked, lod, rects), '$name，晋升之后改数量');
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
      expectSame(undone, await cold(base, lod, rects), '$name，提交后撤销');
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

  group('①②③⑤ 一笔分帧画完：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中', () {
    test('没有几何，L0，tile：画', () async {
      final r = await scenario(
        '没有几何 L0',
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
          expect(s.debugSettles, greaterThan(0), reason: '这一笔够长，中途应当定过底图');
        },
      );
      expect(r.frames, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('同一个局部调整里另一个组件带边缘感知（几何要重采样，L0 / L1）：画进不带的那个照常开会话', () async {
      DocGraphBuilder.debugEdgeRefine = true;
      addTearDown(() => DocGraphBuilder.debugEdgeRefine = false);
      for (final lod in [0, 1]) {
        await scenario(
          '旁边的组件带边缘感知 L$lod',
          base: docs['refine']!,
          stroke: _walk(21 + lod, Vec2(cx + 30, cy + 40), radius: 18),
          lod: lod,
          apply: _into(const NodeId('l_refine'), const NodeId('c_plain')),
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('画进带颜色门的组件（几何要重采样，L0 / L1）', () async {
      for (final lod in [0, 1]) {
        await scenario(
          '画进带颜色门的组件 L$lod',
          base: docs['refine']!,
          stroke: _walk(131 + lod, Vec2(cx - 60, cy - 40), radius: 18),
          lod: lod,
          apply: _into(const NodeId('l_refine'), const NodeId('c_refine')),
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L1，tile：擦、不透明度 0.6、软边', () async {
      await scenario(
        '擦 L1',
        base: docs['locals']!,
        stroke: _walk(2, Vec2(cx - 150, cy - 50), radius: 26, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L2，只有基层（整层一张）：压力控制大小', () async {
      await scenario(
        '基层 L2',
        base: docs['locals']!,
        stroke: _walk(3, Vec2(cx - 100, cy), radius: 30, pressure: const PressureMapping(size: true, minSize: 0.2)),
        lod: 2,
        whole: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('旋转 90° + 拉直 3° + 裁剪，L0，tile：流量 0.5、压力控制流量', () async {
      await scenario(
        '拉直 L0',
        base: withLocals('crop'),
        stroke: _walk(4, Vec2(cx - 60, cy - 40), radius: 16, hardness: 0.4, flow: 0.5, pressure: const PressureMapping(flow: true)),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('透视，L0，tile：压力控制大小和流量', () async {
      await scenario(
        '透视 L0',
        base: withLocals('perspective'),
        stroke: _walk(
          5, Vec2(cx - 140, cy - 60), //
          radius: 18, flow: 0.7, pressure: const PressureMapping(size: true, flow: true, minSize: 0.3),
        ),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L0，tile：笔的一笔（gamma 曲线、大小和流量的下限，压力 0.2 → 0.8 → 0.2）', () async {
      await scenario(
        '笔 L0',
        base: docs['locals']!,
        stroke: _pressed(_walk(8, Vec2(cx - 120, cy - 30), radius: 16, hardness: 0.6)),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L1，tile：笔的一笔，小画笔（最轻处在这一层上是细线）', () async {
      await scenario(
        '笔 细 L1',
        base: docs['locals']!,
        stroke: _pressed(_walk(9, Vec2(cx - 80, cy + 20), radius: 3, hardness: 0.2), minSize: 0.05),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('镜头校正，L1，tile：硬边', () async {
      await scenario(
        '镜头 L1',
        base: withLocals('lens'),
        stroke: _walk(6, Vec2(cx + 60, cy - 80), radius: 20, hardness: 1),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('全都有（修饰层、相减的画笔、相交的明亮度范围、锐化、镜头 + 透视 + 旋转 + 裁剪），L0，tile', () async {
      await scenario(
        '全都有 L0',
        base: rich(),
        stroke: _walk(7, Vec2(cx - 40, cy - 20), radius: 14, hardness: 0.5, opacity: 0.8),
        lod: 0,
        checkEvery: 13,
      );
    }, timeout: const Timeout(Duration(minutes: 30)));

    test('全都有，L1，只有基层', () async {
      await scenario(
        '全都有 基层 L1',
        base: rich(),
        stroke: _walk(8, Vec2(cx + 20, cy + 10), radius: 24, hardness: 0.3),
        lod: 1,
        whole: true,
        checkEvery: 13,
      );
    }, timeout: const Timeout(Duration(minutes: 30)));

    test('锐化半径 3（halo 大）、硬边的一笔，L0，tile：补丁要带上锐化带出去的那一圈', () async {
      final d = docs['locals']!;
      await scenario(
        '锐化 L0',
        base: d.copyWith(develop: d.develop.copyWith(sharpenAmount: 100, sharpenRadius: 3)),
        stroke: _walk(24, Vec2(cx - 60, cy - 10), radius: 10, hardness: 1),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    // The smallest brush is 0.1% of the output width, divided by the zoom: about 0.75 C pixels of
    // radius in a 6000 px wide photo at the largest zoom, a fraction of a pixel on coarse levels,
    // and less with pressure on size. The redrawn range, the bounds of the stroke and the coverage
    // region must still be right.
    test('最小的画笔（半径 0.75 个 C 像素），L0，tile', () async {
      final r = await scenario(
        '最小的画笔 L0',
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

    test('最小的画笔，L2，只有基层（层上 0.19 个像素）', () async {
      await scenario(
        '最小的画笔 基层 L2',
        base: docs['locals']!,
        stroke: _walk(32, Vec2(cx - 80, cy + 30), radius: 0.75, hardness: 0.7),
        lod: 2,
        whole: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('比最小还小（半径 0.3 个 C 像素、压力控制大小到 0.2 倍、擦），透视，L1，tile', () async {
      await scenario(
        '很细的擦 透视 L1',
        base: withLocals('perspective'),
        stroke: _walk(
          33, Vec2(cx - 130, cy - 50), //
          radius: 0.3, hardness: 1, mode: StrokeMode.erase, pressure: const PressureMapping(size: true, minSize: 0.2),
        ),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('每 2 块补丁就把底图定一次，结果不变', () async {
      LiveSession.debugSettleAfter = 2;
      await scenario(
        '每 2 块并一次',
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
    for (final (name, lod, doc) in [('locals L0', 0, 'locals'), ('全都有 L1', 1, 'rich')]) {
      test('只有基层、按格子定（$name）：一笔定了不止两次，松手时整张另存一次，结果不变', () async {
        LiveSession.debugSettleAfter = 4;
        LiveSession.debugCellEdge = 96;
        final r = await scenario(
          '按格子定 $name',
          base: doc == 'rich' ? rich() : docs[doc]!,
          stroke: _walk(41 + lod, Vec2(cx - 140, cy - 20), points: 110, radius: 16),
          lod: lod,
          whole: true,
          checkEvery: 7,
          afterFrames: (s) async {
            expect(s.debugSettles, greaterThanOrEqualTo(2), reason: '这一笔应当定过至少两次');
            expect(s.debugCellSettles, greaterThan(1), reason: '应当是按格子定的');
            expect(s.debugWholeDetaches, 0, reason: '松手之前不该整张另存');
          },
        );
        expect(r.session.debugWholeDetaches, 1, reason: '松手时整张另存一次');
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
      if (c != null) expect(c.differing, 0, reason: '第 $frame 帧：笔尖周围的那一块 ${c.valid} 与整幅的那一份不同');
    }

    Future<void> leftBlocks(LiveSession s) async {
      expect(s.debugTipBlocks, greaterThanOrEqualTo(2), reason: '这一笔应当走出过第一块、备过下一块');
      expect(s.debugUsedCoverage.length, greaterThanOrEqualTo(2));
      // Once the session holds (and has cached) the prepared blocks and the canonical regions and
      // coverage used for the checkpoints, the execution that lives until the end of the session
      // keeps no copy of them, as those would not count toward the cache budget.
      expect(s.debugRunLeftovers, 0, reason: '会话的执行状态里还留着备料用过的图');
    }

    for (final (name, lod, whole) in [('tile L0', 0, false), ('基层 L1', 1, true), ('全都有 tile L1', 1, false)]) {
      test('落笔前缓存里没有已提交的覆盖率（$name）：在笔尖周围备一块，走出去再备下一块，每块 ≡ 整幅的，每帧 ≡ 冷渲染', () async {
        LiveSession.debugTipMargin = 8;
        await scenario(
          '笔尖周围的块 $name',
          base: whole || name.startsWith('全都有') ? rich() : docs['locals']!,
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

    test('晋升不等整幅：松手时只在用过的块上补画这一笔；下一笔落在附近时直接用存回去的块，不再备', () async {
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
            expect(session.debugTipBlocks, greaterThan(0), reason: '第一笔：缓存里没有，应当在笔尖周围备过');
          } else {
            expect(session.debugTipBlocks, 0, reason: '第二笔：上一笔存回去的块应当直接命中');
            expect(session.debugCoverageHits, greaterThan(0));
          }
          final regions = ex.debugCoverageRegionsDrawn, strokes = ex.debugStrokesDrawn;
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final dr = ex.debugCoverageRegionsDrawn - regions, ds = ex.debugStrokesDrawn - strokes;
          // Each block adds only this stroke. Drawing the full coverage would draw all strokes of
          // the component in a block.
          expect(ds, dr, reason: '第 $k 笔：存回去时每块只该补画这一笔');
          expect(dr, lessThanOrEqualTo(session.debugUsedCoverage.length));
          promo.dispose();
          doc = _into()(doc, fin);
          for (final t in tiles.values) {
            t.image.dispose();
          }
          tiles = await tilesOf(ex, doc, 0, ids);
        }
        final got = {for (final id in ids) layer.rectOf(id): await _pixels(tiles[id]!.image)};
        expectSame(got, await cold(doc, 0, got.keys), '两笔之后');
      } finally {
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('笔画伸到目标之外（目标只是一部分 tile）：目标上的画面照样 ≡ 冷渲染', () async {
      await scenario(
        '伸出目标',
        base: docs['locals']!,
        stroke: _walk(10, Vec2(cx - 20, cy - 10), points: 120, step: 9, radius: 18),
        lod: 0,
        // The 2×2 tiles in the middle.
        ids: (layer) => [for (final t in layer.tiles) if (t.ix >= 2 && t.ix <= 3 && t.iy >= 1 && t.iy <= 2) t],
      );
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  group('来回涂 1500 个点：接着折好的部分画，途中 ≡ 冷渲染，松手后命中、≡ 冷渲染', () {
    for (final (name, lod, whole, edge) in [
      ('L0，tile', 0, false, null), ('L0，tile，折好的图格子 64', 0, false, 64.0), ('L2，只有基层', 2, true, null), //
    ]) {
      test(name, () async {
        StrokeFold.debugCellEdge = edge;
        var kept = 0;
        await scenario(
          '来回涂 $name',
          base: docs['locals']!,
          stroke: _scrub(31),
          lod: lod,
          whole: whole,
          checkEvery: 50,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(edge == null ? 0 : 1), reason: '$name：没有折过');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    for (final (name, base, put, lod, whole) in [
      ('仿制，L0，tile', docs['develop']!, _clone(const Vec2(90, -50)), 0, false),
      ('仿制，L1，只有基层，折好的图格子 64', docs['develop']!, _clone(const Vec2(90, -50)), 1, true),
      (
        '历史画笔，L0，tile',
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
          '来回涂 $name',
          base: base,
          stroke: _scrub(35),
          apply: put,
          lod: lod,
          whole: whole,
          checkEvery: 50,
          retouch: true,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(whole ? 1 : 0), reason: '$name：没有折过');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('手头的已提交覆盖率是笔尖周围的一块，途中换了几块，L0，tile', () async {
      LiveSession.debugTipMargin = 8;
      var kept = 0;
      var blocks = 0;
      await scenario(
        '来回涂，换已提交的块',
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
      expect(blocks, greaterThan(1), reason: '没有换过块');
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('途中换视口：另开的会话第一帧就补上已经画的 750 个点，结果仍 ≡ 冷渲染', () async {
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
                'L$lod，前 $have 个点',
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
  group('带颜色门的画笔组件：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中', () {
    EditDocument retouched({bool denoise = false}) => docs['retouch']!.copyWith(
      develop: denoise ? docs['locals']!.develop.copyWith(denoiseLuma: 40, denoiseColor: 40) : docs['locals']!.develop,
      locals: docs['locals']!.locals,
    );

    for (final (name, base, lod, whole, stroke) in [
      ('没有几何，L0，tile：画', docs['locals']!, 0, false, _walk(201, Vec2(cx - 120, cy - 30), radius: 24)),
      (
        '没有几何，L1，tile：擦、不透明度 0.6、软边',
        docs['locals']!,
        1,
        false,
        _walk(202, Vec2(cx - 150, cy - 50), radius: 30, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
      ),
      (
        '旋转 + 拉直 + 裁剪，L1，只有基层：压力控制大小',
        withLocals('crop'),
        1,
        true,
        _walk(203, Vec2(cx - 60, cy + 20), radius: 28, pressure: const PressureMapping(size: true)),
      ),
      (
        '相减的画笔和相交的明亮度范围、镜头 + 透视 + 旋转 + 裁剪，L0，tile：流量 0.3',
        rich(),
        0,
        false,
        _walk(204, Vec2(cx - 40, cy - 30), radius: 26, flow: 0.3),
      ),
      ('有修饰笔画，L0，tile：画到图的边上', retouched(), 0, false, _walk(205, const Vec2(40, 30), radius: 30, step: 8)),
      ('有修饰笔画、带降噪，L1，tile', retouched(denoise: true), 1, false, _walk(206, Vec2(cx + 60, cy), radius: 24)),
      (
        '点一下，L0，tile',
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

    for (final (name, lod, edge) in [('L0，折好的图格子 64', 0, 64.0), ('L2', 2, null)]) {
      test('来回涂 500 个点（$name）', () async {
        StrokeFold.debugCellEdge = edge;
        var kept = 0;
        await scenario(
          '来回涂 $name',
          base: withAutoMask(docs['locals']!),
          stroke: _prefix(_scrub(211, radius: 26), 500),
          lod: lod,
          whole: lod == 2,
          checkEvery: 30,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(edge == null ? 0 : 1), reason: '$name：没有折过');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('落笔前缓存里没有已提交的覆盖率：在笔尖周围备块、走出去再备，每块 ≡ 整幅的，L1，tile', () async {
      LiveSession.debugTipMargin = 8;
      await scenario(
        '笔尖周围的块',
        base: withAutoMask(rich()),
        stroke: _walk(52, Vec2(cx - 60, cy + 10), points: 70, radius: 24, step: 7),
        lod: 1,
        checkEvery: 3,
        dropCoverage: true,
        onFrame: (frame, s) async {
          final c = await s.debugCompareWithFull();
          if (c != null) expect(c.differing, 0, reason: '第 $frame 帧：${c.valid} 与整幅的不同');
        },
        afterFrames: (s) async {
          expect(s.debugTipBlocks, greaterThanOrEqualTo(2));
          expect(s.debugRunLeftovers, 0, reason: '会话的执行状态里还留着备料用过的图');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('备好的导向图不够大时扩开（目标只有一个 tile，范围故意留得不够），L0', () async {
      LiveSession.debugReadMargin = -60;
      StrokeFold.debugCellEdge = 64;
      var kept = 0;
      await scenario(
        '导向图扩开',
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

    test('空的画笔组件第一次有笔画，L1，tile', () async {
      await scenario(
        '第一笔',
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

    test('连着画三笔：参照色取的那一层只读回一次，松手时它已经被淘汰了也不再读；每个点只取一次参照色；松手之后不执行任何节点', () async {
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
            expect(session.readyToStart, isTrue, reason: '第 $k 笔');
            await feed(session, stroke, screen);
            if (k == 2) evictRefLevels(cache);
            final fin = _committed(stroke);
            final promo = await session.commit(fin);
            await promo.coverageStored;
            promo.dispose();
            doc = _into()(doc, fin);
            final runs = Map.of(ex.debugNodeRuns);
            final res = await ex.render(req(doc, 1));
            expect(ex.debugNodeRuns, runs, reason: '第 $k 笔');
            expectSame({layer.bounds: await _pixels(res.image)}, await cold(doc, 1, [layer.bounds]), '第 $k 笔之后');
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

    test('缓存里另一组门的已提交覆盖率不拿来用：容差改过；修饰改了一笔在块外面的参照色', () async {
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
        ('容差', withAutoMask(base, tolerance: 0.5), withAutoMask(base, tolerance: 0.08)),
        ('参照色', withAutoMask(base, tolerance: 0.12), withAutoMask(moved, tolerance: 0.12)),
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

    test('降噪按全尺寸的块算、导向图跨着几块：备过一次之后再开会话就是备好的，备的时候不重新降噪，L1', () async {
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
          expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, [layer.bounds]), '最后一帧');
        } finally {
          session.cancel();
        }
      } finally {
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('放弃：缓存里的条目数不变，没有活着的图句柄', () async {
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

    test('参照色取的那一层被淘汰了：不算备好；备好之后第一帧就是真实结果', () async {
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
            '备好之后的第一帧',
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
  group('文档里有带颜色门的画笔组件时的修饰笔画', () {
    // All brush strokes of the sample are at x < 550.
    const free = ui.Rect.fromLTRB(590, 60, 735, 450);
    EditDocument gated({bool snapshot = false}) =>
        withAutoMask(docs['locals']!).copyWith(snapshots: snapshot ? docs['retouch']!.snapshots : null);

    for (final (name, put, lod, whole) in [
      ('仿制，L0，tile', _clone(const Vec2(-160, 40)), 0, false),
      ('仿制，L1，只有基层', _clone(const Vec2(-160, 40)), 1, true),
      ('修复，L1，tile', _heal(const Vec2(-120, 30)), 1, false),
      ('历史画笔，L0，tile', _history(const NodeId('h_before'), null), 0, false),
    ]) {
      test('碰不到带门的笔画：途中 ≡ 前缀的冷渲染，照常晋升，下一笔不用备（$name）', () async {
        await scenario(
          name,
          base: name.startsWith('历史') ? _clone(const Vec2(-200, 0))(gated(snapshot: true), strokeOf('s_c0', const [Vec2(660, 200), Vec2(680, 330)], radius: 25)) : gated(),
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

    test('画到一半碰到：碰到之前每帧 ≡ 冷渲染，碰到时抛 LiveGateTouched；没有东西进缓存', () async {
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
              expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, n)), 0, v.rects), '前 $n 个点');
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

    test('一落笔就碰到：盖住带门的笔画的一个点；写到图的边上，而带门的笔画在边外面', () async {
      final outside = docs['develop']!.copyWith(
        locals: [
          localOf('l_brush', [
            BrushComponent(id: _comp, strokes: [strokeOf('s_out', const [Vec2(kW + 60, 100), Vec2(kW + 60, 200)], radius: 30)]),
          ], const {'exposure': 0.9}),
        ],
      );
      for (final (name, base, at) in [
        ('一个点', gated(), Vec2(cx + 120, cy - 40)),
        ('边外面', withAutoMask(outside), const Vec2(kW - 6, 150)),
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

    test('逐帧的判断漏掉时：参照色变了，松手不晋升，缓存里没有错的图', () async {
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
        expectSame(got, await cold(after, 0, got.keys), '松手之后');
      } finally {
        v.session.cancel();
        v.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('渲染图的结构因为这一笔而变', () {
    /// A local adjustment with an effect but an empty brush component: the first stroke brings it
    /// into the graph, which also changes the dither of develop.
    EditDocument emptyBrush({Map<String, double> params = const {'exposure': 0.7}}) => docs['develop']!.copyWith(
      locals: [localOf('l_brush', const [BrushComponent(id: _comp)], params)],
    );

    test('空的画笔组件第一次有笔画：第一帧整块重画各个目标，之后照常', () async {
      await scenario(
        '第一笔',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        expectRebase: true,
        afterFrames: (s) async {
          expect(s.debugFullTargets, 6, reason: 'L1 的 6 个 tile 各整块画一次');
          expect(s.debugPatches, greaterThan(10), reason: '第一帧之后是补丁');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('这一笔新建一个画笔组件（局部调整原来只有渐变）', () async {
      final base = docs['develop']!.copyWith(locals: [docs['locals']!.locals[1]]);
      const comp = NodeId('c_new');
      await scenario(
        '新建组件',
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

    test('落笔之前备好底图：第一帧只画补丁，pass 数和画进已经有笔画的局部调整一样；每一帧 ≡ 冷渲染', () async {
      final passes = <int>[];
      for (final fresh in [true, false]) {
        // One without strokes, and one with a stroke and all checkpoints prepared.
        final base = fresh ? emptyBrush() : _into()(emptyBrush(), _walk(19, Vec2(cx - 300, cy - 200), points: 3));
        final stroke = _walk(11, Vec2(cx - 80, cy - 20));
        var before = 0;
        await scenario(
          '备好底图（$fresh）',
          base: base,
          stroke: stroke,
          lod: 1,
          expectRebase: fresh,
          beforeFrames: (s) async {
            await s.prepareAhead();
            expect(s.lacksUnderlays, fresh);
            if (!fresh) await s.prepare(stroke);
            expect(s.readyToStart, isTrue, reason: '「备好」不看底图');
            await s.prepareUnderlays();
            expect(s.lacksUnderlays, isFalse);
            expect(s.debugFullTargets, fresh ? 6 : 0);
            before = debugPassCount;
          },
          onFrame: (frame, s) async {
            if (frame == 1) passes.add(debugPassCount - before);
          },
          afterFrames: (s) async => expect(s.debugFullTargets, fresh ? 6 : 0, reason: '第一帧没有整块重画'),
        );
      }
      expect(passes[0], passes[1]);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('落笔之前备好底图：整层的一张目标，按格子定', () async {
      LiveSession.debugSettleAfter = 4;
      LiveSession.debugCellEdge = 96;
      await scenario(
        '整层',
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

    test('底图只备了一半就落笔：没备的在第一帧里画，每个目标只画一次', () async {
      await scenario(
        '一半',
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
      expect(s.debugFullTargets, 0, reason: '第一个目标还没有画完');
      return (done: done);
    }

    test('正在画一个目标的底图时落笔：等它画完，别的不再在后台画', () async {
      addTearDown(() => LiveSession.debugBeforeRender = null);
      late Future<void> drawing;
      await scenario(
        '画着时落笔',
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
          expect(s.debugFullTargets, 6, reason: '每个目标正好一次');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('底图备到一半会话结束、备底图时出错：图都放掉，出错的由第一帧画', () async {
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
          expect(session.debugFullTargets, 0, reason: '检查点还没备齐：不画');
          await session.prepareAhead();
          if (fails) {
            DocRenderExecutor.debugStepDelay = () async => throw StateError('备底图出错');
            await session.prepareUnderlays();
            DocRenderExecutor.debugStepDelay = null;
            expect(session.debugFullTargets, 0);
            screen.show(await session.update(stroke));
            expect(session.debugFullTargets, 6);
            expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), '出错之后的第一帧');
            session.cancel();
          } else {
            final drawing = (await midUnderlay(session)).done;
            session.cancel();
            await drawing;
            expect(session.debugFullTargets, 1, reason: '在画的那一个画完就停');
          }
          expect(DocRenderExecutor.debugLiveSessions, 0);
          screen.dispose();
          cache.clear();
          await live.settle();
          expect(live.count, 0, reason: '$fails：${live.describe()}');
        } finally {
          live.stop();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('这一笔还没碰到画面：第一次更新照样交出换了底的各个目标，备没备底图一样', () async {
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
          expectSame(await screen.pixels(), want, '画面外的一笔（备过：$prepared）');
          expect(await session.update(outside), isNull, reason: '没有新的点');
        } finally {
          session.cancel();
          screen.dispose();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('效果是中性的局部调整：这一笔不影响画面，不出补丁，提交后的键不变', () async {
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
          expect(after[id]!.key, tiles[id]!.key, reason: '中性的局部调整不在渲染图里：键不变');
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

  group('蒙版提示（maskView）的会话', () {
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
              '$name，第 $frame 帧',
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
        expect(ex.debugNodeRuns, before, reason: '$name：晋升之后蒙版提示直接命中');
        expectSame({layer: await _pixels(res.image)}, await cold(committed, lod, [layer], mask: _local), '$name，晋升之后');
        res.dispose();
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }

    test('带画笔的局部调整，L1：每帧 ≡ 冷渲染的蒙版，晋升之后命中', () async {
      await maskScenario('蒙版 L1', withLocals('crop'), _walk(14, Vec2(cx - 70, cy - 10), radius: 20, hardness: 0.4), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('效果是中性的、画笔组件还是空的（新建之后先画蒙版）：蒙版提示照样逐帧出', () async {
      final base = docs['develop']!.copyWith(
        locals: [localOf('l_brush', const [BrushComponent(id: _comp)], const {})],
      );
      await maskScenario('中性的蒙版 L2', base, _walk(15, Vec2(cx - 90, cy + 20), radius: 28), 2);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('蒙版提示的整图按格子定（格子 96、每 4 块补丁定一次），L0', () async {
      LiveSession.debugSettleAfter = 4;
      LiveSession.debugCellEdge = 96;
      await maskScenario(
        '按格子定的蒙版 L0',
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

    test('落笔前缓存里没有已提交的覆盖率：蒙版提示的会话同样在笔尖周围备块、走出去再备，每块 ≡ 整幅的，L1', () async {
      LiveSession.debugTipMargin = 8;
      await maskScenario(
        '蒙版 笔尖周围的块 L1',
        withLocals('crop'),
        _walk(18, Vec2(cx - 70, cy - 10), points: 60, radius: 20, step: 7),
        1,
        dropCoverage: true,
        onFrame: (frame, s) async {
          final c = await s.debugCompareWithFull();
          if (c != null) expect(c.differing, 0, reason: '第 $frame 帧：${c.valid} 与整幅的不同');
        },
        afterCommit: (s) {
          expect(s.debugTipBlocks, greaterThanOrEqualTo(2));
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('来回涂 1500 个点，L1：接着折好的部分画，每帧 ≡ 冷渲染的蒙版，晋升之后命中', () async {
      StrokeFold.debugCellEdge = 64;
      var kept = 0;
      await maskScenario(
        '蒙版来回涂 L1',
        withLocals('crop'),
        _scrub(34),
        1,
        checkEvery: 50,
        onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
      );
      expect(kept, greaterThan(1));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('画笔组件带颜色门（自动蒙版）：笔尖周围备块、走出去再备，每帧 ≡ 冷渲染的蒙版，L1', () async {
      LiveSession.debugTipMargin = 8;
      await maskScenario(
        '带门的蒙版 L1',
        withAutoMask(withLocals('crop')),
        _walk(241, Vec2(cx - 70, cy - 10), points: 60, radius: 26, step: 7),
        1,
        dropCoverage: true,
        checkEvery: 4,
        afterCommit: (s) => expect(s.debugTipBlocks, greaterThanOrEqualTo(2)),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('带相减的画笔和相交的明亮度范围（蒙版读调色之后的图），L1', () async {
      await maskScenario('明亮度范围的蒙版 L1', rich(), _walk(16, Vec2(cx - 30, cy - 30), radius: 18), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('带相减的画笔和相交的颜色范围（取的是画面正中的颜色），L1', () async {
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
      expect([zero, mid, one], everyElement(greaterThan(100)), reason: '蒙版里 0 / 中间值 / 1 的像素数');
      await maskScenario('颜色范围的蒙版 L1', d, _walk(16, Vec2(cx - 30, cy - 30), radius: 18), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  group('目标的各种情形', () {
    test('目标没有图、图是别的文档的：会话自己整块画出来，画面 ≡ 冷渲染', () async {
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
        expect(session.debugFullTargets, 4, reason: '6 个目标里 4 个没有可用的底图');
        final rects = [for (final id in ids) layer.rectOf(id)];
        // Targets without an image now have one drawn by the session.
        expect((await screen.pixels()).keys.toSet(), rects.toSet());
        expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, 3)), 1, rects), '第一帧');
        screen.show(await session.update(stroke));
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), '最后一帧');
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        // Targets that had no usable image are all promoted, since the session drew them. Those
        // with an image that the stroke does not touch need not be.
        final fresh = {
          for (var i = 0; i < ids.length; i++)
            if (i % 3 != 0) layer.rectOf(ids[i]),
        };
        expect(promo.finals.keys.toSet().containsAll(fresh), isTrue, reason: '原来没有图的目标也要晋升：${promo.finals.keys}');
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

    test('从实时会话放进缓存的图都另存过（独立的图，不带着绘制记录）', () async {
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
            reason: '缓存里 ${kind.name} 的一张图（${img.width}×${img.height}，目标是${whole ? '整层' : ' tile'}）没有另存：'
                '它是 toImageSync 直接出来的',
          );
          checked++;
        }
        expect(checked, greaterThan(rects.length), reason: '目标的最终图、组件的覆盖率都应该在缓存里');
        for (final f in promo.finals.values) {
          expect(raw(f.image), isFalse, reason: '交给调用方的图没有另存');
        }
        promo.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('④ cancel：缓存里的条目数不变，没有活着的图句柄，落笔前的文档照常命中', () async {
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
        expect(cache.length, entries, reason: '检查点都在缓存里：开会话不往里放东西');
        final overlays = <LiveOverlay>[];
        var have = 0;
        while (have < stroke.points.length) {
          have = math.min(stroke.points.length, have + 4);
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, isNotEmpty);
        session.cancel();
        expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: '放弃之后缓存里的条目数与落笔前相同');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.created, greaterThan(30));
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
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

    for (final (gated, note) in [(false, ''), (true, '（画笔组件带颜色门）')]) {
      test('⑥ 涂抹中视口变了：放弃原来的会话，按新的层和目标另开一个接着出，结果仍 ≡ 冷渲染$note', () async {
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
          expectSame(await v.screen.pixels(), await cold(_into()(base, _prefix(stroke, 39)), 0, v.rects), '换视口之前');
          // Zoom out to L1, with another level and other targets: the old session is cancelled, and
          // the first frame of the new one has everything painted so far.
          v.session.cancel();
          v.screen.dispose();
          v = await open(1, (_) => true);
          v.screen.show(await v.session.update(_prefix(stroke, 42)));
          expectSame(await v.screen.pixels(), await cold(_into()(base, _prefix(stroke, 42)), 1, v.rects), '换到 L1 的第一帧');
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
          expectSame(await v.screen.pixels(), await cold(_into()(base, fin), 1, v.rects), '最后一帧');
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

    test('连着画第二笔：上一笔晋升之后，开下一个会话不用重新 warp、不用重画笔画', () async {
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
            expect(ex.debugNodeRuns, runs, reason: '第二笔：检查点都在缓存里');
            expect(ex.debugStrokesDrawn, drawn, reason: '第二笔：这个组件的覆盖率上一笔已经晋升');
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
          expect(ex.debugNodeRuns, before, reason: '第 $k 笔晋升之后全部命中');
        }
        final got = {for (final id in ids) layer.rectOf(id): await _pixels(tiles[id]!.image)};
        expectSame(got, await cold(doc, 0, got.keys), '两笔之后');
      } finally {
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有缓存的执行器也能开会话（检查点现算、自己留着）', () async {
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
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 2, [layer.bounds]), '没有缓存');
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
  group('修饰笔画：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中', () {
    EditDocument sharpened(EditDocument d) =>
        d.copyWith(develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2));

    test('仿制，没有别的修饰（新建一层），没有几何，L0，tile', () async {
      final r = await scenario(
        '仿制 L0',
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

    test('仿制，画在已有的修饰笔画上面、源也落在它们上面，L0，tile', () async {
      await scenario(
        '仿制，已有修饰 L0',
        base: docs['retouch']!,
        // The existing clone is at (cx − 120, cy + 10)–(cx − 60, cy + 30), the history brush at (cx
        // ± 30, cy − 120).
        stroke: _walk(42, Vec2(cx - 140, cy + 20), radius: 16, step: 6),
        apply: _clone(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，文档里有带颜色门的组件，离它的笔画远（几何要重采样），L0 / L1，tile', () async {
      for (final lod in [0, 1]) {
        await scenario(
          '仿制，有带颜色门的组件 L$lod',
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

    test('仿制，源很远（另备一块），L1，tile', () async {
      await scenario(
        '仿制，源很远 L1',
        base: docs['retouch']!,
        stroke: _walk(43, const Vec2(100, 100), radius: 12, within: const ui.Rect.fromLTWH(40, 40, 160, 160)),
        apply: _clone(const Vec2(500, 300)),
        lod: 1,
        ids: (layer) => [layer.tiles.first],
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，L2，只有基层（整层一张）：整层的修饰结果也晋升', () async {
      await scenario(
        '仿制 L2 基层',
        base: docs['retouch']!,
        stroke: _walk(44, Vec2(cx - 100, cy + 40), radius: 18),
        apply: _clone(const Vec2(-120, -80)),
        lod: 2,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，全都有（镜头 + 色差 + 透视 + 旋转 + 裁剪、局部调整、锐化），L0，tile', () async {
      await scenario(
        '仿制，全都有 L0',
        base: sharpened(docs['everything']!),
        stroke: _walk(45, Vec2(cx - 60, cy - 20), radius: 14),
        apply: _clone(const Vec2(80, 60)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('仿制，全都有，L1，只有基层', () async {
      await scenario(
        '仿制，全都有 L1 基层',
        base: sharpened(docs['everything']!),
        stroke: _walk(46, Vec2(cx + 40, cy + 30), radius: 20),
        apply: _clone(const Vec2(-90, 40)),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('仿制，画到图的边上（取样位置钳边、旋转之后画面里有源图之外的地方），L0，tile', () async {
      final d = docs['develop']!.copyWith(
        geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 8)),
      );
      await scenario(
        '仿制，图的边上',
        base: d,
        stroke: _walk(47, Vec2(20, cy), radius: 16, within: const ui.Rect.fromLTWH(0, 40, 80, kH - 80.0)),
        apply: _clone(const Vec2(200, 10)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，带降噪，L1，tile', () async {
      await scenario(
        '仿制，降噪 L1',
        base: docs['denoise']!,
        stroke: _walk(48, Vec2(cx - 80, cy), radius: 14),
        apply: _clone(const Vec2(100, 30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('历史画笔，快照已经在文档里，画在已有的仿制上面，L0，tile', () async {
      await scenario(
        '历史画笔 L0',
        base: docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        stroke: _walk(51, Vec2(cx - 130, cy + 15), radius: 16, hardness: 0.6),
        apply: _history(const NodeId('h_before'), null),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('历史画笔，第一次用这个快照（这一笔把它写进文档），快照里有修饰笔画，L1，只有基层', () async {
      final base = docs['retouch']!;
      final snap = HistorySnapshot(
        label: '早先',
        at: DateTime.utc(2026, 12, 1),
        fromRevision: 2,
        // The snapshot has only the clone stroke; the current document has three more.
        retouch: RetouchStack(
          layers: [base.retouch.layers.first.copyWith(strokes: [base.retouch.layers.first.strokes.first])],
        ),
      );
      await scenario(
        '历史画笔，新快照 L1 基层',
        base: base,
        stroke: _walk(52, Vec2(cx + 60, cy - 60), radius: 22, hardness: 0.6),
        apply: _history(const NodeId('h_new'), snap),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('修饰笔画：层、段、松手那一刻的几种情形', () {
    EditDocument layerOpacity(EditDocument d, double opacity) => d.copyWith(
      retouch: RetouchStack(layers: [for (final l in d.retouch.layers) l.copyWith(opacity: opacity)]),
    );

    test('层不透明度 0.6、这一层已有笔画（每帧多一个混合的 pass，层输入现拼），L0，tile', () async {
      await scenario(
        '仿制，层不透明度 0.6 L0',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(81, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 60),
        apply: _clone(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('层不透明度 0.6、历史画笔，L1，只有基层', () async {
      await scenario(
        '历史画笔，层不透明度 0.6 L1 基层',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(82, Vec2(cx - 130, cy + 15), radius: 18, hardness: 0.6, points: 60),
        apply: _history(const NodeId('h_before'), null),
        lod: 1,
        whole: true,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('层不透明度 0.5、这一层还没有笔画（前面另有一层），L0，tile', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_top'), opacity: 0.5)]),
      );
      await scenario(
        '仿制，空的半透明层 L0',
        base: base,
        stroke: _walk(83, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 60),
        apply: _clone(const Vec2(60, -100)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('两层：画在后一层上（前一层的笔画在它下面、源也读到它们），L1，tile', () async {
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
        '仿制，两层 L1',
        base: base,
        stroke: _walk(84, Vec2(cx - 60, cy + 30), radius: 14),
        apply: _clone(const Vec2(-80, -30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('与上一段同段、像素矩形却碰到上一段的笔画（粗的层上）：段输入现拼，每帧 ≡ 冷渲染', () async {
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
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 2, [layer.bounds]), '同段、像素相交，前 $have 个点');
        }
        expect(ex.debugLiveComposes, greaterThan(composes), reason: '这个用例要走到「段输入现拼」的那条路');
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

    test('最后一个修饰层关着：这一笔不影响画面，会话什么都不出，提交后的键不变', () async {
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
      expect(session.readyToStart, isTrue, reason: '没有要等的东西');
      expect(await session.update(_prefix(stroke, 12)), isNull);
      final fin = _committed(stroke);
      final promo = await session.commit(fin);
      expect(promo.finals, isEmpty);
      expect(promo.promoted, isTrue);
      final committed = put(base, fin);
      expect((committed.retouch.layers.last.strokes.single as RetouchStroke).id, stroke.id, reason: '这一笔照常进了那一层');
      final again = await tilesOf(ex, committed, 1, layer.tiles);
      for (final id in layer.tiles) {
        expect(again[id]!.key, tiles[id]!.key, reason: '关着的层里加一笔，键不变');
        again[id]!.image.dispose();
        tiles[id]!.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cancel：缓存里的条目数不变，没有活着的图句柄；修复类的工具不开这种会话', () async {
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
        expect(session.readyToStart, isTrue, reason: '检查点都在缓存里');
        expect(cache.length, entries, reason: '开会话不往缓存里放东西');
        final overlays = <LiveOverlay>[];
        var have = 0;
        while (have < stroke.points.length) {
          have = math.min(stroke.points.length, have + 4);
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, isNotEmpty);
        session.cancel();
        expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: '放弃之后缓存里的条目数与落笔前相同');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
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

    test('点一下就松手（没有 update 过）、会话还没有备好时松手：commit 里补一帧，晋升的 ≡ 提交后的冷渲染', () async {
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
        expect(session.readyToStart, isFalse, reason: '规范空间的检查点不在缓存里');
        final tap = Stroke(id: const NodeId('s_tap'), radius: 14, hardness: 0.8, points: StrokePoints.fromVecs([Vec2(cx - 20, cy + 10)]));
        final promo = await session.commit(tap);
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        expect(promo.finals, isNotEmpty);
        final want = await cold(put(base, tap), lod, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '点一下（whole=$whole）：晋升的 ${e.key} ≠ 冷渲染');
        }
        promo.dispose();
        wholeRes?.dispose();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('涂抹中视口变了：放弃原来的会话，按新的层和目标另开一个接着出，结果仍 ≡ 冷渲染', () async {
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
        expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, 39)), 0, v.rects), '换视口之前');
        v.session.cancel();
        v.screen.dispose();
        v = await open(1, (_) => true);
        v.screen.show(await v.session.update(_prefix(stroke, 42)));
        expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, 42)), 1, v.rects), '换到 L1 的第一帧');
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
        expectSame(await v.screen.pixels(), await cold(put(base, fin), 1, v.rects), '最后一帧');
        final promo = await v.session.commit(fin);
        await promo.coverageStored;
        promo.dispose();
      } finally {
        v.session.cancel();
        v.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('松手时请求的属性与开会话时对不上：不晋升，规范空间那一侧也不存，缓存里什么都没有多', () async {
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
  group('修复：每次更新 ≡ 前缀的冷渲染，追上之后 ≡ 提交后，晋升之后全部命中', () {
    EditDocument sharpened(EditDocument d) =>
        d.copyWith(develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2));

    test('修复，没有别的修饰（新建一层），没有几何，L0，tile', () async {
      final r = await scenario(
        '修复 L0',
        base: docs['develop']!,
        stroke: _walk(61, Vec2(cx - 120, cy - 30), radius: 14, points: 60),
        apply: _heal(const Vec2(90, -50)),
        lod: 0,
        retouch: true,
        afterFrames: (s) async {
          expect(s.lags, isTrue);
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
          expect(s.debugHealUpdates, s.debugFrames, reason: '一次更新把整笔重算一次');
        },
      );
      expect(r.frames, greaterThan(12));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，画在已有的修饰笔画上面、源也落在它们上面（源在更早的仿制 / 修复的补丁下面），L0，tile', () async {
      await scenario(
        '修复，已有修饰 L0',
        base: docs['retouch']!,
        stroke: _walk(62, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 50),
        apply: _heal(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，源很远（另备一块），L1，tile', () async {
      await scenario(
        '修复，源很远 L1',
        base: docs['retouch']!,
        stroke: _walk(63, const Vec2(100, 100), radius: 12, points: 50, within: const ui.Rect.fromLTWH(40, 40, 160, 160)),
        apply: _heal(const Vec2(500, 300)),
        lod: 1,
        ids: (layer) => [layer.tiles.first],
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，L2，只有基层（整层一张）：整层的修饰结果也晋升', () async {
      await scenario(
        '修复 L2 基层',
        base: docs['retouch']!,
        stroke: _walk(64, Vec2(cx - 100, cy + 40), radius: 18, points: 50),
        apply: _heal(const Vec2(-120, -80)),
        lod: 2,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，全都有（镜头 + 色差 + 透视 + 旋转 + 裁剪、局部调整、锐化），L0，tile', () async {
      await scenario(
        '修复，全都有 L0',
        base: sharpened(docs['everything']!),
        stroke: _walk(65, Vec2(cx - 60, cy - 20), radius: 14, points: 45),
        apply: _heal(const Vec2(80, 60)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('修复，全都有，L1，只有基层', () async {
      await scenario(
        '修复，全都有 L1 基层',
        base: sharpened(docs['everything']!),
        stroke: _walk(66, Vec2(cx + 40, cy + 30), radius: 20, points: 45),
        apply: _heal(const Vec2(-90, 40)),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('修复，沿对角线的长笔（覆盖率矩形每次更新都长大：新圈进来、覆盖率为 0 的像素也在重画的范围里），L0，tile', () async {
      final pts = [for (var i = 0; i < 48; i++) Vec2(60 + i * 12.0, 50 + i * 8.0)];
      final stroke = Stroke(id: const NodeId('s_live'), radius: 10, hardness: 0.8, points: StrokePoints.fromVecs(pts));
      await scenario(
        '修复，对角线 L0',
        base: docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        stroke: stroke,
        apply: _heal(const Vec2(40, -70)),
        lod: 0,
        retouch: true,
        checkEvery: 5,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，画到图的边上、带降噪，L1，tile', () async {
      final d = docs['denoise']!.copyWith(geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 8)));
      await scenario(
        '修复，图的边上 + 降噪',
        base: d,
        stroke: _walk(67, Vec2(20, cy), radius: 16, points: 40, within: const ui.Rect.fromLTWH(0, 40, 80, kH - 80.0)),
        apply: _heal(const Vec2(200, 10)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('修复：层、段、松手那一刻的几种情形', () {
    EditDocument layerOpacity(EditDocument d, double opacity) => d.copyWith(
      retouch: RetouchStack(layers: [for (final l in d.retouch.layers) l.copyWith(opacity: opacity)]),
    );

    test('层不透明度 0.6、这一层已有笔画（补丁是混合之后的内容：不按单元的键存），L0，tile', () async {
      await scenario(
        '修复，层不透明度 0.6 L0',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(91, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 40),
        apply: _heal(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('层不透明度 0.5、这一层还没有笔画（前面另有一层），L1，只有基层', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_top'), opacity: 0.5)]),
      );
      await scenario(
        '修复，空的半透明层 L1 基层',
        base: base,
        stroke: _walk(92, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 40),
        apply: _heal(const Vec2(60, -100)),
        lod: 1,
        whole: true,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('两层：画在后一层上（前一层的笔画在它下面、源也读到它们），L1，tile', () async {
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
        '修复，两层 L1',
        base: base,
        stroke: _walk(93, Vec2(cx - 60, cy + 30), radius: 14, points: 45),
        apply: _heal(const Vec2(-80, -30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('与上一段同段、像素矩形却碰到上一段的笔画（粗的层上）：段输入现拼，每次更新 ≡ 冷渲染，补丁和膜不按单元的键存', () async {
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
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 2, [layer.bounds]), '修复，同段，前 $have 个点');
        }
        final stored = LiveSession.debugCanonStored;
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        expect(listEquals(await _pixels(promo.finals[layer.bounds]!.image), (await cold(put(base, fin), 2, [layer.bounds]))[layer.bounds]), isTrue);
        promo.dispose();
        if (sameSegment && ex.debugLiveComposes > composes) {
          expect(LiveSession.debugCanonStored, stored, reason: '现拼过段输入的那一次：补丁和膜不按单元的键存');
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

    test('最后一个修饰层关着：这一笔不影响画面，会话什么都不出，提交后的键不变', () async {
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
      expect(session.lags, isFalse, reason: '不影响画面的会话没有要算的东西');
      expect(await session.update(_prefix(stroke, 12)), isNull);
      final promo = await session.commit(_committed(stroke));
      expect(promo.finals, isEmpty);
      expect(promo.promoted, isTrue);
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cancel（一次更新还在途中也可以）：这一次交出 null，缓存里的条目数不变，没有活着的图句柄', () async {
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
        expect(session.readyToStart, isTrue, reason: '检查点都在缓存里');
        expect(cache.length, entries, reason: '开会话不往缓存里放东西');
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
        expect(await pending, isNull, reason: '途中被放弃的那一次不出东西，也不抛');
        expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        expect((await session.commit(_committed(stroke))).finals, isEmpty, reason: '放弃之后的 commit 没有可晋升的');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: '放弃之后缓存里的条目数与落笔前相同');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
      } finally {
        live.stop();
      }
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('点一下就松手（没有 update 过）、会话还没有备好时松手、一次更新还在途中时松手：commit 里算最后一次，晋升的 ≡ 提交后的冷渲染', () async {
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
        expect(session.readyToStart, isFalse, reason: '规范空间的检查点不在缓存里');
        final tap = Stroke(id: const NodeId('s_tap'), radius: 14, hardness: 0.8, points: StrokePoints.fromVecs([Vec2(cx - 20, cy + 10)]));
        var promo = await session.commit(tap);
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        expect(promo.finals, isNotEmpty);
        var want = await cold(put(base, tap), lod, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '点一下（whole=$whole）：晋升的 ${e.key} ≠ 冷渲染');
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
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '途中松手（whole=$whole）：晋升的 ${e.key} ≠ 冷渲染');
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

    test('笔画走出备好的范围（落笔前估的外圈是 0、笔很大、画到目标的边上）：现扩，每次更新 ≡ 冷渲染，照常晋升', () async {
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
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 0, rects), '修复，走出备好的范围，前 $have 个点');
        }
        expect(session.debugHealExtends, greaterThan(0), reason: '这个用例要走到「现扩」的那条路');
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        final want = await cold(put(base, fin), 0, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key} ≠ 冷渲染');
        }
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('涂抹中视口变了（另开会话接着出）、松手时请求的属性对不上（不晋升，规范空间那一侧也不存）', () async {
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
      expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, 20)), 0, screen.targets.keys), '视口变之前');
      session.cancel();
      screen.dispose();
      final l1 = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final res = await ex.render(req(base, 1));
      session = await ex.beginLive(req(base, 1), apply: put, targets: [LiveTarget(l1.bounds, image: res.image)]);
      screen = _Screen({l1.bounds: res.image});
      try {
        for (final have in const [20, 41, 60]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 1, [l1.bounds]), '视口变之后，前 $have 个点');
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

  group('留下来的图栅格化失败（真的失败，debugFailDeferredPass）：会话的调用抛出来，什么都不进缓存', () {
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
      final name = '${sync == null ? '后端自己的路径' : '强制 toImage'}，$failIn${whole ? '，整层' : ''}';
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
        expect(patchAt, greaterThanOrEqualTo(0), reason: '$name：最后一帧里没有认到补丁（各个 pass：$seen）');
        expect(seen[patchAt], isNot(size), reason: '$name：$seen');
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
        expect(failed, greaterThan(0), reason: '$name：没有哪个 pass 被弄失败（按尺寸 $size 没认到）');
        // Look at the cache first: a failed image stored under the committed key would show up as
        // an extra entry.
        expect(cache.length, entries, reason: '$name：一张栅格化失败的图留下来了，缓存里却多了条目');
        expect(cache.bytes, bytes, reason: name);
        expect(promo, isNull, reason: '$name：晋升照常交出了结果');
        if (failIn == 'settle') {
          expect(isRasterizationFailure(updateError), isTrue, reason: '$name：定底图之后的那一次 update 应当抛出来（$updateError）');
        }
        expect(isRasterizationFailure(commitError), isTrue, reason: '$name：commit 应当抛出来（$commitError）');
        expect(DocRenderExecutor.debugLiveSessions, 0, reason: name);
        for (final o in overlays) {
          o?.dispose();
        }
        await live.settle();
        expect(live.count, 0, reason: '$name：还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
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
      expectSame(await cached(), want, '$name，之后的一笔晋升之后带缓存渲染');
      wholeImage?.dispose();
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }

    for (final sync in paths) {
      final path = sync == null ? '后端自己的路径' : '强制 toImage 的路径';
      test('$path：最后一帧并出来的 tile 失败 → commit 抛，缓存里没有它', () => run(sync, 'frame'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path：最后一帧的补丁失败（并进了目标的图，那张图自己没有失败）→ commit 抛，缓存里没有它', () => run(sync, 'patch'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path：最后一帧里折「已经定下来的块」的那个 pass 失败 → 抛出来，缓存里没有它', () => run(sync, 'fold'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path：最后一帧里画出补丁的一个中间 pass 失败（补丁自己没有失败）→ commit 抛，缓存里没有它', () => run(sync, 'inner'),
          timeout: const Timeout(Duration(minutes: 20)));
      if (sync == false || ui.ImageFilter.isShaderFilterSupported) {
        test('$path：涂抹中定底图时留下来的图失败 → 之后的 update 抛，commit 也抛', () => run(sync, 'settle'),
            timeout: const Timeout(Duration(minutes: 20)));
        test('$path：松手时这个组件在输出空间的覆盖率失败 → commit 抛，缓存里没有它', () => run(sync, 'commit'),
            timeout: const Timeout(Duration(minutes: 20)));
        test('$path：松手时格子拼成的整层失败 → commit 抛，缓存里没有它', () => run(sync, 'commit', whole: true),
            timeout: const Timeout(Duration(minutes: 20)));
      }
    }
  });

  test('「另存原样返回」的那条路上留下来的图默认不查：涂抹中不排核对、松手时不等，照常晋升，之后带缓存渲染 ≡ 冷渲染', () async {
    addTearDown(() {
      debugUseSyncRaster = null;
      LiveSession.debugSettleAfter = null;
    });
    // This is the normal path on phones; force it on host and Windows.
    if (!ui.ImageFilter.isShaderFilterSupported) debugUseSyncRaster = false;
    expect(LiveSession.checkKeptOnImpeller, isFalse, reason: '默认值');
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
      expect(LiveSession.debugKeptMarks, marks, reason: '涂抹中排了核对');
      expect(LiveSession.debugKeptChecks, checks, reason: '松手时等了核对');
      promo.dispose();
      expect(DocRenderExecutor.debugLiveSessions, 0);
      // The session has released all its images (without the check, those kept for it are released
      // at once), so only the cached ones are left.
      cache.clear();
      await live.settle();
      expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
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
    expectSame(out, want, '默认不查：晋升之后带缓存渲染');
    for (final t in tiles.values) {
      t.image.dispose();
    }
    cache.clear();
  }, timeout: const Timeout(Duration(minutes: 5)));

  group('请求的属性：晋升按开会话时的请求，对不上就不晋升', () {
    // Like a RAW: the UI holds level 1 of the pyramid, and the full-size pixels are attached later
    // (for an image from the decode cache, `ImageNotifier.requestFullSource` decodes for a few
    // seconds). The document needs resampling, so output L1 reads canonical L0, which is finer than
    // that image and depends on whether there are pixels (`DocRenderExecutor.sourceKeyFor`).
    for (final late in [false, true]) {
      test(late ? '像素在涂抹中途才挂上：不晋升，提交后的文档带缓存渲染 ≡ 冷渲染' : '对照：像素一开始就在，照常晋升', () async {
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
        expect(promo.finals.isEmpty, late, reason: late ? '会话的像素是没有全尺寸时算的：不能按现在的键晋升' : '照常晋升');
        if (late) expect(cache.length, entries, reason: '不晋升：什么都不往缓存里放');
        promo.dispose();
        // The committed document, with the cache and cold.
        final before = Map.of(ex.debugNodeRuns);
        final warm = await ex.render(rq(committed));
        if (!late) expect(ex.debugNodeRuns, before, reason: '晋升之后全部命中');
        final cold = await DocRenderExecutor(shaders).render(rq(committed));
        final a = await _pixels(warm.image), b = await _pixels(cold.image);
        warm.dispose();
        cold.dispose();
        expect(listEquals(a, b), isTrue, reason: '提交后的文档带缓存渲染与冷渲染不同（键相同 ≠ 像素相同）');
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('拖动途中的请求（transient）开的会话：检查点、每帧的画面、晋升的键都是拖动途中的', () async {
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
      expect(listEquals(coldT, coldF), isFalse, reason: '两种降噪的做法在这份文档上像素不同（不然量不到东西）');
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
      expect(listEquals(await _pixels(last!.images[layer.bounds]!), coldT), isTrue, reason: '最后一帧 ≡ 拖动途中的冷渲染');
      last.dispose();
      final promo = await session.commit(fin);
      await promo.coverageStored;
      expect(promo.finals, isNotEmpty);
      promo.dispose();
      // Transient request: hits everything and matches the cold render.
      final before = Map.of(ex.debugNodeRuns);
      expect(listEquals(await whole(ex, committed, transient: true), coldT), isTrue, reason: '拖动途中的请求');
      expect(ex.debugNodeRuns, before, reason: '晋升进的是拖动途中的键：拖动途中的请求一个节点都不执行');
      // Final request: must not get transient pixels.
      expect(listEquals(await whole(ex, committed, transient: false), coldF), isTrue, reason: '正式的请求');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('测试钩子 debugOutputLod 传给会话的每一个请求（每帧的画面、晋升都在那一层上）', () async {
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
        expectSame(await screen.pixels(), want, '最后一帧');
        final promo = await session.commit(fin);
        await promo.coverageStored;
        promo.dispose();
        final before = Map.of(ex.debugNodeRuns);
        expectSame(await tiles(ex, committed), want, '晋升之后');
        expect(ex.debugNodeRuns, before, reason: '晋升之后全部命中');
      } finally {
        session.cancel();
        screen.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('笔迹兜底（7b 第四段）', () {
    setUp(() => LiveSession.debugWaitForCoverage = false);

    test('没备好：先出「没备好」，调用方叫了才备；备好之后的那一帧是到目前为止的整笔，之后每一帧 ≡ 冷渲染，晋升照常', () async {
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
          expect(first?.pending, isTrue, reason: '已提交的覆盖率不在手上：这一帧出不来（whole=$whole）');
          expect(session.realShown, isFalse);
          // Another frame is not possible either. The caller (the viewport) starts preparing after
          // the frame that shows the trace; call it directly here.
          expect((await session.update(_prefix(stroke, 12)))?.pending, isTrue);
          expect(session.preparing, isFalse, reason: 'update 不自己开始备');
          final p = session.prepare(_prefix(stroke, 12));
          expect(identical(session.prepare(_prefix(stroke, 12)), p), isTrue, reason: '在备时不重复备');
          await p;
          expect(session.debugPendingFrames, 2);
          expect(session.debugPrepareMs, isNotNull);
          // Ready: the whole stroke so far.
          screen.show(await session.update(_prefix(stroke, 20)));
          expect(session.realShown, isTrue);
          expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, 20)), lod, rects), '备好之后的第一帧（whole=$whole）');
          for (final n in [33, 51, 70]) {
            screen.show(await session.update(_prefix(stroke, n)));
            expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, n)), lod, rects), '前 $n 个点（whole=$whole）');
          }
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key}（whole=$whole）');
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
      ('tile，L0', 0, false, false),
      ('只有基层，L1', 1, true, false),
      ('蒙版提示，L1', 1, true, true),
    ]) {
      test('出过真实结果之后走出手上那一块（$name）：readyForNext 成立时 update 不现备；prepareNext 之后每一帧 ≡ 冷渲染', () async {
        LiveSession.debugTipMargin = 8;
        final base = docs['locals']!;
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final (:session, :screen, :rects) = await open(ex, cache, base, lod, whole: whole, mask: mask);
        final stroke = _walk(51 + lod, Vec2(cx - 60, cy + 10), points: 80, radius: 18, step: 7);
        final r = math.Random(5);
        try {
          expect(session.readyForNext(_prefix(stroke, 3)), isFalse, reason: '手上一块都没有');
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
              expect(identical(session.prepareNext(p), job), isTrue, reason: '在备时不重复备');
              expect(session.readyForNext(p), isFalse, reason: '在备');
              await job;
              expect(session.debugTipBlocks, had + 1);
              expect(session.readyForNext(p), isTrue, reason: '前 $n 个点：备好了');
            }
            final had = session.debugTipBlocks;
            screen.show(await session.update(p));
            expect(session.debugTipBlocks, had, reason: '前 $n 个点：update 里又现备了一块');
            final c = await session.debugCompareWithFull();
            if (c != null) expect(c.differing, 0, reason: '前 $n 个点：${c.valid} 与整幅的不同');
            if (++frame % 3 == 0 || n == stroke.points.length) {
              final want = await cold(_into()(base, p), lod, rects, mask: mask ? _local : null);
              expectSame(await screen.pixels(), want, '$name，前 $n 个点');
            }
          }
          expect(waited, greaterThanOrEqualTo(2), reason: '这一笔应当走出过两块');
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects, mask: mask ? _local : null);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key}');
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

    test('整块的已提交覆盖率在手上：readyForNext 一直成立', () async {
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
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), '最后一帧');
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    });

    test('上一笔的覆盖率还在存回去时走出手上那一块：缓存里只差那一笔的块照样能用，不等它存完', () async {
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
          expect(n == 4 ? s.readyFor(p) : s.readyForNext(p), isTrue, reason: '前 $n 个点');
          a.screen.show(await s.update(p).timeout(const Duration(seconds: 20)));
          if (n == 80) break;
        }
        expect(gate.isCompleted, isFalse);
        expect(s.debugTipBlocks, 0);
        expectSame(await a.screen.pixels(), await cold(_into()(doc, stroke), 1, a.rects), '上一笔还在存回去');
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

    test('两个会话在同一层上同时要同一块：只画一次；先画的那个中途关了，另一个自己画', () async {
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
          expect(LiveSession.debugDrawingBlocks(ex), 1, reason: '后一个等前一个画完，不另画一遍');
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
            expectSame(await s.screen.pixels(), await cold(_into()(base, p), 1, s.rects, mask: mask), '前 $n 个点');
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

    test('「备好」（readyToStart）⇒ 第一次 update 就是真实结果：检查点、已提交的覆盖率有一样不在手上都不算备好', () async {
      for (final (name, docName, lod, whole) in [
        ('tile L1', 'locals', 1, false),
        ('基层 L2', 'locals', 2, true),
        ('旋转 + 拉直 + 裁剪，tile L0', 'crop', 0, false),
        // The local adjustment of this stroke has another brush component that subtracts; its
        // coverage in output space is a checkpoint too.
        ('全都有，tile L1', 'rich', 1, false),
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
              expect(s.readyToStart, isTrue, reason: '检查点、已提交的覆盖率都在（$name）');
              final o = await s.update(_prefix(stroke, 1));
              expect(o?.pending ?? false, isFalse, reason: '备好了，第一帧却是「没备好」（$name）');
              expect(s.realShown, isTrue, reason: name);
              expect(s.debugTipBlocks, 0, reason: '备好了，第一帧却在笔尖周围现备覆盖率（$name）');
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
              expect(s.readyToStart, isFalse, reason: '${kind.name} 不在缓存里：不算备好（$name）');
              expect((await s.update(_prefix(strokes[0], 1)))?.pending, isTrue, reason: name);
              await s.prepare(_prefix(strokes[0], 1));
              final o = await s.update(_prefix(strokes[0], 6));
              expect(o?.pending ?? false, isFalse, reason: '备完之后（$name）');
              final shown = _Screen(Map.of(screen.targets))..show(o);
              expectSame(
                await shown.pixels(),
                await cold(_into()(base, _prefix(strokes[0], 6)), lod, rects),
                '${kind.name} 现备之后的第一帧（$name）',
              );
              shown.overlay?.dispose();
            } finally {
              s.cancel();
            }
            // The checkpoints computed now are cached, so another session is ready at once.
            final again = await open();
            try {
              expect(again.readyToStart, isTrue, reason: '${kind.name} 备过之后（$name）');
            } finally {
              again.cancel();
            }
          }
          // The committed coverage is not in the cache.
          cache.clearKind(CacheKind.coverage);
          final s = await open();
          try {
            expect(s.readyToStart, isFalse, reason: '已提交的覆盖率不在缓存里：不算备好（$name）');
            expect((await s.update(_prefix(strokes[0], 1)))?.pending, isTrue, reason: name);
            await prewarm();
            expect(s.readyToStart, isTrue, reason: '备料画好之后（$name）');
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
              expect(one.readyToStart, isTrue, reason: '只有一个 tile 的目标（$name）');
              // The sample document has no geometry: output layer pixels × 2^lod are C.
              final k = (1 << lod).toDouble();
              final edge = strokeOf('s_edge', [Vec2((r.right - 2) * k, (r.top + r.height / 2) * k)], radius: 24);
              final o = await one.update(edge);
              expect(o?.pending ?? false, isFalse, reason: '笔尖伸到目标外面：备好了，第一帧却是「没备好」（$name）');
              expect(one.debugTipBlocks, 0, reason: name);
              final shown = _Screen({r: screen.targets[r]})..show(o);
              expectSame(await shown.pixels(), await cold(_into()(base, edge), lod, [r]), '笔尖伸到目标外面（$name）');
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

    test('落笔之前的备料（prepareAhead）：缺检查点的目标合成一批现算、放进缓存，备完算备好；之后每帧 ≡ 冷渲染，晋升照常', () async {
      for (final (name, docName, lod) in [('全都有，tile L1', 'rich', 1), ('旋转 + 拉直 + 裁剪，tile L0', 'crop', 0)]) {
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
        expect(rects.length, greaterThan(2), reason: '要有几个目标（$name）');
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
          expect(keys.any((k) => cache.contains(k.$1, k.$2)), isFalse, reason: '检查点都不在缓存里（$name）');
          final warps = ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0;
          final p = session.prepareAhead();
          expect(session.preparing, isTrue);
          expect(session.readyToStart, isFalse, reason: '还在备（$name）');
          expect(identical(session.prepareAhead(), p), isTrue, reason: '在备时不重复备');
          expect(identical(session.prepare(_prefix(stroke, 1)), p), isTrue, reason: '这时落笔：等的就是这一次（$name）');
          await p;
          expect(session.debugUnpinnedTargets, 0, reason: name);
          expect(session.readyToStart, isTrue, reason: '备完算备好（$name）');
          expect((ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0) - warps, rects.length, reason: '每个目标 warp 一次（$name）');
          expect(keys.every((k) => cache.contains(k.$1, k.$2)), isTrue, reason: '现算的检查点都进了缓存（$name）');
          expect(session.debugRunLeftovers, 0, reason: '备完之后执行状态里不留这一批的图（$name）');
          await session.prepareAhead();
          expect((ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0) - warps, rects.length, reason: '都在手上：不再备（$name）');
          // Ready, so the first frame is a real result. The checkpoints were computed as one batch,
          // and the picture still matches the cold render.
          for (final n in [1, 9, 24, 48]) {
            final o = await session.update(_prefix(stroke, n));
            expect(o?.pending ?? false, isFalse, reason: '前 $n 个点（$name）');
            screen.show(o);
            expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, n)), lod, rects), '前 $n 个点（$name）');
          }
          expect(session.debugPendingFrames, 0, reason: name);
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key}（$name）');
          }
          promo.dispose();
          // Another session takes the checkpoints from the cache without preparation.
          final again = await ex.beginLive(
            req(_into()(base, fin), lod),
            apply: _into(),
            targets: [for (final r in rects) LiveTarget(r)],
          );
          expect(again.debugUnpinnedTargets, 0, reason: '检查点在缓存里（$name）');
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
      test('上一笔的覆盖率还在存回去时开下一笔的会话（${whole ? '基层 L1' : 'tile L0'}）：不等它就备好，每帧 ≡ 冷渲染；'
          '存完之后换成画全的那一块', () async {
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
            expect(o?.pending ?? false, isFalse, reason: '$where，前 $n 个点：应当是真实结果');
            screen.show(o);
            expectSame(
              await screen.pixels(),
              await cold(_into()(on, _prefix(stroke, n)), lod, screen.targets.keys),
              '$where，前 $n 个点',
            );
          }
        }

        Future<void> sameAsFull(LiveSession s, String where) async {
          final c = await s.debugCompareWithFull();
          expect(c, isNotNull, reason: '$where：手头没有已提交的覆盖率');
          expect(c!.differing, 0, reason: '$where：手头的那一块 ${c.valid}（接上差着的笔画）与从头画的不同');
        }

        try {
          await showDoc(base);
          await ex.prewarmCoverage(req(base, lod), layer.tiles, _local);
          // First stroke: painted and released as usual, with storing held up.
          final s1 = _walk(91, Vec2(cx - 70, cy - 10), points: 40).copyWith(id: const NodeId('s_behind_1'));
          final a = await begin(base);
          expect(a.readyToStart, isTrue, reason: '第一笔：已提交的覆盖率备过');
          expect(a.debugBaseBehind, 0);
          await frames(a, base, s1, const [1, 20, 40], '第一笔');
          final f1 = _committed(s1);
          final promo1 = await a.commit(f1);
          final stored1 = promo1.coverageStored;
          promo1.dispose();
          final d1 = _into()(base, f1);
          await showDoc(d1);

          // Session for the second stroke: the cache has only the block without the first stroke.
          final s2 = _walk(92, Vec2(cx - 20, cy + 15), points: 40).copyWith(id: const NodeId('s_behind_2'));
          final b = await begin(d1);
          expect(stores, 1, reason: '第一笔存回去的那一段应当停在测试的闸上');
          expect(b.readyToStart, isTrue, reason: '上一笔的覆盖率还在存回去：下一笔应当不等它就备好');
          expect(b.debugBaseBehind, 1, reason: '手头的那一块差着上一笔');
          await sameAsFull(b, '第二笔落笔前');
          await frames(b, d1, s2, const [1, 15], '第二笔（上一笔还在存）');
          // The last stroke is stored while this one is being painted, which keeps using the block
          // at hand.
          gates[0].complete();
          await stored1;
          expect(b.debugBaseBehind, 1);
          await frames(b, d1, s2, const [28, 40], '第二笔（上一笔存完之后）');
          expect(b.debugPendingFrames, 0);
          expect(b.debugTipBlocks, 0, reason: '第二笔不该现备覆盖率');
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
          expect(c.readyToStart, isTrue, reason: '第二笔的覆盖率还在存回去：第三笔应当不等它就备好');
          expect(c.debugBaseBehind, 1);
          gates[1].complete();
          await stored2;
          expect(c.readyToStart, isTrue);
          expect(c.debugBaseBehind, 0, reason: '存完之后、落笔之前应当换成画全的那一块');
          await sameAsFull(c, '两笔存回去之后');
          final s3 = _walk(93, Vec2(cx - 50, cy + 5), points: 24).copyWith(id: const NodeId('s_behind_3'));
          await frames(c, d2, s3, const [1, 24], '第三笔');
          expect(c.debugTipBlocks, 0, reason: '第三笔不该现备覆盖率');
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

  group('恢复历史画面：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中；快照的画面是会话拿着的检查点', () {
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
      expect([zero, mid, one], everyElement(greaterThan(50)), reason: '蒙版里 0 / 中间值 / 1 的像素数');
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
            expect(ex.debugSnapshotRuns, runs, reason: '第 $frame 帧建了子执行状态');
            expect(ex.debugSnapshotRects, rects, reason: '第 $frame 帧算了快照的画面');
          }
          runs = ex.debugSnapshotRuns;
          rects = ex.debugSnapshotRects;
        },
      );
    }

    test('只差调色的快照，tile，L0：画进恢复历史画面的蒙版', () async {
      final hook = noSubGraph();
      final r = await scenario(
        '只差调色',
        base: doc('a'),
        stroke: _walk(3, Vec2(cx + 40, cy - 30)),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
      expect(r.frames, greaterThan(10));
    }, timeout: twenty);

    test('快照带降噪，只有基层，L1：擦', () async {
      final hook = noSubGraph();
      await scenario(
        '带降噪',
        base: doc('b'),
        stroke: _walk(5, Vec2(cx - 120, cy - 40), mode: StrokeMode.erase, radius: 18),
        lod: 1,
        whole: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('快照少一笔仿制和一笔画笔，拉直 + 锐化，tile，L0', () async {
      final hook = noSubGraph();
      await scenario(
        '少两笔',
        base: doc('c', geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 2)), sharpen: 60),
        stroke: _walk(8, Vec2(cx + 150, cy + 80), radius: 16),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('快照里还有恢复历史画面，tile，L1', () async {
      final hook = noSubGraph();
      await scenario(
        '嵌套',
        base: doc('a', nested: true),
        stroke: _walk(9, Vec2(cx - 40, cy + 70)),
        lod: 1,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    for (final prepared in [false, true]) {
      test('这一笔新建恢复历史画面的局部调整、把快照一起写进文档：${prepared ? '底图落笔前备好' : '第一帧整块重画'}，之后照常', () async {
        final snap = snapshot('c');
        final hook = noSubGraph();
        var full = 0;
        await scenario(
          '新建',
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
            expect(s.debugPatches, greaterThan(10), reason: '第一帧之后是补丁');
          },
        );
      }, timeout: twenty);
    }

    for (final whole in [false, true]) {
      test('带恢复历史画面的文档里画参数画笔（${whole ? '只有基层、快照的画面按格子算' : 'tile'}）', () async {
        if (whole) {
          DocRenderExecutor.debugHistoryCropCell = 64;
          DocRenderExecutor.debugSplitSnapshot = true;
        }
        final hook = noSubGraph();
        await scenario(
          '参数画笔',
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

    test('带恢复历史画面的文档里画仿制', () async {
      final hook = noSubGraph();
      await scenario(
        '仿制',
        base: doc('a'),
        stroke: _walk(15, Vec2(cx - 140, cy - 30), radius: 14, points: 60),
        lod: 0,
        apply: _clone(const Vec2(90, -40)),
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('带恢复历史画面的文档里画修复', () async {
      final hook = noSubGraph();
      await scenario(
        '修复',
        base: doc('a'),
        stroke: _walk(36, Vec2(cx - 140, cy - 30), radius: 14, points: 60),
        lod: 0,
        apply: _heal(const Vec2(90, -40)),
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('带恢复历史画面的文档里画历史记录画笔，两样用同一个快照', () async {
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
        reason: '这一笔应当看得出来',
      );
      final hook = noSubGraph();
      await scenario(
        '历史记录画笔',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('蒙版是画笔和明亮度范围相交：画它前面的参数画笔，tile，L0', () async {
      final base = doc('a', range: true);
      final stroke = _walk(31, Vec2(cx - 130, cy - 50), radius: 20);
      await expectRanged(_into(param, paramComp)(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        '明亮度范围，参数画笔',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: _into(param, paramComp),
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('蒙版是画笔和明亮度范围相交：画仿制，蒙版每帧跟着变，只有基层，L1', () async {
      DocRenderExecutor.debugHistoryCropCell = 64;
      DocRenderExecutor.debugSplitSnapshot = true;
      final base = doc('c', range: true);
      final put = _clone(const Vec2(170, 90));
      final stroke = _walk(32, Vec2(cx - 140, cy - 40), radius: 18, points: 60);
      final after = put(base, stroke);
      await expectRanged(after, 1);
      final before = await maskOf(base, 1), then = await maskOf(after, 1);
      expect([for (var i = 0; i < then.length; i++) if (then[i] != before[i]) i].length, greaterThan(100),
          reason: '这一笔应当改了蒙版');
      final hook = noSubGraph();
      await scenario(
        '明亮度范围，仿制',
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

    test('蒙版是画笔和明亮度范围相交：画进它自己，tile，L0', () async {
      final base = doc('b', range: true);
      final stroke = _walk(33, Vec2(cx + 40, cy - 30), radius: 18);
      await expectRanged(_into()(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        '明亮度范围，画进自己',
        base: base,
        stroke: stroke,
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('蒙版多到要分组折叠（相减的画笔、第四张覆盖率、明亮度范围在第一组）：画进它自己，tile，L0', () async {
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
        '分组折叠',
        base: base,
        stroke: _walk(38, Vec2(cx + 10, cy - 40), radius: 24),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('涂抹中视口变了：另开的会话从缓存取快照的画面、接着出，每一段 ≡ 冷渲染', () async {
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
        expectSame(await shown.pixels(), await cold(put(base, _prefix(stroke, to)), lod, shown.targets.keys), '到第 $to 个点');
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

    test('反相：画仿制，没有画笔的 tile 也读快照的画面，tile，L0', () async {
      // Cells smaller than a tile, so that the bounds are found by cells.
      DocRenderExecutor.debugHistoryCropCell = 32;
      final base = doc('a', invert: true);
      final put = _clone(const Vec2(90, -40));
      final stroke = _walk(34, Vec2(cx - 140, cy - 30), radius: 14, points: 60);
      await expectInverted(put(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        '反相，仿制',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('反相：画进它自己，只有基层，L1', () async {
      final base = doc('c', invert: true);
      final stroke = _walk(35, Vec2(cx + 40, cy + 20), radius: 20);
      await expectInverted(_into()(base, stroke), 1);
      final hook = noSubGraph();
      await scenario(
        '反相，画进自己',
        base: base,
        stroke: stroke,
        lod: 1,
        whole: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('快照的画面不在手上时不算备好；备好之后留在缓存里，重开的会话只从缓存取', () async {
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
        expect(DocRenderExecutor.debugLiveRuns, running, reason: '备好了等落笔的会话（连同它的子执行状态）不算在进行的渲染');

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
            '备好之后画的一笔',
          );
        } finally {
          screen.dispose();
        }
        expect(ex.debugSnapshotRuns, runs);
        expect(ex.debugSnapshotRects, before);
        session.cancel();

        again = await ex.beginLive(req(base, 0), apply: _into(), targets: [for (final t in targets) LiveTarget(t.rect)]);
        expect(again.debugUnpinnedTargets, 0, reason: '重开的会话只从缓存取');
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

    test('松手补帧正在备检查点时又叫了 prepareAhead：等同一次，每样只算一遍', () async {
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
          expect(session.debugUnpinnedTargets, layer.tiles.length, reason: '前提：检查点都还没备');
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
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key} ≡ 冷渲染');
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
      expect(twice.preparing, isTrue, reason: '补帧的备料应当算作正在备');
      expect(twice.runs, once.runs);
      expect(twice.rects, once.rects);
      expect(twice.strokes, once.strokes);
      expect(DocRenderExecutor.debugLiveSessions, 0);
    }, timeout: twenty);

    test('松手补帧的备料出错：错从 commit 出来，等同一次的 prepareAhead 不带错', () async {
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
          throw StateError('备料出错');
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

    test('键的计算器按矩形记的备忘不随帧数长', () async {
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
        expect(sizes[1], sizes[0], reason: '第 10 帧和第 40 帧之后');
        expect(sizes[2], sizes[0], reason: '第 10 帧和第 80 帧之后');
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

    for (final (name, apply) in [('参数画笔', _into(param, paramComp)), ('仿制', _clone(const Vec2(150, 90)))]) {
      test('大笔画$name，补丁宽过两格：备忘不随帧数长，别的恢复历史画面每帧只多裁快照的那一个 pass', () async {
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
        expect(h.memo, everyElement(h.memo.first), reason: '第 10、40、80 帧之后');
        final q = await eightyFrames(other, apply, stroke);
        expect(q.memo, everyElement(q.memo.first));
        expect([for (var i = 1; i < 80; i++) h.passes[i] - q.passes[i]], everyElement(1));
      }, timeout: twenty);
    }

    test('快照的调色用了 LUT 文件，当前文档没有：晋升的键对得上', () async {
      final lut = await TestLut.create();
      final hook = noSubGraph();
      await scenario(
        '带 LUT 的快照',
        base: doc('a').withSnapshot(hist, withLut(lut)),
        stroke: _walk(17, Vec2(cx + 40, cy - 30)),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
      expect(lut.loaded, isTrue, reason: '没有装上这个 LUT');
    }, timeout: twenty);

    test('会话开出来之后、快照的画面还没算的时候，快照用的 LUT 文件换了内容：这一笔不晋升，之后的渲染 ≡ 冷渲染', () async {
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
          expect(ex.debugSnapshotRects, greaterThan(computed), reason: '前提：快照的画面是会话开着的时候算的');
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
          expectSame(got, await cold(committed, 0, rects), change ? '换了内容' : '没有换');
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

  test('透视文档的 PerspectiveParams 在样例里（核对用到的几何确实不是恒等）', () {
    expect(docs['perspective']!.geometry.perspective, isNot(PerspectiveParams.identity));
    expect(docs['crop']!.chain.resamples, isTrue);
    expect(docs['lens']!.chain.resamples, isTrue);
  });
}
