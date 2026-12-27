// Local adjustments fold their masks inside the pass (`lib/render/graph/v2/mask_fold.dart`). Also
// runs on devices (mask group of the device suite):
//   flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=mask
//
// The mask of a local adjustment is not an image of its own. local_apply folds its components on
// the spot: gradients are evaluated by position, a luminance range reads the image after develop,
// brushes and rasters read their coverage warped to output space. That gives one pass per local
// adjustment.
//
// - Number of passes.
// - The fold matches its definition: masks that mix components, operations, opacity, amount and
//   invert differ by at most 2 levels from rendering each component alone and folding in the test.
//   The coverage in the effect matches the mask view.
// - With too many components for one pass they are folded in groups, still as defined, and tiles
//   match the whole image.
// - A local adjustment does not run on tiles where its mask is 0 everywhere. Those tiles match the
//   whole-layer render bit for bit, where it cannot be skipped.
// - Changing amount, invert, operation, opacity, gradient handles or luminance range does not warp
//   textured components again, and the result matches a cold render.
// - Rules of maskFoldGroups. MaskFoldItem.isZeroOn is conservative: the rendered mask is really 0
//   wherever it says so.
// - Luminance range with custom ends: matches a Dart reference. Each preset equals its custom
//   curve, an upper end of 1 has no limit, and with a feather of 0 both ends are included.
import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/mask_fold.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/range_mask_reference.dart';
import '../../helpers/render_helpers.dart';

const int kW = 480, kH = 320;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Definition of the mask fold (header of mask_compose.frag).
double _fold(List<(MaskOp, double, double)> items, double amount, bool invert) {
  var c = 0.0;
  for (final (op, o, x0) in items) {
    final x = x0 * o;
    c = switch (op) {
      MaskOp.add => c + (1 - c) * x,
      MaskOp.subtract => c * (1 - x),
      MaskOp.intersect => c * (1 - o + x),
    };
  }
  if (invert) c = 1 - c;
  return (c * amount).clamp(0.0, 1.0);
}

// ---- Float32 model of the shader (linearMask and radialMask in mask_compose.frag / local_apply.frag) ----
// highp float has 32 bits in shaders, so every operation here is rounded to float32. Products of
// two 24-bit significands are exact in a Dart double.

final _f32Buf = Float32List(1);
double _f32(double x) {
  _f32Buf[0] = x;
  return _f32Buf[0];
}

/// Value t of linearMask before smoothstep; x = 0 ⇔ t ≤ 0.
///
/// [mode] 0 multiplies and then adds, 1 uses a fused multiply-add, and 2 rewrites dot(p − s, dir)
/// as dot(p, dir) − dot(s, dir), as a compiler may do.
double _linearT(MaskFoldItem it, double px, double py, int mode) {
  final s0 = _f32(it.a.$1), s1 = _f32(it.a.$2), e0 = _f32(it.a.$3), e1 = _f32(it.a.$4);
  final d0 = _f32(e0 - s0), d1 = _f32(e1 - s1);
  final lenSq = mode == 1 ? _f32(d0 * d0 + _f32(d1 * d1)) : _f32(_f32(d0 * d0) + _f32(d1 * d1));
  if (lenSq < 1e-12) return 0;
  final double num;
  if (mode == 2) {
    num = _f32(_f32(_f32(px * d0) + _f32(py * d1)) - _f32(_f32(s0 * d0) + _f32(s1 * d1)));
  } else {
    final q0 = _f32(px - s0), q1 = _f32(py - s1);
    num = mode == 1 ? _f32(q0 * d0 + _f32(q1 * d1)) : _f32(_f32(q0 * d0) + _f32(q1 * d1));
  }
  return _f32(num / lenSq);
}

/// Distance in pixels of [rect] from the line t = 0 of a linear gradient; negative when the whole
/// rectangle is on the side t < 0.
///
/// Takes the float32 anchors and direction of the shader and computes exactly with double.
double _linearMarginPx(MaskFoldItem it, ui.Rect rect) {
  final s0 = _f32(it.a.$1), s1 = _f32(it.a.$2);
  final d0 = _f32(_f32(it.a.$3) - s0), d1 = _f32(_f32(it.a.$4) - s1);
  final len = math.sqrt(d0 * d0 + d1 * d1);
  var worst = double.negativeInfinity;
  for (final (x, y) in [(rect.left, rect.top), (rect.right, rect.top), (rect.left, rect.bottom), (rect.right, rect.bottom)]) {
    worst = math.max(worst, ((x - s0) * d0 + (y - s1) * d1) / len);
  }
  return worst;
}

/// Output of radialMask.
double _radialX(MaskFoldItem it, double px, double py) {
  final lx0 = _f32(px - _f32(it.a.$1)), ly0 = _f32(py - _f32(it.a.$2));
  final bx = _f32(it.b.$1), by = _f32(it.b.$2);
  final lx = _f32(_f32(bx * lx0) - _f32(by * ly0)), ly = _f32(_f32(by * lx0) + _f32(bx * ly0));
  final rx = math.max(_f32(it.a.$3), _f32(1e-3)), ry = math.max(_f32(it.a.$4), _f32(1e-3));
  final d = _f32(_f32(_f32(lx * lx) / _f32(rx * rx)) + _f32(_f32(ly * ly) / _f32(ry * ry)));
  final feather = _f32(it.b.$3).clamp(0.0, 1.0);
  final double inside;
  if (feather < 1e-6) {
    inside = 1.0 < d ? 0 : 1; // step(d, 1.0)
  } else {
    final e0 = _f32(1 - feather);
    final t = _f32(_f32(d - e0) / _f32(1 - e0)).clamp(0.0, 1.0);
    inside = _f32(1 - _f32(_f32(t * t) * _f32(3 - _f32(2 * t))));
  }
  return it.b.$4 > 0.5 ? 1 - inside : inside;
}

