// Auto Mask (brush components with a color gate) at the document level, through the paths of the
// product. Also in the mask group of the device suite.
// - Tiles match the whole image, cached matches cold (after changing the tolerance, a painted
//   stroke or the canonical layer), and export matches preview. An export reads the layer of the
//   reference colors only once.
// - The gate can only shrink a mask; components with empty coverage.
// - When a retouch changes the canonical layer, the mask changes only at the changed pixels and on
//   the segments whose reference color changed. Changing the tolerance recomputes only this
//   component.
// - Between LODs, pixels differ by ≥ 0.1 only in the column that straddles a color edge on the
//   coarser level.
// - Every document can open a live session.
// - The layer of the reference colors is read back only once. The edge strength does not affect the
//   picture, and documents without Auto Mask do not read that layer.
// - Wide-range photos: guide and reference colors are narrowed to 8 bits first, so the mask matches
//   that of the narrowed photo.
//
// Each test prints a line `AUTOMASKDOC|{json}`.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/render/raster/stroke_gate.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/wide_samples.dart';

Future<ui.Image> _toImage(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void _say(Map<String, Object?> m) {
  // ignore: avoid_print
  print('AUTOMASKDOC|${jsonEncode(m)}');
}

/// Three rows of synthetic edges, 360 px high each: a step (dark 60 / bright 190), a gradient 60 px
/// wide, and one with texture on the left. The edge is at [edgeX].
Uint8List _rows(int edgeX, int w, int h) {
  final rnd = math.Random(7);
  final src = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    final row = y ~/ 360;
    for (var x = 0; x < w; x++) {
      double v;
      if (row == 0) {
        v = x < edgeX ? 60 : 190;
      } else if (row == 1) {
        v = 60 + 130 * ((x - (edgeX - 30)) / 60).clamp(0.0, 1.0);
      } else {
        v = x < edgeX ? 70 + 35 * math.sin(x / 3.1) * math.cos(y / 4.3) + rnd.nextInt(31) - 15 : 185;
      }
      final i = (y * w + x) * 4;
      src[i] = src[i + 1] = src[i + 2] = (v + rnd.nextInt(5) - 2).round().clamp(0, 255);
      src[i + 3] = 255;
    }
  }
  return src;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  setUpAll(() async => shaders = await loadShaderRegistry());

  const kW = 640, kH = 480;
  const cx = kW / 2, cy = kH / 2;
  const local = NodeId('l_gate');
  final info = sourceOf(kW, kH);
  late ui.Image image;
  late CanonicalSource source;

  setUpAll(() async {
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, info);
  });
  tearDownAll(() => image.dispose());
  setUp(() {
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 64;
  });
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    Exporter.debugBlockEdge = null;
  });

  const refine = EdgeRefine(tolerance: 0.15, edgeStrength: 0.8);
  BrushComponent brush({EdgeRefine? refine = refine, bool more = false}) => BrushComponent(
    id: const NodeId('c_gate'),
    strokes: [
      strokeOf('s1', const [Vec2(cx - 200, cy - 40), Vec2(cx - 30, cy - 80), Vec2(cx + 150, cy - 20)], radius: 42, hardness: 0.5),
      strokeOf('s2', const [Vec2(cx - 80, cy + 20), Vec2(cx - 80, cy - 70)], radius: 12, mode: StrokeMode.erase),
      // Reaches outside the layer, where points take the edge texel.
      strokeOf('s4', const [Vec2(kW - 70, kH - 60), Vec2(kW + 30, kH + 10)], radius: 26, hardness: 0.6, flow: 0.4),
      if (more) strokeOf('s3', const [Vec2(cx + 40, cy + 100), Vec2(cx + 200, cy + 130)], radius: 28, hardness: 0.8),
    ],
    refine: refine,
  );
  final plain = BrushComponent(
    id: const NodeId('c_plain'),
    strokes: [strokeOf('p1', const [Vec2(cx - 250, cy + 150), Vec2(cx - 120, cy + 170)], radius: 30, hardness: 0.7)],
  );
  LocalAdjustment second({double tolerance = 0.05}) => localOf('l_two', [
    BrushComponent(
      id: const NodeId('c_two'),
      strokes: [strokeOf('t1', const [Vec2(cx + 100, cy + 60), Vec2(cx + 230, cy + 150)], radius: 36, hardness: 0.3)],
      refine: EdgeRefine(tolerance: tolerance, edgeStrength: 1),
    ),
  ], {'exposure': -0.8});
  EditDocument docOf(
    List<MaskComponent> comps, {
    DocumentGeometry geometry = DocumentGeometry.identity,
    RetouchStack retouch = RetouchStack.empty,
    DevelopParams develop = const DevelopParams(exposure: 0.2),
    List<LocalAdjustment> others = const [],
  }) => EditDocument(
    source: info,
    develop: develop,
    geometry: geometry,
    retouch: retouch,
    locals: [localOf(local.value, comps, {'exposure': 1.0, 'saturation': -40}), ...others],
  );
  RetouchStack cloneAt(Vec2 a, Vec2 b, {Vec2 offset = const Vec2(150, 110), double radius = 20}) => RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r_one'),
        strokes: [
          RetouchStroke(
            stroke: strokeOf('s_clone', [a, b], radius: radius, hardness: 0.7),
            toolId: 'clone',
            toolVersion: 1,
            data: OffsetToolData(offset),
          ),
        ],
      ),
    ],
  );
  // Covers the second segment of s1, far from its points.
  final cloneOnBrush = cloneAt(const Vec2(cx + 60, cy - 60), const Vec2(cx + 110, cy - 30));
  const geo = DocumentGeometry(
    orient: OrientGeometry(quarterTurns: 1, straighten: 3),
    crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
  );
  Map<String, EditDocument> docs() => {
    'one component': docOf([brush()]),
    'combination': docOf(
      [
        brush(),
        plain,
        const LinearGradientComponent(id: NodeId('c_lin'), op: MaskOp.subtract, start: Vec2(cx, kH * 0.9), end: Vec2(cx, kH * 0.6)),
      ],
      others: [second()],
    ),
    'geometry': docOf([brush(), plain], geometry: geo),
    'retouch and denoise': docOf([brush()], retouch: cloneOnBrush, develop: const DevelopParams(exposure: 0.2, denoiseLuma: 40, sharpenAmount: 40)),
  };

  DocRenderRequest req(EditDocument d, DocPurpose purpose, int lod, {CanonicalSource? from}) => DocRenderRequest(
    document: d,
    purpose: purpose,
    maskLocal: purpose == DocPurpose.maskView ? local : null,
    source: from ?? source,
    outputLod: lod,
  );

  Future<(Uint8List, int)> whole(EditDocument d, DocPurpose purpose, int lod, {DocRenderExecutor? ex, CanonicalSource? from}) async {
    final r = await (ex ?? DocRenderExecutor(shaders)).render(req(d, purpose, lod, from: from));
    try {
      return (await _bytes(r.image), r.image.width);
    } finally {
      r.dispose();
    }
  }

  Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument d, DocPurpose purpose, int lod) async {
    final layer = DocRenderExecutor.outputLayer(d, purpose, lod);
    final images = <TileId, ui.Image>{};
    try {
      await ex.renderTiles(req(d, purpose, lod), layer.tiles, (id, img) => images[id] = img);
      return {for (final e in images.entries) e.key: await _bytes(e.value)};
    } finally {
      for (final img in images.values) {
        img.dispose();
      }
    }
  }

  test('tiles match the whole image (effect and mask view; L0, L1)', () async {
    for (final e in docs().entries) {
      for (final lod in [0, 1]) {
        for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
          final layer = DocRenderExecutor.outputLayer(e.value, purpose, lod);
          expect(layer.isSingle, isFalse);
          final (wb, ww) = await whole(e.value, purpose, lod);
          final t = await tiles(DocRenderExecutor(shaders), e.value, purpose, lod);
          expect(t.length, layer.tiles.length);
          var differing = 0;
          String? first;
          for (final te in t.entries) {
            final rect = layer.rectOf(te.key);
            for (var y = 0; y < rect.height; y++) {
              for (var x = 0; x < rect.width; x++) {
                final a = ((rect.top + y) * ww + rect.left + x) * 4, b = (y * rect.width + x) * 4;
                if (wb[a] != te.value[b] || wb[a + 1] != te.value[b + 1] || wb[a + 2] != te.value[b + 2] || wb[a + 3] != te.value[b + 3]) {
                  differing++;
                  first ??= '${te.key} at (${rect.left + x}, ${rect.top + y}) in the layer';
                }
              }
            }
          }
          expect(differing, 0, reason: '${e.key} L$lod ${purpose.name}: $differing pixels differ, first at $first');
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('cached matches cold: rendering again, changing the tolerance, turning it off, adding a stroke, editing a painted stroke, a retouch that changes the canonical layer, reverting', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    BrushComponent edited(Stroke Function(Stroke s) f) {
      final c = brush();
      return c.replaceStroke(c.strokes.first.id, f(c.strokes.first));
    }

    final steps = <(String, EditDocument)>[
      ('first', docOf([brush(), plain])),
      ('again', docOf([brush(), plain])),
      ('change tolerance', docOf([brush(refine: const EdgeRefine(tolerance: 0.4, edgeStrength: 0.8)), plain])),
      ('turn off', docOf([brush(refine: null), plain])),
      ('turn on again', docOf([brush(), plain])),
      ('add a stroke', docOf([brush(more: true), plain])),
      ('resize the first stroke', docOf([edited((s) => s.copyWith(radius: 58)), plain])),
      ('then change hardness and flow', docOf([edited((s) => s.copyWith(radius: 58, hardness: 0.9, flow: 0.35)), plain])),
      ('delete the first stroke', docOf([brush().removeStroke(const NodeId('s1')), plain])),
      ('add it back', docOf([brush(more: true), plain])),
      ('retouch changes the canonical layer', docOf([brush(more: true), plain], retouch: cloneOnBrush)),
      ('denoise', docOf([brush(more: true), plain], retouch: cloneOnBrush, develop: const DevelopParams(exposure: 0.2, denoiseLuma: 40))),
      ('revert', docOf([brush(), plain])),
    ];
    for (final lod in [0, 1]) {
      for (final (step, d) in steps) {
        for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
          final warm = await tiles(ex, d, purpose, lod);
          final cold = await tiles(DocRenderExecutor(shaders), d, purpose, lod);
          expect(warm.keys.toSet(), cold.keys.toSet());
          for (final id in cold.keys) {
            expect(warm[id], cold[id], reason: 'L$lod $step ${purpose.name}: cached $id differs from the cold render');
          }
        }
      }
    }
    // Same for the whole image, the path of the base in the fit view.
    for (final (step, d) in steps) {
      final (warm, _) = await whole(d, DocPurpose.viewport, 1, ex: ex);
      final (cold, _) = await whole(d, DocPurpose.viewport, 1);
      expect(warm, cold, reason: 'whole image $step: cached differs from the cold render');
    }
    // Same for a transient request, which denoises differently.
    final d = docOf([brush(more: true), plain], develop: const DevelopParams(exposure: 0.2, denoiseLuma: 40));
    Future<Uint8List> transient(DocRenderExecutor e) async {
      final r = await e.render(
        DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: source, outputLod: 1, transient: true),
      );
      try {
        return await _bytes(r.image);
      } finally {
        r.dispose();
      }
    }

    expect(await transient(ex), await transient(DocRenderExecutor(shaders)), reason: 'transient: cached differs from the cold render');
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('export matches preview (block by block against the whole-image preview; L0, L1)', () async {
    for (final e in docs().entries) {
      for (final lod in [0, 1]) {
        Exporter.debugBlockEdge = 200 >> lod;
        final (vb, vw) = await whole(e.value, DocPurpose.viewport, lod);
        final out = await Exporter.renderPixels(shaders: shaders, document: e.value, source: source, debugOutputLod: lod);
        try {
          expect(out.pixels.width, vw);
          final eb = out.pixels.bytes;
          var differing = 0;
          for (var i = 0; i < vb.length; i++) {
            if (vb[i] != eb[i]) differing++;
          }
          expect(differing, 0, reason: '${e.key} L$lod: export and preview differ in $differing bytes');
        } finally {
          out.pixels.dispose();
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('an export that decodes its own source has other keys than the preview, reads the layer of the reference colors once however many blocks there are, and gives the same result', () async {
    const w = 1400, h = 1050;
    final big = sourceOf(w, h);
    final shown = await photoLikeSource(w, h);
    final decoded = await sourcePixelsOf(shown);
    addTearDown(() {
      shown.dispose();
      decoded.release();
    });
    final preview = CanonicalSource(shown, big), exported = CanonicalSource.fromPixels(decoded, big);
    final level = DocRenderExecutor.levelFrame(big, autoMaskRefLevel(w, h));
    expect(level.width, lessThan(w), reason: 'denoises at full size, then downsamples');
    expect(
      DocRenderExecutor.sourceKeyFor(exported, level.width, level.height),
      isNot(DocRenderExecutor.sourceKeyFor(preview, level.width, level.height)),
    );
    final d = docOf(
      [brush()],
      retouch: cloneOnBrush,
      develop: const DevelopParams(exposure: 0.2, denoiseLuma: 40, sharpenAmount: 40),
      others: [second()],
    ).copyWith(source: big);
    final points = [for (final l in d.locals) ...l.components].whereType<BrushComponent>().expand((b) => b.strokes);
    final (want, stride) = await whole(d, DocPurpose.viewport, 0, from: preview);
    final ex = DocRenderExecutor(shaders);
    var blocks = 0;
    await ex.renderRegions(
      DocRenderRequest(document: d, purpose: DocPurpose.export, source: exported),
      [for (final b in TileLayer.output(d.chain.outputSize, 0).blocks(400)) [b]],
      (rect, image) async {
        blocks++;
        final got = await _bytes(image);
        for (var y = 0; y < rect.height; y++) {
          final from = ((rect.top + y) * stride + rect.left) * 4, len = rect.width * 4;
          expect(
            Uint8List.sublistView(got, y * len, (y + 1) * len),
            Uint8List.sublistView(want, from, from + len),
            reason: '$rect row $y',
          );
        }
      },
    );
    expect(blocks, greaterThan(4));
    expect(ex.debugRefLevelReads, 1);
    expect(ex.debugRefPoints, points.fold<int>(0, (n, s) => n + s.points.length));
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('the gate only shrinks the mask of a component that paints, and a component with only erase strokes (empty coverage) equals no component', () async {
    // Erase strokes pass the gate too and then erase less, so compare painting strokes only.
    BrushComponent paints(EdgeRefine? r) => BrushComponent(
      id: const NodeId('c_gate'),
      strokes: [for (final s in brush().strokes) if (s.mode == StrokeMode.paint) s],
      refine: r,
    );
    final (on, _) = await whole(docOf([paints(refine)]), DocPurpose.maskView, 0);
    final (off, _) = await whole(docOf([paints(null)]), DocPurpose.maskView, 0);
    var smaller = 0, larger = 0;
    for (var i = 3; i < on.length; i += 4) {
      if (on[i] < off[i]) smaller++;
      if (on[i] > off[i]) larger++;
    }
    _say({'t': 'gate', 'smaller': smaller, 'larger': larger});
    expect(smaller, greaterThan(2000));
    expect(larger, 0);

    final empty = BrushComponent(
      id: const NodeId('c_empty'),
      strokes: [strokeOf('e1', const [Vec2(cx, cy), Vec2(cx + 80, cy + 40)], radius: 40, mode: StrokeMode.erase)],
      refine: refine,
    );
    for (final purpose in [DocPurpose.viewport, DocPurpose.maskView]) {
      final (a, _) = await whole(docOf([plain, empty]), purpose, 0);
      final (b, _) = await whole(docOf([plain]), purpose, 0);
      expect(a, b, reason: '${purpose.name}: a gated component with empty coverage must not change the picture');
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('when a retouch changes the canonical layer, the mask changes only at the changed pixels and on the segments whose reference color changed; a distant retouch does not recompute the coverage', () async {
    final base = docOf([brush()]);
    final near = docOf([brush()], retouch: cloneOnBrush);
    // Covers the middle point of s1, which changes the reference colors of the segments on both
    // sides.
    final onPoint = docOf(
      [brush()],
      retouch: cloneAt(const Vec2(cx - 36, cy - 82), const Vec2(cx - 24, cy - 78), offset: const Vec2(60, 170), radius: 14),
    );
    final far = docOf(
      [brush()],
      retouch: cloneAt(const Vec2(30, kH - 20), const Vec2(60, kH - 15), offset: const Vec2(100, -150), radius: 10),
    );
    final (m0, w) = await whole(base, DocPurpose.maskView, 0);
    final (m1, _) = await whole(near, DocPurpose.maskView, 0);
    final (m2, _) = await whole(far, DocPurpose.maskView, 0);
    final (m3, _) = await whole(onPoint, DocPurpose.maskView, 0);

    /// Number of pixels of [m] that differ from m0, inside and outside [box].
    (int, int) changed(Uint8List m, TileRect box) {
      var inside = 0, outside = 0;
      for (var i = 0; i < m0.length; i += 4) {
        if (m0[i + 3] == m[i + 3] && m0[i] == m[i]) continue;
        final x = (i ~/ 4) % w, y = (i ~/ 4) ~/ w;
        if (x >= box.left && x < box.right && y >= box.top && y < box.bottom) {
          inside++;
        } else {
          outside++;
        }
      }
      return (inside, outside);
    }

    // Area the clone writes: the bounds of its stroke, expanded by the radius and the antialiased
    // edge.
    const reach = 20 + 2;
    final nearBox = TileRect((cx + 60).floor() - reach, (cy - 60).floor() - reach, (cx + 110).ceil() + reach, (cy - 30).ceil() + reach);
    final (nearIn, nearOut) = changed(m1, nearBox);
    // Area s1 paints: the bounds of its points, expanded by the radius and the antialiased edge.
    const r1 = 42 + 2;
    final s1Box = TileRect((cx - 200).floor() - r1, (cy - 80).floor() - r1, (cx + 150).ceil() + r1, (cy - 20).ceil() + r1);
    final pointBox = TileRect((cx - 36).floor() - 16, (cy - 82).floor() - 16, (cx - 24).ceil() + 16, (cy - 78).ceil() + 16);
    final (pointIn, pointOut) = changed(m3, s1Box);
    final (pointNear, pointAway) = changed(m3, pointBox);
    _say({
      't': 'retouch',
      'nearInside': nearIn,
      'nearOutside': nearOut,
      'onPointInsideStroke': pointIn,
      'onPointOutsideStroke': pointOut,
      'onPointInsideClone': pointNear,
      'onPointAwayFromClone': pointAway,
    });
    expect(nearIn, greaterThan(0), reason: 'the canonical layer changed, so the gate changes');
    expect(nearOut, 0, reason: 'pixels the clone does not write must not change while the reference colors stay the same');
    expect(pointOut, 0, reason: 'nothing outside the stroke whose reference color changed may change');
    expect(pointAway, greaterThan(0), reason: 'with a changed reference color, the gate of those two segments also changes at pixels the clone does not write');
    expect(m2, m0, reason: 'a clone far from the brush must not change the mask');

    // With the cache: a distant clone does not recompute the component's coverage. A clone on the
    // brush recomputes only the tiles it touches, which are rasterized again.
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    await tiles(ex, base, DocPurpose.viewport, 0);
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
    final before = Map.of(ex.debugNodeRuns);
    final drawn = ex.debugStrokesDrawn;
    await tiles(ex, far, DocPurpose.viewport, 0);
    expect((ex.debugNodeRuns[DocNodeKind.coverageWarp] ?? 0) - (before[DocNodeKind.coverageWarp] ?? 0), 0, reason: "distant clone: the component's coverage must not be recomputed");
    expect(ex.debugStrokesDrawn, drawn);
    await tiles(ex, near, DocPurpose.viewport, 0);
    final rewarped = (ex.debugNodeRuns[DocNodeKind.coverageWarp] ?? 0) - (before[DocNodeKind.coverageWarp] ?? 0);
    _say({'t': 'retouch', 'tiles': layer.tiles.length, 'rewarped': rewarped, 'strokesRedrawn': ex.debugStrokesDrawn - drawn});
    expect(rewarped, inInclusiveRange(1, layer.tiles.length - 1));
    expect(ex.debugStrokesDrawn, greaterThan(drawn), reason: 'changed places of the canonical layer must be rasterized again');
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('changing the tolerance recomputes only this component: the coverage of others and the key of the warped image stay, and the result matches the cold render', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    final a = docOf([brush(), plain], others: [second()]);
    final b = docOf([brush(refine: const EdgeRefine(tolerance: 0.3, edgeStrength: 0.8)), plain], others: [second()]);
    final ka = ex.debugKeys(req(a, DocPurpose.viewport, 0)), kb = ex.debugKeys(req(b, DocPurpose.viewport, 0));
    expect(ka.keys.toSet(), kb.keys.toSet());
    var own = 0;
    for (final name in ka.keys) {
      if (name.startsWith('covO:') && name.contains(':c_gate:')) {
        if (ka[name] != kb[name]) own++;
      } else if (name.startsWith('covO:') || name.startsWith('warped:')) {
        expect(kb[name], ka[name], reason: '$name must not change');
      }
    }
    expect(own, greaterThan(0));
    // The strength is not used, so the keys stay the same.
    final c = docOf([brush(refine: const EdgeRefine(tolerance: 0.15, edgeStrength: 0.2)), plain], others: [second()]);
    final kc = ex.debugKeys(req(c, DocPurpose.viewport, 0));
    for (final name in ka.keys) {
      if (name.startsWith('covO:') || name.startsWith('final:')) expect(kc[name], ka[name], reason: '$name: the strength must not be part of the key');
    }

    await tiles(ex, a, DocPurpose.viewport, 0);
    final before = Map.of(ex.debugNodeRuns);
    final drawn = ex.debugStrokesDrawn;
    final warm = await tiles(ex, b, DocPurpose.viewport, 0);
    expect((ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0) - (before[DocNodeKind.geometryWarp] ?? 0), 0, reason: 'the warped image should hit the cache');
    _say({'t': 'tolerance', 'keysChanged': own, 'strokesRedrawn': ex.debugStrokesDrawn - drawn});
    // Only the three strokes of c_gate are drawn again, for one region.
    expect(ex.debugStrokesDrawn - drawn, inInclusiveRange(1, 3));
    final cold = await tiles(DocRenderExecutor(shaders), b, DocPurpose.viewport, 0);
    for (final id in cold.keys) {
      expect(warm[id], cold[id], reason: '$id');
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  group('different LODs', () {
    const w = 1536, h = 1080;
    for (final edgeX in [768, 770]) {
      test('edge at x = $edgeX: against the 4×4 average of L0, level 2 differs by ≥ 0.1 only in the column that straddles the color edge', () async {
        final img = await _toImage(_rows(edgeX, w, h), w, h);
        final src = CanonicalSource(img, sourceOf(w, h));
        try {
          final d = EditDocument(
            source: sourceOf(w, h),
            locals: [
              localOf(local.value, [
                BrushComponent(
                  id: const NodeId('c_gate'),
                  strokes: [
                    for (var row = 0; row < 3; row++)
                      strokeOf('e$row', [Vec2(783, row * 360 + 70.0), Vec2(783, row * 360 + 290.0)], radius: 48, hardness: 0.7),
                  ],
                  refine: refine,
                ),
              ], {'exposure': 1.0}),
            ],
          );
          final (a, wa) = await whole(d, DocPurpose.maskView, 0, from: src);
          final (b, wb) = await whole(d, DocPurpose.maskView, 2, from: src);
          expect(wa, w);
          expect(wb, w ~/ 4);
          for (var row = 0; row < 3; row++) {
            var maxD = 0.0, over = 0, elsewhere = 0, covered = 0;
            for (var y = row * 90; y < (row + 1) * 90; y++) {
              for (var x = 160; x < 224; x++) {
                var sum = 0;
                for (var dy = 0; dy < 4; dy++) {
                  for (var dx = 0; dx < 4; dx++) {
                    sum += a[((4 * y + dy) * wa + 4 * x + dx) * 4 + 3];
                  }
                }
                final fine = sum / 16, coarse = b[(y * wb + x) * 4 + 3];
                if (coarse > 128) covered++;
                final dd = (fine - coarse).abs() / 255;
                maxD = math.max(maxD, dd);
                if (dd >= 0.1) {
                  over++;
                  if (!(edgeX % 4 != 0 && x == edgeX ~/ 4)) elsewhere++;
                }
              }
            }
            _say({'t': 'lod', 'edgeX': edgeX, 'row': row, 'max': double.parse(maxD.toStringAsFixed(4)), 'over0.1': over, 'outsideEdgeColumn': elsewhere, 'covered': covered});
            expect(covered, greaterThan(200), reason: 'row $row: the bright side should be covered');
            expect(elsewhere, 0, reason: 'row $row: $elsewhere pixels differ by ≥ 0.1 outside the edge column (largest difference $maxD)');
          }
        } finally {
          img.dispose();
        }
      }, timeout: const Timeout(Duration(minutes: 20)));
    }
  });

  test('live session: opens for a gated component, for another component and for a retouch stroke', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    final both = docOf([brush(), plain], retouch: cloneOnBrush);
    final layer = DocRenderExecutor.outputLayer(both, DocPurpose.viewport, 0);
    final targets = [LiveTarget(layer.bounds)];
    final intoGated = placeInto(local, const NodeId('c_gate')).apply;
    final intoPlain = placeInto(local, const NodeId('c_plain')).apply;
    final clone = placeClone(const Vec2(60, 40)).apply;

    for (final apply in [intoGated, intoPlain, clone]) {
      expect(DocRenderExecutor.liveUnsupported(both, apply), isNull);
      final session = await ex.beginLive(req(both, DocPurpose.viewport, 0), apply: apply, targets: targets);
      expect(session.affects, isTrue);
      session.cancel();
      expect(DocRenderExecutor.debugLiveSessions, 0);
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('layer of the reference colors: read back once while its content stays the same, and again after a retouch changes it', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    await tiles(ex, docOf([brush(), plain]), DocPurpose.viewport, 0);
    expect(ex.debugRefLevelReads, 1);
    await tiles(ex, docOf([brush(), plain]), DocPurpose.maskView, 1);
    await tiles(ex, docOf([brush(more: true), plain], others: [second()]), DocPurpose.viewport, 0);
    await whole(docOf([brush(refine: const EdgeRefine(tolerance: 0.5, edgeStrength: 0)), plain]), DocPurpose.viewport, 1, ex: ex);
    expect(ex.debugRefLevelReads, 1, reason: 'adding a stroke, changing the tolerance or switching the level leaves the content of that layer unchanged');
    await tiles(ex, docOf([brush(), plain], retouch: cloneOnBrush), DocPurpose.viewport, 0);
    expect(ex.debugRefLevelReads, 2);
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('three documents with different canonical layers rendered in turn: the second round neither reads back nor samples the reference colors again', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    final shared = brush();
    for (final (name, stroke) in [('new stroke objects every time', () => brush()), ('the same stroke objects', () => shared)]) {
      ex.cache!.clear();
      final develops = [for (final luma in [0.0, 30.0, 60.0]) DevelopParams(exposure: 0.2, denoiseLuma: luma)];
      for (final develop in develops) {
        await whole(docOf([stroke()], develop: develop), DocPurpose.viewport, 1, ex: ex);
      }
      final reads = ex.debugRefLevelReads, points = ex.debugRefPoints;
      for (final develop in develops) {
        // Keep only the layer of the reference colors: picture, mask and coverage must not come
        // from the cache.
        CacheKind.values.forEach(ex.cache!.clearKind);
        await whole(docOf([stroke()], develop: develop), DocPurpose.viewport, 1, ex: ex);
      }
      expect(ex.debugRefLevelReads, reads, reason: name);
      if (name == 'the same stroke objects') expect(ex.debugRefPoints, points, reason: name);
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test('the edge strength changes neither the picture nor the keys, and a document without Auto Mask does not read the layer of the reference colors', () async {
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    final a = docOf([brush(), plain]);
    final b = docOf([brush(refine: EdgeRefine(tolerance: refine.tolerance, edgeStrength: 0)), plain]);
    expect(ex.debugKeys(req(a, DocPurpose.viewport, 0)), ex.debugKeys(req(b, DocPurpose.viewport, 0)));
    final (pa, _) = await whole(a, DocPurpose.viewport, 0);
    final (pb, _) = await whole(b, DocPurpose.viewport, 0);
    expect(pa, pb);
    await whole(docOf([brush(refine: null), plain]), DocPurpose.viewport, 0, ex: ex);
    expect(ex.debugRefLevelReads, 0);
  });

  test('wide-range photo: the mask matches that of the photo narrowed to 8 bits, tiles match the whole image and cached matches cold', () async {
    await shaders.loadWide();
    final photo = Uint8List(kW * kH * 4);
    for (var i = 0; i < photo.length; i += 4) {
      final x = (i ~/ 4) % kW, y = (i ~/ 4) ~/ kW;
      final edge = math.sin(x / 37) + math.cos(y / 29) > 0.2 ? 70 : 0;
      photo[i] = 90 + edge + x % 9;
      photo[i + 1] = 60 + edge + y % 7;
      photo[i + 2] = 120 + (x * 60) ~/ kW;
      photo[i + 3] = 255;
    }
    for (final gain in [1.0, 1.6]) {
      final from = wideSource(widened(photo, kW, kH, gain: gain), kW, kH);
      final pixels = from.pixels!;
      final whole8 = await pixels.upload(const TileRect(0, 0, kW, kH));
      final flat = await narrowImage(shaders, whole8);
      whole8.dispose();
      const plainInfo = SourceInfo(
        kW,
        kH,
        orientation: SourceOrientation.libraw(0),
        decoder: SourceDecoder.libraw('0.22.0', Demosaic.ahd),
      );
      final plainFrom = CanonicalSource(flat, plainInfo);
      try {
        for (final (name, d) in [
          ('one component', docOf([brush()])),
          ('geometry', docOf([brush(more: true), plain], geometry: geo)),
          ('retouch and denoise', docOf([brush()], retouch: cloneOnBrush, develop: const DevelopParams(denoiseLuma: 40))),
        ]) {
          final wide = onWide(d), narrow = d.copyWith(source: plainInfo);
          final (a, w) = await whole(wide, DocPurpose.maskView, 0, from: from);
          expect(a.any((v) => v > 0 && v < 255), isTrue);
          // With retouch or denoise, a standard photo rounds to 8 bits at every step on the way to
          // the canonical layer, a wide-range photo only once at the end.
          if (d.retouch.isEmpty) {
            final (b, _) = await whole(narrow, DocPurpose.maskView, 0, from: plainFrom);
            expect(a, b, reason: '$name ×$gain: the mask differs from that of the photo narrowed to 8 bits');
          }

          final layer = DocRenderExecutor.outputLayer(wide, DocPurpose.viewport, 0);
          final (full, fw) = await whole(wide, DocPurpose.viewport, 0, from: from);
          expect(fw, w);
          final ex = DocRenderExecutor(shaders, cache: TileCache());
          for (final round in ['cold', 'again']) {
            final images = <TileId, ui.Image>{};
            await ex.renderTiles(req(wide, DocPurpose.viewport, 0, from: from), layer.tiles, (id, img) => images[id] = img);
            for (final e in images.entries) {
              final rect = layer.rectOf(e.key), t = await _bytes(e.value);
              e.value.dispose();
              for (var y = 0; y < rect.height; y++) {
                final at = ((rect.top + y) * fw + rect.left) * 4, row = rect.width * 4;
                expect(
                  Uint8List.sublistView(t, y * row, (y + 1) * row),
                  Uint8List.sublistView(full, at, at + row),
                  reason: '$name ×$gain $round: ${e.key} row $y',
                );
              }
            }
          }
          ex.cache!.clear();
        }
      } finally {
        flat.dispose();
        pixels.release();
      }
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}