/// A flat gray image.
Future<ui.Image> _flatGray(int w, int h, int level) {
  final px = Uint8List(w * h * 4);
  for (var i = 0; i < px.length; i += 4) {
    px[i] = px[i + 1] = px[i + 2] = level;
    px[i + 3] = 255;
  }
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// A gray ramp with every level 0–255 in the upper quarter and random colors below.
Uint8List _rampAndColors(int w, int h) {
  final r = math.Random(11);
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      final gray = x * 256 ~/ w;
      for (var c = 0; c < 3; c++) {
        px[o + c] = y < h ~/ 4 ? gray : r.nextInt(256);
      }
      px[o + 3] = 255;
    }
  }
  return px;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final info = sourceOf(kW, kH);
  const cx = kW / 2, cy = kH / 2;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, info);
  });
  tearDownAll(() => image.dispose());
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  EditDocument docOf(List<LocalAdjustment> locals, {DevelopParams develop = const DevelopParams(exposure: 0.2)}) =>
      EditDocument(source: info, develop: develop, locals: locals);

  DocRenderRequest request(EditDocument doc, {NodeId? mask, CanonicalSource? on}) => DocRenderRequest(
    document: doc,
    purpose: mask == null ? DocPurpose.viewport : DocPurpose.maskView,
    maskLocal: mask,
    source: on ?? source,
    outputLod: 0,
  );

  Future<Uint8List> render(EditDocument doc, {NodeId? mask, DocRenderExecutor? executor, CanonicalSource? on}) async {
    final r = await (executor ?? DocRenderExecutor(shaders)).render(request(doc, mask: mask, on: on));
    try {
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument doc, {NodeId? mask, CanonicalSource? on}) async {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
    final images = <TileId, ui.Image>{};
    try {
      await ex.renderTiles(request(doc, mask: mask, on: on), layer.tiles, (id, img) => images[id] = img);
      return {for (final e in images.entries) e.key: await _bytes(e.value)};
    } finally {
      for (final img in images.values) {
        img.dispose();
      }
    }
  }

  /// Number of pixels in which the tiles differ from the whole-layer render [whole].
  int differing(Uint8List whole, TileLayer layer, Map<TileId, Uint8List> t) {
    var n = 0;
    for (final e in t.entries) {
      final r = layer.rectOf(e.key);
      for (var y = 0; y < r.height; y++) {
        for (var x = 0; x < r.width; x++) {
          final a = ((r.top + y) * kW + r.left + x) * 4, b = (y * r.width + x) * 4;
          for (var c = 0; c < 4; c++) {
            if (whole[a + c] != e.value[b + c]) {
              n++;
              break;
            }
          }
        }
      }
    }
    return n;
  }

  BrushComponent brush(String id, List<Vec2> pts, {MaskOp op = MaskOp.add, double opacity = 1, double radius = 40}) =>
      BrushComponent(
        id: NodeId(id),
        op: op,
        opacity: opacity,
        strokes: [strokeOf('s_$id', pts, radius: radius, hardness: 0.4)],
      );
  LinearGradientComponent linear(String id, Vec2 s, Vec2 e, {MaskOp op = MaskOp.add, double opacity = 1}) =>
      LinearGradientComponent(id: NodeId(id), op: op, opacity: opacity, start: s, end: e);
  RadialGradientComponent radial(
    String id,
    Vec2 c,
    double rx,
    double ry, {
    MaskOp op = MaskOp.add,
    double opacity = 1,
    double rotation = 0,
    double feather = 0.5,
    bool inverted = false,
  }) => RadialGradientComponent(
    id: NodeId(id),
    op: op,
    opacity: opacity,
    center: c,
    rx: rx,
    ry: ry,
    rotation: rotation,
    feather: feather,
    inverted: inverted,
  );

  group('number of passes', () {
    Future<int> passes(EditDocument doc) async {
      final before = debugPassCount;
      (await DocRenderExecutor(shaders).render(request(doc))).dispose();
      return debugPassCount - before;
    }

    test('three gradient local adjustments: 12 nodes, warp + develop + 3 local_apply = 5 passes', () async {
      final doc = docOf([
        localOf('l1', [linear('c1', const Vec2(cx, 40), const Vec2(cx, 200))], {'exposure': 0.5}),
        localOf('l2', [radial('c2', const Vec2(cx, cy), 120, 80)], {'saturation': 30}),
        localOf('l3', [linear('c3', const Vec2(40, cy), const Vec2(300, cy)), radial('c4', const Vec2(100, 100), 90, 90, op: MaskOp.subtract)], {
          'exposure': -0.4,
        }),
      ]);
      final kinds = [for (final n in DocGraphBuilder.build(doc).nodes) n.kind];
      expect(kinds.length, 13, reason: 'source, warp, develop + three local adjustments (4 analytic masks, 3 compose, 3 apply)');
      expect(kinds.where((k) => k == DocNodeKind.maskCompose).length, 3);
      expect(await passes(doc), 5);
    });

    test('brush ∩ luminance range (as in dodge / burn): rasterizing strokes + coverage warp + 1 local_apply', () async {
      final only = docOf([
        localOf('l1', [brush('c1', const [Vec2(100, 100), Vec2(380, 220)])], {'exposure': 0.5}),
      ]);
      final withRange = docOf([
        localOf('l1', [
          brush('c1', const [Vec2(100, 100), Vec2(380, 220)]),
          const LuminanceRangeComponent(id: NodeId('c2'), op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.shadows)),
        ], {'exposure': 0.5}),
      ]);
      // The luminance range adds no pass.
      expect(await passes(withRange), await passes(only));
      final none = docOf(const []);
      // Passes added by a local adjustment with a brush: rasterizing strokes (≥ 1) + coverage warp
      // + local_apply.
      expect(await passes(only) - await passes(none), greaterThanOrEqualTo(3));
    });
  });

  group('the fold matches its definition component by component', () {
    // How to create each component, with variable operation and opacity.
    final makers = <MaskComponent Function(MaskOp op, double opacity)>[
      (op, o) => brush('b1', const [Vec2(60, 80), Vec2(300, 120), Vec2(420, 260)], op: op, opacity: o, radius: 55),
      (op, o) => linear('g1', const Vec2(cx, 30), const Vec2(cx + 60, 250), op: op, opacity: o),
      (op, o) => radial('r1', const Vec2(cx + 40, cy), 150, 90, op: op, opacity: o, rotation: 0.5, feather: 0.7),
      (op, o) => LuminanceRangeComponent(id: const NodeId('lum'), op: op, opacity: o, curve: const LumPresetCurve(LumPreset.midtones)),
      (op, o) => halfRaster('ras', info).copyWith(op: op, opacity: o),
      (op, o) => radial('r2', const Vec2(120, 220), 100, 100, op: op, opacity: o, inverted: true, feather: 0.3),
    ];
    // Some combinations of (operation, opacity).
    const recipes = <String, List<(MaskOp, double)>>{
      'add subtract intersect': [(MaskOp.add, 1), (MaskOp.subtract, 0.6), (MaskOp.intersect, 0.8), (MaskOp.add, 0.5), (MaskOp.subtract, 1), (MaskOp.intersect, 0.4)],
      'add only': [(MaskOp.add, 0.7), (MaskOp.add, 0.5), (MaskOp.add, 1), (MaskOp.add, 0.3), (MaskOp.add, 0.9), (MaskOp.add, 0.2)],
      'add, then intersect': [(MaskOp.add, 1), (MaskOp.intersect, 1), (MaskOp.intersect, 1), (MaskOp.intersect, 0.5), (MaskOp.subtract, 0.5), (MaskOp.add, 0.25)],
    };

    for (final e in recipes.entries) {
      for (final (amount, invert) in const [(1.0, false), (0.6, true)]) {
        test('${e.key}, amount $amount${invert ? ', inverted' : ''}', () async {
          const develop = DevelopParams(exposure: 0.3, contrast: 10);
          // Coverage of each component alone: the mask of a single component with add, opacity 1
          // and amount 1 is its x.
          final xs = <Uint8List>[];
          for (final m in makers) {
            final single = docOf([localOf('l_single', [m(MaskOp.add, 1)], {'exposure': 0.5})], develop: develop);
            xs.add(await render(single, mask: const NodeId('l_single')));
          }
          final local = localOf(
            'l_all',
            [for (var i = 0; i < makers.length; i++) makers[i](e.value[i].$1, e.value[i].$2)],
            {'exposure': 0.9},
            amount: amount,
            invert: invert,
          );
          final doc = docOf([local], develop: develop);
          final shown = await render(doc, mask: local.id);
          var worst = 0.0, nonTrivial = 0;
          for (var i = 0; i < kW * kH; i++) {
            final want = 255 * _fold([
              for (var k = 0; k < makers.length; k++) (e.value[k].$1, e.value[k].$2, xs[k][i * 4 + 3] / 255),
            ], amount, invert);
            final got = shown[i * 4 + 3];
            worst = math.max(worst, (got - want).abs());
            if (got > 8 && got < 247) nonTrivial++;
          }
          expect(nonTrivial, greaterThan(kW * kH ~/ 10), reason: 'there should be enough pixels in transitions');
          // The x rendered alone has 8 bits (±0.5 levels each), while gradients and luminance
          // ranges are floating-point in the fold, so the difference is within 2 levels.
          expect(worst, lessThanOrEqualTo(2.0), reason: 'the mask differs from the fold by definition by at most $worst levels');

          // The coverage in the effect equals the mask view: out = base + (all − base)·c.
          final base = await render(docOf(const [], develop: develop));
          final out = await render(doc);
          final all = await render(
            docOf([
              localOf('l_all', [linear('c_all', const Vec2(0, -2000), const Vec2(0, -1000))], {'exposure': 0.9}),
            ], develop: develop),
          );
          var worstC = 0.0, n = 0;
          for (var i = 0; i < kW * kH; i++) {
            var best = 0, ch = 0;
            for (var k = 0; k < 3; k++) {
              final d = (all[i * 4 + k] - base[i * 4 + k]).abs();
              if (d > best) {
                best = d;
                ch = k;
              }
            }
            if (best < 40 || all[i * 4 + ch] == 255) continue;
            final implied = (out[i * 4 + ch] - base[i * 4 + ch]) / (all[i * 4 + ch] - base[i * 4 + ch]);
            worstC = math.max(worstC, (implied - shown[i * 4 + 3] / 255).abs());
            n++;
          }
          expect(n, greaterThan(kW * kH ~/ 3));
          expect(worstC, lessThanOrEqualTo(0.04), reason: 'the coverage in the effect differs from the mask view by at most $worstC');
        });
      }
    }
  });

  group('too many components for one pass', () {
    // 5 brushes (more than 3 textures) + 6 gradients (more than 8 items).
    List<MaskComponent Function(MaskOp, double)> makers() => [
      for (var i = 0; i < 5; i++)
        (op, o) => brush('b$i', [Vec2(40.0 + 80 * i, 60), Vec2(90.0 + 80 * i, 260)], op: op, opacity: o, radius: 30),
      for (var i = 0; i < 6; i++)
        (op, o) => radial('r$i', Vec2(60.0 + 70 * i, 100.0 + 20 * i), 70, 50, op: op, opacity: o, feather: 0.6),
    ];
    final ops = [
      for (var i = 0; i < 11; i++) (const [MaskOp.add, MaskOp.add, MaskOp.subtract, MaskOp.intersect][i % 4], 0.5 + 0.05 * i),
    ];
    LocalAdjustment big() => localOf('l_big', [
      for (final (i, m) in makers().indexed) m(i == 0 ? MaskOp.add : ops[i].$1, ops[i].$2),
    ], {'exposure': 0.8}, amount: 0.9);

    test('groups: 11 components → 3 groups; the mask matches the fold by definition', () async {
      final local = big();
      final groups = maskFoldGroups(local.components);
      expect(
        groups.map((g) => g.length).toList(),
        [3, 7, 1],
        reason: '3 brushes (textures full); intermediate + 2 brushes + 5 gradients (8 items); intermediate + last gradient',
      );
      final xs = <Uint8List>[];
      for (final m in makers()) {
        xs.add(await render(docOf([localOf('l_s', [m(MaskOp.add, 1)], {'exposure': 0.5})]), mask: const NodeId('l_s')));
      }
      final doc = docOf([local]);
      final before = debugPassCount;
      final shown = await render(doc, mask: local.id);
      // Warp (the image, drawn for the mask view too) + 5 strokes rasterized + 5 coverage warps + 3
      // groups of the fold. Rasterizing takes at least one pass per component.
      expect(debugPassCount - before, greaterThanOrEqualTo(1 + 5 + 5 + 3));
      var worst = 0.0;
      for (var i = 0; i < kW * kH; i++) {
        final want = 255 * _fold([
          for (var k = 0; k < xs.length; k++) (k == 0 ? MaskOp.add : ops[k].$1, ops[k].$2, xs[k][i * 4 + 3] / 255),
        ], 0.9, false);
        worst = math.max(worst, (shown[i * 4 + 3] - want).abs());
      }
      // Two intermediates are quantized once each.
      expect(worst, lessThanOrEqualTo(3.0), reason: 'the mask differs from the fold by definition by at most $worst levels');
    });

    test('tiles match the whole image (effect and mask view)', () async {
      TileLayer.debugTileEdge = 96;
      TileLayer.debugSingleTileMaxEdge = 96;
      final local = big();
      final doc = docOf([local]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      expect(differing(await render(doc), layer, await tiles(DocRenderExecutor(shaders), doc)), 0);
      expect(differing(await render(doc, mask: local.id), layer, await tiles(DocRenderExecutor(shaders), doc, mask: local.id)), 0);
    });
  });

  group('not run on tiles where the mask is 0 everywhere', () {
    setUp(() {
      TileLayer.debugTileEdge = 80;
      TileLayer.debugSingleTileMaxEdge = 80;
    });

    Future<void> check(String what, LocalAdjustment local, {required int atMost, int atLeast = 1}) async {
      final doc = docOf([local]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final n = layer.tiles.length;
      expect(n, 24);
      final ex = DocRenderExecutor(shaders);
      final t = await tiles(ex, doc);
      final ran = ex.debugRunsOf(DocNodeKind.localApply);
      expect(ran, inInclusiveRange(atLeast, atMost), reason: '$what: of $n tiles, $ran ran local_apply');
      // The whole-layer render cannot skip it, as the mask is not 0 on the whole layer. Skipped
      // tiles match it bit for bit.
      final whole = DocRenderExecutor(shaders);
      final w = await render(doc, executor: whole);
      expect(whole.debugRunsOf(DocNodeKind.localApply), 1);
      expect(differing(w, layer, t), 0, reason: what);
      // It does have an effect.
      final plain = await render(docOf(const []));
      var changed = 0;
      for (var i = 0; i < w.length; i++) {
        if (w[i] != plain[i]) changed++;
      }
      expect(changed, greaterThan(500), reason: '$what: the local adjustment should change the picture');
    }

    test('brush: only on tiles that a stroke touches (a small stroke at the top left)', () async {
      await check(
        'brush',
        localOf('l', [brush('c', const [Vec2(50, 50), Vec2(90, 70)], radius: 25)], {'exposure': 0.8}),
        atMost: 6,
      );
    });
    test('linear gradient: not on tiles before its start', () async {
      await check(
        'linear gradient',
        localOf('l', [linear('c', const Vec2(300, cy), const Vec2(420, cy))], {'exposure': 0.8}),
        // The gradient starts at x = 300, so the three columns on the left (x < 240) are 0
        // everywhere.
        atMost: 12,
        atLeast: 8,
      );
    });
    test('radial gradient: not on tiles outside the ellipse', () async {
      await check(
        'radial gradient',
        localOf('l', [radial('c', const Vec2(120, 100), 60, 40, rotation: 0.3)], {'exposure': 0.8}),
        atMost: 9,
      );
    });
    test('subtract and intersect do not turn 0 into other values; invert, raster and luminance range are not skipped', () async {
      await check(
        'brush − gradient ∩ range',
        localOf('l', [
          brush('c', const [Vec2(50, 50), Vec2(90, 70)], radius: 25),
          linear('g', const Vec2(0, 0), const Vec2(kW * 1.0, 0), op: MaskOp.subtract, opacity: 0.5),
          const LuminanceRangeComponent(id: NodeId('lum'), op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
        ], {'exposure': 0.8}),
        atMost: 6,
      );
      await check(
        'inverted brush',
        localOf('l', [brush('c', const [Vec2(50, 50), Vec2(90, 70)], radius: 25)], {'exposure': 0.8}, invert: true),
        atLeast: 24,
        atMost: 24,
      );
      await check(
        'raster',
        localOf('l', [halfRaster('c', info)], {'exposure': 0.8}),
        atLeast: 24,
        atMost: 24,
      );
    });
  });

  test('cache: changing amount / invert / operation / opacity / gradient / luminance range does not warp textured components again; the result matches a cold render', () async {
    TileLayer.debugTileEdge = 96;
    TileLayer.debugSingleTileMaxEdge = 96;
    final cache = TileCache(availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);

    LocalAdjustment make({
      double amount = 1,
      bool invert = false,
      MaskOp brushOp = MaskOp.add,
      double brushOpacity = 1,
      Vec2 end = const Vec2(cx, 260),
      LumPreset preset = LumPreset.midtones,
      MaskOp rasterOp = MaskOp.add,
      double rasterOpacity = 0.5,
    }) => localOf(
      'l',
      [
        brush('b', const [Vec2(60, 80), Vec2(300, 160), Vec2(420, 260)], op: brushOp, opacity: brushOpacity, radius: 70),
        halfRaster('ras', info).copyWith(op: rasterOp, opacity: rasterOpacity),
        linear('g', const Vec2(cx, 20), end, op: MaskOp.subtract, opacity: 0.7),
        LuminanceRangeComponent(id: const NodeId('lum'), op: MaskOp.intersect, curve: LumPresetCurve(preset)),
      ],
      {'exposure': 0.8},
      amount: amount,
      invert: invert,
    );

    Future<int> step(String what, LocalAdjustment local) async {
      final doc = docOf([local]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final w0 = ex.debugRunsOf(DocNodeKind.coverageWarp), s0 = ex.debugStrokesDrawn;
      final t = await tiles(ex, doc);
      expect(differing(await render(doc), layer, t), 0, reason: what);
      expect(ex.debugStrokesDrawn - s0, what == 'cold' ? greaterThan(0) : 0, reason: '$what: strokes are not painted again');
      return ex.debugRunsOf(DocNodeKind.coverageWarp) - w0;
    }

    final n = DocRenderExecutor.outputLayer(docOf(const []), DocPurpose.viewport, 0).tiles.length;
    expect(await step('cold', make()), 2 * n, reason: 'brush + raster, one warp each per tile');
    expect(await step('amount', make(amount: 0.5)), 0);
    expect(await step('invert', make(invert: true)), 0);
    expect(await step('operation and opacity of the brush', make(brushOp: MaskOp.intersect, brushOpacity: 0.6)), 0);
    // The same holds for a raster component (subject / smart region): its coverage in output space
    // depends only on the asset and the frame, so its key does not include operation or opacity.
    expect(await step('operation and opacity of the raster', make(rasterOp: MaskOp.subtract, rasterOpacity: 0.8)), 0);
    expect(await step('handle of the gradient', make(end: const Vec2(cx + 80, 200))), 0);
    expect(await step('luminance range', make(preset: LumPreset.highlights)), 0);
    expect(await step('change back', make()), 0);
  });

  group('rules for groups and for masks that are 0 everywhere', () {
    test('maskFoldGroups', () {
      MaskComponent b(int i) => BrushComponent(id: NodeId('b$i'), strokes: const []);
      MaskComponent g(int i) => LinearGradientComponent(id: NodeId('g$i'), start: const Vec2(0, 0), end: const Vec2(1, 1));
      List<int> sizes(List<MaskComponent> c) => [for (final x in maskFoldGroups(c)) x.length];
      expect(sizes([b(0)]), [1]);
      expect(sizes([b(0), b(1), b(2)]), [3]);
      expect(sizes([b(0), b(1), b(2), b(3)]), [3, 1], reason: 'a fourth texture does not fit');
      expect(sizes([for (var i = 0; i < 8; i++) g(i)]), [8]);
      expect(sizes([for (var i = 0; i < 9; i++) g(i)]), [8, 1]);
      expect(sizes([for (var i = 0; i < 16; i++) g(i)]), [8, 7, 1], reason: 'from the second group on the intermediate takes one item');
      expect(sizes([b(0), b(1), b(2), g(0), b(3), b(4), b(5)]), [4, 2, 1], reason: 'from the second group on the intermediate takes one texture');
      // The order stays.
      final c = [b(0), g(0), b(1), b(2), b(3), g(1)];
      expect([for (final x in maskFoldGroups(c)) ...x], c);
    });

    test('isZeroOn is conservative: the rendered mask is 0 in every rectangle where it says so', () async {
      final rnd = math.Random(9);
      var zeroRects = 0, checked = 0;
      for (var trial = 0; trial < 24; trial++) {
        final MaskComponent comp;
        if (trial.isEven) {
          final s = Vec2(rnd.nextDouble() * kW, rnd.nextDouble() * kH);
          final a = rnd.nextDouble() * 2 * math.pi, len = 20 + rnd.nextDouble() * 200;
          comp = linear('c', s, Vec2(s.x + len * math.cos(a), s.y + len * math.sin(a)));
        } else {
          comp = radial(
            'c',
            Vec2(rnd.nextDouble() * kW, rnd.nextDouble() * kH),
            10 + rnd.nextDouble() * 150,
            10 + rnd.nextDouble() * 100,
            rotation: rnd.nextDouble() * math.pi,
            feather: rnd.nextDouble(),
          );
        }
        final doc = docOf([localOf('l', [comp], {'exposure': 0.5})]);
        final mask = await render(doc, mask: const NodeId('l'));
        final item = MaskFoldItem.gradient(comp, doc.chain);
        for (var k = 0; k < 40; k++) {
          final x0 = rnd.nextInt(kW - 8), y0 = rnd.nextInt(kH - 8);
          final w = 8 + rnd.nextInt(math.min(120, kW - x0 - 7)), h = 8 + rnd.nextInt(math.min(120, kH - y0 - 7));
          checked++;
          if (!item.isZeroOn(ui.Rect.fromLTWH(x0.toDouble(), y0.toDouble(), w.toDouble(), h.toDouble()))) continue;
          zeroRects++;
          for (var y = y0; y < y0 + h; y++) {
            for (var x = x0; x < x0 + w; x++) {
              if (mask[(y * kW + x) * 4 + 3] != 0) {
                fail('component $trial (${comp.runtimeType}): rectangle ($x0, $y0, $w×$h) is taken as 0 everywhere, but ($x, $y) is ${mask[(y * kW + x) * 4 + 3]}');
              }
            }
          }
        }
      }
      expect(zeroRects, greaterThan(checked ~/ 10), reason: 'too few rectangles taken as 0 to measure anything ($zeroRects / $checked)');
    });

    // ---- Very short gradients in large images ----
    //
    // highp float has 32 bits in shaders, so the anchors of a linear gradient and its direction dir
    // = e − s are float32. In a 6000 px wide image an ulp of a coordinate is 0.0005 px, which turns
    // the direction of a 2 px long gradient by 0.00025 rad and moves the line t = 0 by 1 px at a
    // distance of 4000 px from the start. Deciding with double anchors would skip a tile that has
    // an effect in the whole-layer render and in export blocks, and cut the hard edge of the
    // gradient at the tile border.

    test('linear gradient: conservative for a float32 shader too (6000×4000 and 9504×6336, 0.5–14 px long, tiles thousands of pixels from the start)', () {
      final rnd = math.Random(11);
      var zero = 0, clear = 0;
      for (final (w, h) in const [(6000, 4000), (9504, 6336)]) {
        for (final len in const [0.5, 1.0, 2.04, 6.0, 14.0]) {
          for (var trial = 0; trial < 300; trial++) {
            // Random start. Take a corner of the 512 grid at least 1000 px away and let the line t
            // = 0 pass delta pixels outside it.
            final sx = rnd.nextDouble() * w, sy = rnd.nextDouble() * h;
            final cx = (rnd.nextInt(w ~/ 512) + 1) * 512.0, cy = (rnd.nextInt(h ~/ 512) + 1) * 512.0;
            final dist = math.sqrt((cx - sx) * (cx - sx) + (cy - sy) * (cy - sy));
            if (dist < 1000) continue;
            final ux = (cx - sx) / dist, uy = (cy - sy) / dist;
            final delta = rnd.nextDouble() * 1.5;
            final phi = (rnd.nextBool() ? 1 : -1) * (math.pi / 2 + math.asin(delta / dist));
            final nx = ux * math.cos(phi) - uy * math.sin(phi), ny = ux * math.sin(phi) + uy * math.cos(phi);
            final it = MaskFoldItem.analytic(
              MaskOp.add,
              1,
              MaskFoldItem.kLinear,
              (sx, sy, sx + len * nx, sy + len * ny),
            );
            for (final (l, t) in [(cx - 512, cy - 512), (cx, cy - 512), (cx - 512, cy), (cx, cy)]) {
              if (l < 0 || t < 0 || l >= w || t >= h) continue;
              final r = math.min(w.toDouble(), l + 512), b = math.min(h.toDouble(), t + 512);
              final rect = ui.Rect.fromLTRB(l, t, r, b);
              final isZero = it.isZeroOn(rect);
              // Not too conservative: rectangles at least half a pixel from the line t = 0, as
              // defined by the float32 anchors of the shader, still count as 0.
              if (_linearMarginPx(it, rect) <= -0.5) {
                clear++;
                expect(isZero, isTrue, reason: '$w×$h length $len: $rect is more than half a pixel from the start line of the gradient and should count as 0 everywhere');
              }
              if (!isZero) continue;
              zero++;
              // t is affine in the position, so its maximum is on the border of the rectangle.
              // Check the pixels along the border: t ≤ 0 for all three ways to compute the dot
              // product.
              void check(int x, int y) {
                for (var mode = 0; mode < 3; mode++) {
                  final tt = _linearT(it, x + 0.5, y + 0.5, mode);
                  if (tt > 0) {
                    fail(
                      '$w×$h, start ($sx, $sy), length $len: $rect is taken as 0 everywhere, but the float32 shader (dot mode $mode)'
                      ' at pixel ($x, $y) has t = $tt',
                    );
                  }
                }
              }

              for (var x = l.toInt(); x < r.toInt(); x++) {
                check(x, t.toInt());
                check(x, b.toInt() - 1);
              }
              for (var y = t.toInt(); y < b.toInt(); y++) {
                check(l.toInt(), y);
                check(r.toInt() - 1, y);
              }
            }
          }
        }
      }
      expect(zero, greaterThan(1500), reason: 'too few rectangles taken as 0 to measure anything');
      expect(clear, greaterThan(1000));
    });

    test('linear gradient: handles that almost coincide (less than 1e-6 apart in double, one ulp apart in float32)', () {
      // 4735.25 is exact in float32 and the next float32 is 2⁻¹¹ higher. The start is slightly
      // below the middle of the two and the end slightly above it. In double ‖e − s‖ = 2e-7, which
      // looks like the same point, but in the shader s and e are two adjacent float32 with dir =
      // (2⁻¹¹, 0) and ‖dir‖² = 2.4e-7 ≥ 1e-12: a hard edge with 1 everywhere to the right of the
      // start.
      const lo = 4735.25, ulp = 1 / 2048;
      const it = MaskFoldItem.analytic(
        MaskOp.add,
        1,
        MaskFoldItem.kLinear,
        (lo + ulp / 2 - 1e-7, 1670.5, lo + ulp / 2 + 1e-7, 1670.5),
      );
      expect(_f32(it.a.$1), lo);
      expect(_f32(it.a.$3), lo + ulp);
      expect(_linearT(it, 5000.5, 100.5, 0), greaterThan(1), reason: 'the shader gives 1 to the right of the start');
      expect(it.isZeroOn(const ui.Rect.fromLTRB(4864, 0, 5376, 512)), isFalse);
      expect(it.isZeroOn(const ui.Rect.fromLTRB(4608, 1536, 5120, 2048)), isFalse, reason: 'the hard edge crosses this rectangle');
      expect(it.isZeroOn(const ui.Rect.fromLTRB(1024, 0, 1536, 512)), isTrue, reason: '0 to the left of the start');

      // Handles that really coincide, or are the same number in float32: ‖dir‖² = 0 in the shader,
      // so the mask is 0 everywhere.
      for (final a in [(lo, 1670.5, lo, 1670.5), (lo + 1e-5, 1670.5, lo + 2e-5, 1670.5)]) {
        final same = MaskFoldItem.analytic(MaskOp.add, 1, MaskFoldItem.kLinear, a);
        for (final rect in const [ui.Rect.fromLTRB(4608, 1536, 5120, 2048), ui.Rect.fromLTRB(0, 0, 6000, 4000)]) {
          expect(same.isZeroOn(rect), isTrue);
        }
        expect(_linearT(same, 5000.5, 100.5, 0), 0);
        expect(_linearT(same, 100.5, 3000.5, 0), 0);
      }
    });

    test('radial gradient: conservative for a float32 shader too (large images, radius 0.5–5000 px, various angles and feathers)', () {
      final rnd = math.Random(12);
      var zero = 0;
      for (final (w, h) in const [(6000, 4000), (9504, 6336)]) {
        for (var trial = 0; trial < 400; trial++) {
          final rx = 0.5 * math.pow(10000, rnd.nextDouble()), ry = 0.5 * math.pow(10000, rnd.nextDouble());
          final cx = rnd.nextDouble() * w, cy = rnd.nextDouble() * h;
          final theta = rnd.nextDouble() * math.pi;
          final feather = trial % 5 == 0 ? 0.0 : rnd.nextDouble();
          final it = MaskFoldItem.analytic(
            MaskOp.add,
            1,
            MaskFoldItem.kRadial,
            (cx, cy, rx.toDouble(), ry.toDouble()),
            (math.cos(-theta), math.sin(-theta), feather, 0),
          );
          // On each of the four sides of the ellipse, move a rectangle of 512 outward pixel by
          // pixel until it just counts as 0 everywhere, and check its edge that faces the ellipse.
          for (final (dx, dy) in const [(1, 0), (-1, 0), (0, 1), (0, -1)]) {
            for (var step = 0; step < 12000; step++) {
              final ox = cx.floor() + dx * step - (dx < 0 ? 512 : 0) - (dx == 0 ? 256 : 0);
              final oy = cy.floor() + dy * step - (dy < 0 ? 512 : 0) - (dy == 0 ? 256 : 0);
              final rect = ui.Rect.fromLTWH(ox.toDouble(), oy.toDouble(), 512, 512);
              if (!it.isZeroOn(rect)) continue;
              zero++;
              for (var k = 0; k < 512; k++) {
                // Pixels on the edge that faces the ellipse.
                final x = dx == 0 ? ox + k : (dx > 0 ? ox : ox + 511);
                final y = dy == 0 ? oy + k : (dy > 0 ? oy : oy + 511);
                final v = _radialX(it, x + 0.5, y + 0.5);
                if (v != 0) {
                  fail(
                    '$w×$h, center ($cx, $cy), radius $rx × $ry, angle $theta, feather $feather: $rect is taken as 0 everywhere,'
                    ' but at pixel ($x, $y) the float32 shader gives $v',
                  );
                }
              }
              break;
            }
          }
        }
      }
      expect(zero, greaterThan(2000), reason: 'too few rectangles taken as 0 to measure anything');
    });

    group('rendered results: tiles skipped because the mask is 0 match renders that do not skip and export blocks', () {
      // (layer width, layer height, start, end, top left corner of the tile). With double anchors
      // the tile would count as 0 everywhere, but the float32 shader gives other values in it. The
      // lengths are 0.5 / 1 / 2.04 / 6 px. With a length of 14 px the mask of such pixels is below
      // 0.003, too small to change the 8-bit output, so only the float32 model above covers it.
      const cases = <(int, int, Vec2, Vec2, int, int)>[
        (6000, 4000, Vec2(4735.461680738423, 1670.903221350032), Vec2(4735.396701115979, 1672.937882573971), 512, 1024),
        (6000, 4000, Vec2(5059.9675566766155, 930.5684454937016), Vec2(5060.026583309281, 930.0719418616542), 1024, 512),
        (6000, 4000, Vec2(5131.89579337069, 1145.2306267845959), Vec2(5131.510902147639, 1144.307664842575), 512, 3072),
        (6000, 4000, Vec2(5610.386993165366, 3184.5567808746255), Vec2(5610.342011834731, 3186.5962849025436), 512, 2560),
        (9504, 6336, Vec2(6546.372416712641, 1075.6936122016473), Vec2(6546.253014021367, 1075.208078477467), 512, 2560),
        (9504, 6336, Vec2(8437.46644098671, 3046.656023968327), Vec2(8437.70142351819, 3047.6280235618965), 3584, 3584),
        (9504, 6336, Vec2(8765.494088448877, 4186.593898019158), Vec2(8765.375412335781, 4184.557352910357), 1536, 4608),
        (9504, 6336, Vec2(8622.004451758497, 1688.5516855099063), Vec2(8621.670375309124, 1690.5641449320995), 1536, 0),
        (9504, 6336, Vec2(8567.730002025246, 2766.9174516807866), Vec2(8567.037511408862, 2760.9575475921106), 1536, 3584),
        (9504, 6336, Vec2(8691.083605220765, 2676.737241955849), Vec2(8690.985803295536, 2682.7364448015132), 1536, 2048),
      ];

      /// Cuts [inner] out of the rendered rectangle [outer].
      Uint8List crop(Uint8List bytes, TileRect outer, TileRect inner) {
        final out = Uint8List(inner.width * inner.height * 4);
        for (var y = 0; y < inner.height; y++) {
          final from = ((inner.top - outer.top + y) * outer.width + inner.left - outer.left) * 4;
          out.setRange(y * inner.width * 4, (y + 1) * inner.width * 4, bytes, from);
        }
        return out;
      }

      Future<Uint8List> region(DocRenderExecutor ex, DocRenderRequest req, TileRect rect) async {
        late Uint8List bytes;
        await ex.renderRegions(req, [
          [rect],
        ], (_, image) async => bytes = await _bytes(image));
        return bytes;
      }

      int differ(Uint8List a, Uint8List b) {
        expect(a.length, b.length);
        var n = 0;
        for (var i = 0; i < a.length; i += 4) {
          if (a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] || a[i + 3] != b[i + 3]) n++;
        }
        return n;
      }

      for (final (i, (w, h, s, e, left, top)) in cases.indexed) {
        final len = math.sqrt((e.x - s.x) * (e.x - s.x) + (e.y - s.y) * (e.y - s.y));
        test('$w×$h, length ${len.toStringAsFixed(2)} px, tile ($left, $top)', () async {
          // Flat gray (128), so pixels without an effect are 128. The source is level 3 of the
          // pyramid, which is enlarged without full-size pixels and stays flat.
          final big = sourceOf(w, h);
          final flat = await _flatGray((w + 7) ~/ 8, (h + 7) ~/ 8, 128);
          addTearDown(flat.dispose);
          final comp = linear('c', s, e);
          final doc = EditDocument(source: big, locals: [localOf('l', [comp], {'exposure': 2})]);
          DocRenderRequest req(DocPurpose purpose, {NodeId? mask}) => DocRenderRequest(
            document: doc,
            purpose: purpose,
            maskLocal: mask,
            source: CanonicalSource(flat, big),
            // The purpose decides the export LOD (full size).
            outputLod: purpose == DocPurpose.export ? null : 0,
          );
          final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
          final id = layer.tiles.firstWhere((t) => layer.rectOf(t).left == left && layer.rectOf(t).top == top);
          final rect = layer.rectOf(id);

          // Reference: the tile grown by 64 px. The line t = 0 passes less than 1 px outside a
          // corner of the tile, so it crosses this rectangle and local_apply runs.
          final wide = rect.inflate(64).intersect(layer.bounds);
          expect(MaskFoldItem.gradient(comp, doc.chain).isZeroOn(wide.toRect()), isFalse);
          final refEx = DocRenderExecutor(shaders);
          final ref = crop(await region(refEx, req(DocPurpose.viewport), wide), wide, rect);
          expect(refEx.debugRunsOf(DocNodeKind.localApply), 1);
          var changed = 0;
          for (var p = 0; p < ref.length; p += 4) {
            if (ref[p] != 128) changed++;
          }
          // With a length of 6 px the mask of the affected pixels is only 0.012 (1.5 levels at +2
          // EV), which may be less than a level on other backends, so it is not required there.
          if (len < 2.5) {
            expect(changed, greaterThan(0), reason: 'the gradient should change some pixels of this tile, otherwise this measures nothing');
          }

          // Rendered as a tile, which skips local adjustments whose mask is 0 everywhere.
          final tileEx = DocRenderExecutor(shaders);
          ui.Image? tileImage;
          await tileEx.renderTiles(req(DocPurpose.viewport), [id], (_, image) => tileImage = image);
          final tile = await _bytes(tileImage!);
          tileImage!.dispose();
          expect(differ(tile, ref), 0, reason: 'the tile matches the render that does not skip ($changed pixels with an effect)');

          // Export blocks (split evenly, at most 2048).
          final block = layer.blocks(2048).firstWhere((b) => b.contains(rect) || b.overlaps(rect));
          final part = block.intersect(rect);
          final exported = crop(await region(DocRenderExecutor(shaders), req(DocPurpose.export), block), block, part);
          expect(differ(exported, crop(ref, rect, part)), 0, reason: 'the export block matches the render that does not skip');

          // In rectangles that count as 0 everywhere, the rendered mask is really 0.
          for (final r in [rect, block, wide]) {
            if (!MaskFoldItem.gradient(comp, doc.chain).isZeroOn(r.toRect())) continue;
            final mask = await region(DocRenderExecutor(shaders), req(DocPurpose.maskView, mask: const NodeId('l')), r);
            for (var p = 3; p < mask.length; p += 4) {
              if (mask[p] != 0) fail('$r is taken as 0 everywhere, but its mask has other values');
            }
          }

          // Pixel (512, 1535) changes, also in the whole-layer render (24 million pixels). That
          // render is skipped on phones, where it would need hundreds of MB of GPU memory and the
          // viewport never does it.
          if (i == 0) {
            final at = ((1535 - rect.top) * rect.width + 512 - rect.left) * 4;
            expect(ref[at], isNot(128), reason: 'pixel (512, 1535) is inside the gradient');
          }
          if (i == 0 && !Platform.isAndroid) {
            final whole = await DocRenderExecutor(shaders).render(req(DocPurpose.viewport));
            try {
              final all = await _bytes(whole.image);
              expect(differ(crop(all, layer.bounds, rect), ref), 0, reason: 'the whole layer matches the render that does not skip');
            } finally {
              whole.dispose();
            }
          }
          // The first case renders a whole layer of 24 million pixels on the software rasterizer,
          // which can exceed the default of 30 seconds on a busy machine.
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    });
  });

  group('luminance range with custom ends', () {
    // Without develop and geometry, at LOD 0, the developed image is the source image.
    const plain = DevelopParams();
    late Uint8List chartPx;
    late ui.Image chartImage;
    late CanonicalSource chart;

    setUpAll(() async {
      chartPx = _rampAndColors(kW, kH);
      chartImage = await sourceImageOf(chartPx, kW, kH);
      chart = CanonicalSource(chartImage, info);
    });
    tearDownAll(() => chartImage.dispose());

    double lumAt(int i) => MaskFoldItem.luminance(chartPx[i * 4] / 255, chartPx[i * 4 + 1] / 255, chartPx[i * 4 + 2] / 255);
    EditDocument rangeDoc(LumCurve curve) => docOf([
      localOf('l_range', [LuminanceRangeComponent(id: const NodeId('lum'), op: MaskOp.add, curve: curve)], {'exposure': 0.9}),
    ], develop: plain);
    Future<Uint8List> maskOf(LumCurve curve) => render(rangeDoc(curve), mask: const NodeId('l_range'), on: chart);

    /// Mask of the pixels with gray [level] in the gray ramp; fails unless they are all equal.
    int onGray(Uint8List shown, int level) {
      final seen = <int>{};
      for (var x = 0; x < kW; x++) {
        if (x * 256 ~/ kW == level) seen.add(shown[(10 * kW + x) * 4 + 3]);
      }
      expect(seen.length, 1, reason: 'the mask of gray $level has several values: $seen');
      return seen.single;
    }

    test('without local adjustments the render is the source', () async {
      expect(await render(docOf(const [], develop: plain), on: chart), chartPx);
      final levels = {for (var x = 0; x < kW; x++) chartPx[(10 * kW + x) * 4]};
      expect(levels.length, 256);
    });

    for (final (lo, hi, feather) in const [
      (0.2, 0.7, 0.05),
      (0.5, 0.5, 0.1),
      (0.3, 0.62, 0.0),
      (0.0, 0.4, 0.2),
      (0.6, 1.0, 0.2),
      (0.6, 1.0, 0.0),
      (0.0, 0.4, 0.0),
      (0.0, 1.0, 0.0),
    ]) {
      test('mask matches the reference: $lo–$hi, feather $feather', () async {
        final shown = await maskOf(LumCustomCurve(lo: lo, hi: hi, feather: feather));
        var worst = 0.0, full = 0, none = 0, between = 0, skipped = 0;
        for (var i = 0; i < kW * kH; i++) {
          final lum = lumAt(i);
          // With hard ends, pixels whose luma lies on one of the two lines do not count.
          if (feather < 1e-6 &&
              ((lum - (lo - kHardEdgeSlack)).abs() < 1e-5 || (hi < 1 && (lum - (hi + kHardEdgeSlack)).abs() < 1e-5))) {
            skipped++;
            continue;
          }
          final want = 255 * customRangeOf(lo, hi, feather, lum);
          final got = shown[i * 4 + 3];
          worst = math.max(worst, (got - want).abs());
          if (got == 255) {
            full++;
          } else if (got == 0) {
            none++;
          } else {
            between++;
          }
        }
        // Half a level for rounding, plus the error allowed when a GPU converts floats to 8 bits.
        expect(worst, lessThanOrEqualTo(0.5 + 0.13), reason: 'the mask differs from the reference by at most $worst levels');
        // When both ends coincide, only that one gray level is fully selected.
        expect(full, greaterThan(lo == hi ? 0 : kW * kH ~/ 50), reason: 'the case needs fully selected pixels');
        if (lo > 0 || hi < 1) expect(none, greaterThan(kW * kH ~/ 50), reason: 'the case needs unselected pixels');
        if (feather >= 0.05) expect(between, greaterThan(kW * kH ~/ 50), reason: 'the case needs transition pixels');
        expect(skipped, lessThan(kW * kH ~/ 100));
      });
    }

    test('the coverage in the effect equals the mask view; tiles match the whole image', () async {
      const curve = LumCustomCurve(lo: 0.2, hi: 0.7, feather: 0.05);
      final doc = rangeDoc(curve);
      final shown = await maskOf(curve);
      final out = await render(doc, on: chart);
      final all = await render(
        docOf([
          localOf('l_all', [linear('c_all', const Vec2(0, -2000), const Vec2(0, -1000))], {'exposure': 0.9}),
        ], develop: plain),
        on: chart,
      );
      var worst = 0.0, n = 0;
      for (var i = 0; i < kW * kH; i++) {
        var best = 0, ch = 0;
        for (var k = 0; k < 3; k++) {
          final d = (all[i * 4 + k] - chartPx[i * 4 + k]).abs();
          if (d > best) {
            best = d;
            ch = k;
          }
        }
        if (best < 40 || all[i * 4 + ch] == 255) continue;
        final implied = (out[i * 4 + ch] - chartPx[i * 4 + ch]) / (all[i * 4 + ch] - chartPx[i * 4 + ch]);
        worst = math.max(worst, (implied - shown[i * 4 + 3] / 255).abs());
        n++;
      }
      expect(n, greaterThan(kW * kH ~/ 3));
      expect(worst, lessThanOrEqualTo(0.04), reason: 'coverage in the effect and mask view differ by up to $worst');

      TileLayer.debugTileEdge = 96;
      TileLayer.debugSingleTileMaxEdge = 96;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      expect(layer.tiles.length, greaterThan(4));
      expect(differing(await render(doc, on: chart), layer, await tiles(DocRenderExecutor(shaders), doc, on: chart)), 0);
      expect(
        differing(
          await render(doc, mask: const NodeId('l_range'), on: chart),
          layer,
          await tiles(DocRenderExecutor(shaders), doc, mask: const NodeId('l_range'), on: chart),
        ),
        0,
      );
    });

    for (final preset in LumPreset.values) {
      test('each preset is a custom curve: ${preset.name}', () async {
        final r = LumPresetCurve(preset).range;
        final custom = LumCustomCurve(lo: r.lo, hi: r.hi, feather: r.feather);
        // Returns (number of pixels that differ, largest difference in levels).
        (int, int) diff(Uint8List a, Uint8List b) {
          var n = 0, worst = 0;
          for (var i = 0; i < kW * kH; i++) {
            var d = 0;
            for (var c = 0; c < 4; c++) {
              d = math.max(d, (a[i * 4 + c] - b[i * 4 + c]).abs());
            }
            if (d > 0) n++;
            worst = math.max(worst, d);
          }
          return (n, worst);
        }

        final mask = diff(await maskOf(LumPresetCurve(preset)), await maskOf(custom));
        final effect = diff(
          await render(rangeDoc(LumPresetCurve(preset)), on: chart),
          await render(rangeDoc(custom), on: chart),
        );
        // ignore: avoid_print
        print('LUMRANGE|{"preset":"${preset.name}","mask":[${mask.$1},${mask.$2}],"effect":[${effect.$1},${effect.$2}]}');
        // The formulas are equal. The limits of the presets are constants in the shader and those
        // of a custom curve are uniforms, so the compiled result may differ in the last bit.
        for (final (n, worst) in [mask, effect]) {
          expect(worst, lessThanOrEqualTo(1));
          expect(n, lessThan(kW * kH ~/ 1000));
        }
        // The curve does select a part.
        final shown = await maskOf(custom);
        final (most, least) = switch (preset) {
          LumPreset.shadows => (0, 255),
          LumPreset.midtones => (128, 0),
          LumPreset.highlights => (255, 0),
        };
        expect(onGray(shown, most), greaterThanOrEqualTo(254));
        expect(onGray(shown, least), 0);
      });
    }

    test('feather 0: both ends are included, and an upper end of 1 has no limit', () async {
      Future<Uint8List> hard(double lo, double hi) => maskOf(LumCustomCurve(lo: lo, hi: hi, feather: 0));

      var shown = await hard(0.6, 1);
      expect(onGray(shown, 255), 255, reason: '0.6–1 selects pure white');
      expect(onGray(shown, 153), 255, reason: 'gray 153 is exactly 0.6');
      expect(onGray(shown, 152), 0);

      shown = await hard(0, 0.4);
      expect(onGray(shown, 0), 255, reason: '0–0.4 selects pure black');
      expect(onGray(shown, 102), 255, reason: 'gray 102 is exactly 0.4');
      expect(onGray(shown, 103), 0);

      shown = await hard(0.2, 0.4);
      expect(onGray(shown, 51), 255, reason: 'gray 51 is exactly 0.2');
      expect(onGray(shown, 50), 0);
      expect(onGray(shown, 102), 255);
      expect(onGray(shown, 103), 0);

      shown = await hard(0, 0);
      expect(onGray(shown, 0), 255);
      expect(onGray(shown, 1), 0);
      shown = await hard(1, 1);
      expect(onGray(shown, 255), 255);
      expect(onGray(shown, 254), 0);
      // In the whole image, only pure black / pure white is selected.
      for (final (curveHi, level) in const [(0.0, 0), (1.0, 255)]) {
        final only = await hard(curveHi, curveHi);
        for (var i = 0; i < kW * kH; i++) {
          final isIt = chartPx[i * 4] == level && chartPx[i * 4 + 1] == level && chartPx[i * 4 + 2] == level;
          if (only[i * 4 + 3] != (isIt ? 255 : 0)) fail('the mask of pixel $i (${chartPx.sublist(i * 4, i * 4 + 3)}) is ${only[i * 4 + 3]}');
        }
      }
    });

    test('values for the shader: presets are 0 / 1 / 2, a custom upper end of 1 becomes 2, and with feather 0 both ends give way a little', () {
      (double, double, double, double) a(LumCurve curve) =>
          MaskFoldItem.range(LuminanceRangeComponent(id: const NodeId('lum'), curve: curve)).a;
      expect(a(const LumPresetCurve(LumPreset.shadows)), (0.0, 0.0, 0.0, 0.0));
      expect(a(const LumPresetCurve(LumPreset.midtones)), (1.0, 0.0, 0.0, 0.0));
      expect(a(const LumPresetCurve(LumPreset.highlights)), (2.0, 0.0, 0.0, 0.0));
      expect(a(const LumCustomCurve(lo: 0.2, hi: 0.7, feather: 0.05)), (3.0, 0.2, 0.7, 0.05));
      expect(a(const LumCustomCurve(lo: 0.6, hi: 1, feather: 0.2)), (3.0, 0.6, 2.0, 0.2));
      expect(a(const LumCustomCurve(lo: 0.2, hi: 0.4, feather: 0)), (3.0, 0.2 - 1e-4, 0.4 + 1e-4, 0.0));
      expect(a(const LumCustomCurve(lo: 1, hi: 1, feather: 0)), (3.0, 1 - 1e-4, 2.0, 0.0));
      expect(const LumPresetCurve(LumPreset.shadows).range, (lo: 0.0, hi: 0.0, feather: 0.75));
      expect(const LumPresetCurve(LumPreset.midtones).range, (lo: 0.5, hi: 0.5, feather: 0.5));
      expect(const LumPresetCurve(LumPreset.highlights).range, (lo: 1.0, hi: 1.0, feather: 0.75));
      expect(const LumCustomCurve(lo: 0.3, hi: 0.6, feather: 0.2).range, (lo: 0.3, hi: 0.6, feather: 0.2));
    });
  });

  test('after rotation + crop, the mask view matches the coverage in the effect', () async {
    const geometry = DocumentGeometry(
      orient: OrientGeometry(quarterTurns: 1, straighten: 4),
      crop: CropBox(x: 0.1, y: 0.08, width: 0.8, height: 0.84),
    );
    final local = localOf('l', [
      brush('b', const [Vec2(80, 80), Vec2(380, 240)], radius: 60),
      linear('g', const Vec2(cx, 40), const Vec2(cx + 30, 260), op: MaskOp.intersect),
    ], {'exposure': 1.2}, amount: 0.8);
    final doc = docOf([local]).copyWith(geometry: geometry);
    final base = await render(docOf(const []).copyWith(geometry: geometry));
    final out = await render(doc);
    final all = await render(
      docOf([
        localOf('l', [linear('c_all', const Vec2(0, -9000), const Vec2(0, -8000))], {'exposure': 1.2}),
      ]).copyWith(geometry: geometry),
    );
    final shown = await render(doc, mask: local.id);
    var worst = 0.0, n = 0;
    for (var i = 0; i < shown.length ~/ 4; i++) {
      var best = 0, ch = 0;
      for (var k = 0; k < 3; k++) {
        final d = (all[i * 4 + k] - base[i * 4 + k]).abs();
        if (d > best) {
          best = d;
          ch = k;
        }
      }
      if (best < 40 || all[i * 4 + ch] == 255) continue;
      final implied = (out[i * 4 + ch] - base[i * 4 + ch]) / (all[i * 4 + ch] - base[i * 4 + ch]);
      worst = math.max(worst, (implied - shown[i * 4 + 3] / 255).abs());
      n++;
    }
    expect(n, greaterThan(shown.length ~/ 16));
    expect(worst, lessThanOrEqualTo(0.04));
  });
}
