// Rendering of color range components (`lib/core/color/color_distance.dart` and the color distance
// block of the shaders). Also runs on devices (mask group of the device suite):
//   flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=mask
//
// - The mask matches the definition evaluated in double, for both metrics, 1–4 colors and ranges
//   from 0 to 1.
// - Stacked components (add, subtract, intersect, opacity, amount, invert) match a fold by
//   definition.
// - The coverage used by the effect matches the mask view, and tiles match the whole image. On a
//   developed photo the developed colors are compared, also for history restore and when there are
//   so many components that they are folded in two groups.
// - A color range without colors counts as if it did not exist.
// - Cache: changing the range or adding a color neither paints nor warps the brush again, and the
//   result matches the cold render.
//
// The shader computes the distance in float32, and where the transition is steep the small error
// becomes a fraction of a level. The tests therefore check that a rendered value lies between the
// values for distance ± [_dEps], with [_levelSlack] levels of slack at both ends.
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/color/color_distance.dart';
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/mask_fold.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 480, kH = 320;

/// Largest difference between a distance computed in float32 and in double.
const double _dEps = 2e-6;

/// Half a level for rounding, plus the error allowed when a GPU converts floats to 8 bits.
const double _levelSlack = 0.5 + 0.13;

/// Eight colors of the chart (0–255) that are used as samples: green, sky blue, skin, dark red,
/// gray, near black, near white, yellow.
const _anchors = [
  (77, 140, 64),
  (89, 140, 217),
  (217, 158, 133),
  (64, 13, 15),
  (128, 128, 128),
  (3, 3, 2),
  (250, 250, 245),
  (230, 200, 40),
];

/// Sample taken on color [i] of the chart: encoded values with four decimals.
List<double> _sample(int i) {
  final (r, g, b) = _anchors[i];
  return [for (final v in [r, g, b]) (v / 255 * 1e4).round() / 1e4];
}

/// Color chart. From top to bottom: a gray ramp; eight patches centered on the colors of
/// [_anchors], brighter to the right and shifting in color downward; a hue ring; random colors.
Uint8List _chart(int w, int h) {
  final rnd = math.Random(29);
  final px = Uint8List(w * h * 4);
  final top = h ~/ 8, bw = w ~/ 4, bh = h ~/ 4, hueTop = top + 2 * bh, hueH = h ~/ 6;
  int level(double v) => v.round().clamp(0, 255);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final List<int> c;
      if (y < top) {
        final gray = x * 256 ~/ w;
        c = [gray, gray, gray];
      } else if (y < hueTop) {
        final row = (y - top) ~/ bh, col = math.min(x ~/ bw, 3);
        final (r, g, b) = _anchors[row * 4 + col];
        final gain = 1 + 0.5 * (x - col * bw - bw / 2) / (bw / 2);
        final shift = 40 * (y - top - row * bh - bh / 2) / (bh / 2);
        c = [level(r * gain + shift), level(g * gain - shift / 2), level(b * gain - shift / 2)];
      } else if (y < hueTop + hueH) {
        final hue = 6.0 * x / w, value = 0.35 + 0.65 * (y - hueTop) / hueH;
        double channel(double shift) {
          final k = (shift + hue) % 6;
          return value * (1 - 0.8 * math.max(0, math.min(math.min(k, 4 - k), 1)));
        }

        c = [level(255 * channel(5)), level(255 * channel(3)), level(255 * channel(1))];
      } else {
        c = [rnd.nextInt(256), rnd.nextInt(256), rnd.nextInt(256)];
      }
      px.setRange((y * w + x) * 4, (y * w + x) * 4 + 4, [...c, 255]);
    }
  }
  return px;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Interval that contains the x of a component at a pixel.
typedef _Span = ({double lo, double hi});

const _Span _one = (lo: 1, hi: 1);

/// The mask fold by definition (header of mask_compose.frag), computed separately for both ends of
/// the interval. Add and intersect increase with x, subtract decreases, and all three increase with
/// c.
_Span _fold(List<(MaskOp, double, _Span)> items, double amount, bool invert) {
  var lo = 0.0, hi = 0.0;
  for (final (op, o, x) in items) {
    final xl = x.lo * o, xh = x.hi * o;
    switch (op) {
      case MaskOp.add:
        lo = lo + (1 - lo) * xl;
        hi = hi + (1 - hi) * xh;
      case MaskOp.subtract:
        lo = lo * (1 - xh);
        hi = hi * (1 - xl);
      case MaskOp.intersect:
        lo = lo * (1 - o + xl);
        hi = hi * (1 - o + xh);
    }
  }
  if (invert) (lo, hi) = (1 - hi, 1 - lo);
  return (lo: lo * amount, hi: hi * amount);
}

void main() {
  late ShaderRegistry shaders;
  late Uint8List chartPx;
  late ui.Image chartImage;
  late CanonicalSource chart;
  final info = sourceOf(kW, kH);
  // Without develop and geometry, at LOD 0, the developed image is the source image.
  const plain = DevelopParams();

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    chartPx = _chart(kW, kH);
    chartImage = await sourceImageOf(chartPx, kW, kH);
    chart = CanonicalSource(chartImage, info);
  });
  tearDownAll(() => chartImage.dispose());
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  EditDocument docOf(List<LocalAdjustment> locals, {DevelopParams develop = plain}) =>
      EditDocument(source: info, develop: develop, locals: locals);

  DocRenderRequest request(EditDocument doc, {NodeId? mask, DocPurpose? purpose}) => DocRenderRequest(
    document: doc,
    purpose: purpose ?? (mask == null ? DocPurpose.viewport : DocPurpose.maskView),
    maskLocal: mask,
    source: chart,
    outputLod: 0,
  );

  Future<Uint8List> render(EditDocument doc, {NodeId? mask, DocPurpose? purpose}) async {
    final r = await DocRenderExecutor(shaders).render(request(doc, mask: mask, purpose: purpose));
    try {
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument doc, {NodeId? mask}) async {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
    final images = <TileId, ui.Image>{};
    try {
      await ex.renderTiles(request(doc, mask: mask), layer.tiles, (id, img) => images[id] = img);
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

  ColorRangeComponent color(
    String id,
    List<int> picks, {
    double range = 0.5,
    ColorMetric metric = ColorMetric.ycc,
    MaskOp op = MaskOp.add,
    double opacity = 1,
  }) => ColorRangeComponent(
    id: NodeId(id),
    op: op,
    opacity: opacity,
    samples: [for (final i in picks) _sample(i)],
    range: range,
    metric: metric,
  );

  /// A gradient that is 1 everywhere (the whole image lies past its end).
  const everywhere = LinearGradientComponent(
    id: NodeId('c_all'),
    op: MaskOp.add,
    start: Vec2(0, -2000),
    end: Vec2(0, -1000),
  );
  BrushComponent brush(String id, List<Vec2> pts, {double radius = 70}) => BrushComponent(
    id: NodeId(id),
    op: MaskOp.add,
    strokes: [strokeOf('s_$id', pts, radius: radius, hardness: 0.4)],
  );

  /// Distance from pixel [i] of [on] (the chart by default) to the nearest color of [c].
  double distanceAt(ColorRangeComponent c, int i, [Uint8List? on]) {
    final px = on ?? chartPx;
    final p = colorFeature(c.metric, px[i * 4] / 255, px[i * 4 + 1] / 255, px[i * 4 + 2] / 255);
    var d = double.infinity;
    for (final s in c.samples) {
      d = math.min(d, colorDistance(c.metric, p, colorFeature(c.metric, s[0], s[1], s[2])));
    }
    return d;
  }

  _Span spanAt(ColorRangeComponent c, int i, [Uint8List? on]) {
    final band = colorRangeBand(c.metric, c.range);
    final d = distanceAt(c, i, on);
    return (lo: colorRangeSelect(d + _dEps, band), hi: colorRangeSelect(d - _dEps, band));
  }

  /// Checks the mask view [shown] against the interval [want] of every pixel. Returns statistics:
  /// the largest distance to the interval in levels, and the number of fully selected, unselected
  /// and transition pixels.
  Map<String, Object> compare(String name, Uint8List shown, _Span Function(int i) want, double Function(int i) exact) {
    var outside = 0.0, farthest = 0.0, full = 0, none = 0, between = 0;
    String? first;
    for (var i = 0; i < kW * kH; i++) {
      final got = shown[i * 4 + 3];
      final span = want(i);
      final over = math.max(255 * span.lo - _levelSlack - got, got - 255 * span.hi - _levelSlack);
      if (over > 0) {
        first ??=
            '(${i % kW}, ${i ~/ kW}): mask $got, expected ${(255 * span.lo).toStringAsFixed(3)}–${(255 * span.hi).toStringAsFixed(3)}';
      }
      outside = math.max(outside, over);
      farthest = math.max(farthest, (got - 255 * exact(i)).abs());
      if (got == 255) {
        full++;
      } else if (got == 0) {
        none++;
      } else {
        between++;
      }
    }
    final stats = <String, Object>{
      'case': name,
      'farthest': double.parse(farthest.toStringAsFixed(4)),
      'full': full,
      'none': none,
      'between': between,
    };
    // ignore: avoid_print
    print('COLORREF|${jsonEncode(stats)}');
    expect(first, isNull, reason: '$name: $first (outside by up to ${outside.toStringAsFixed(3)} levels)');
    return stats;
  }

  test('without local adjustments the render is the chart', () async {
    expect(await render(docOf(const [])), chartPx);
  });

  group('mask matches the definition', () {
    for (final (metric, picks, range) in const [
      (ColorMetric.ycc, [0], 0.0),
      (ColorMetric.ycc, [0], 0.25),
      (ColorMetric.ycc, [0], 0.5),
      (ColorMetric.ycc, [0], 0.75),
      (ColorMetric.ycc, [0], 1.0),
      (ColorMetric.ycc, [1, 2], 0.5),
      (ColorMetric.ycc, [7, 3, 1], 0.3),
      (ColorMetric.ycc, [0, 1, 2, 3], 0.0),
      (ColorMetric.ycc, [0, 1, 2, 3], 0.5),
      (ColorMetric.ycc, [4, 5, 6, 7], 1.0),
      (ColorMetric.ycc, [4], 0.5),
      (ColorMetric.ycc, [5], 0.5),
      (ColorMetric.ycc, [6], 0.5),
      (ColorMetric.srgb, [0], 0.0),
      (ColorMetric.srgb, [2], 0.5),
      (ColorMetric.srgb, [1], 1.0),
      (ColorMetric.srgb, [3, 4, 5, 7], 0.5),
    ]) {
      test('${metric.name}, colors $picks, range $range', () async {
        final c = color('col', picks, range: range, metric: metric);
        final doc = docOf([localOf('l', [c], {'exposure': 0.9})]);
        final band = colorRangeBand(metric, range);
        final stats = compare(
          '${metric.name}$picks@$range',
          await render(doc, mask: const NodeId('l')),
          (i) => spanAt(c, i),
          (i) => colorRangeSelect(distanceAt(c, i), band),
        );
        // With a small range, only pixels within a few levels of the sampled color are selected.
        final few = range < 0.3 ? 0 : 300;
        expect(stats['full'] as int, greaterThan(few), reason: 'the case needs fully selected pixels');
        expect(stats['between'] as int, greaterThan(few), reason: 'the case needs transition pixels');
        expect(stats['none'] as int, greaterThan(kW * kH ~/ 4), reason: 'the case needs unselected pixels');
      });
    }

    test('a sampled color itself is always fully selected, even with range 0', () async {
      for (final metric in ColorMetric.values) {
        final c = color('col', const [0, 1, 2, 3], range: 0, metric: metric);
        final shown = await render(docOf([localOf('l', [c], {'exposure': 0.9})]), mask: const NodeId('l'));
        for (final pick in const [0, 1, 2, 3]) {
          final (r, g, b) = _anchors[pick];
          var seen = 0;
          for (var i = 0; i < kW * kH; i++) {
            if (chartPx[i * 4] != r || chartPx[i * 4 + 1] != g || chartPx[i * 4 + 2] != b) continue;
            seen++;
            expect(shown[i * 4 + 3], 255, reason: '${metric.name}: color $pick at (${i % kW}, ${i ~/ kW})');
          }
          expect(seen, greaterThan(0), reason: 'the chart must contain color $pick');
        }
      }
    });
  });

  group('stacked components match a fold by definition', () {
    final stacks = <String, List<MaskComponent>>{
      'whole image ∩ color': [everywhere, color('a', const [0, 1], op: MaskOp.intersect, opacity: 0.8)],
      'four color ranges': [
        color('a', const [0, 1], opacity: 0.8),
        color('b', const [2], range: 0.7),
        color('c', const [4], range: 1, metric: ColorMetric.srgb, op: MaskOp.subtract, opacity: 0.6),
        color('d', const [7, 0], range: 0.6, op: MaskOp.intersect, opacity: 0.7),
      ],
    };
    for (final e in stacks.entries) {
      for (final (amount, invert) in const [(1.0, false), (0.9, true)]) {
        test('${e.key}, amount $amount${invert ? ', inverted' : ''}', () async {
          final doc = docOf([localOf('l', e.value, {'exposure': 0.9}, amount: amount, invert: invert)]);
          _Span at(int i, {required bool exact}) => _fold([
            for (final c in e.value)
              (
                c.op,
                c.opacity,
                switch (c) {
                  ColorRangeComponent() when exact => () {
                    final x = colorRangeSelect(distanceAt(c, i), colorRangeBand(c.metric, c.range));
                    return (lo: x, hi: x);
                  }(),
                  ColorRangeComponent() => spanAt(c, i),
                  _ => _one,
                },
              ),
          ], amount, invert);
          final stats = compare(
            '${e.value.length}comps@$amount${invert ? 'i' : ''}',
            await render(doc, mask: const NodeId('l')),
            (i) => at(i, exact: false),
            (i) => at(i, exact: true).lo,
          );
          expect(stats['between'] as int, greaterThan(kW * kH ~/ 50), reason: 'the case needs transition pixels');
        });
      }
    }
  });

  group('effect', () {
    final stroke = brush('b', const [Vec2(40, 60), Vec2(240, 160), Vec2(440, 250)], radius: 110);
    final picked = color('col', const [0, 1, 2, 7], range: 0.7, op: MaskOp.intersect);

    test('the coverage used by the effect matches the mask view', () async {
      final doc = docOf([localOf('l', [stroke, picked], {'exposure': 0.9})]);
      final shown = await render(doc, mask: const NodeId('l'));
      final out = await render(doc);
      final all = await render(docOf([localOf('l_all', [everywhere], {'exposure': 0.9})]));
      var worst = 0.0, n = 0, selected = 0;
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
        if (shown[i * 4 + 3] > 128) selected++;
      }
      expect(n, greaterThan(kW * kH ~/ 3));
      expect(selected, greaterThan(kW * kH ~/ 50), reason: 'the case needs selected pixels');
      expect(worst, lessThanOrEqualTo(0.04), reason: 'coverage in the effect and mask view differ by up to $worst');
    });

    // Develop parameters plus an earlier local adjustment that changes the picture, so that the
    // developed image is neither the source nor the input of this local adjustment.
    const develop = DevelopParams(exposure: 0.5, contrast: 20, saturation: 30);
    const l = NodeId('l');
    const snap = NodeId('h_e');
    final before = localOf('l_before', [
      const LinearGradientComponent(id: NodeId('c_before'), start: Vec2(0, -2000), end: Vec2(0, -1000)),
    ], {'exposure': -0.7});
    EditDocument of(List<MaskComponent> comps, {bool restore = false}) => EditDocument(
      source: info,
      develop: develop,
      locals: [
        before,
        restore
            ? LocalAdjustment(id: l, components: comps, effect: const HistoryRestoreEffect(snap))
            : localOf('l', comps, {'exposure': 0.9}),
      ],
      snapshots: {
        snap: HistorySnapshot(
          label: 'e',
          at: DateTime.utc(2026, 1, 2),
          fromRevision: 2,
          develop: const DevelopParams(exposure: -1.5, saturation: -40),
        ),
      },
    );

    /// The developed image, and a color range with two colors sampled on it (centers of the green
    /// and skin patches).
    Future<(Uint8List, ColorRangeComponent)> pickOnDeveloped() async {
      // Whether a local adjustment is active changes the dither of the develop pass, so render a
      // document that has one.
      final developed = await render(of(const [everywhere]), purpose: DocPurpose.developedSample);
      expect(developed, isNot(chartPx));
      List<double> pick(int col, int row) {
        final i = (kH ~/ 8 + row * (kH ~/ 4) + kH ~/ 8) * kW + col * (kW ~/ 4) + kW ~/ 8;
        return [for (var k = 0; k < 3; k++) (developed[i * 4 + k] / 255 * 1e4).round() / 1e4];
      }

      final c = ColorRangeComponent(
        id: const NodeId('col'),
        op: MaskOp.add,
        samples: [pick(0, 0), pick(2, 0)],
        range: 0.6,
      );
      return (developed, c);
    }

    /// Checks that the effect [out] uses the mask shown in [shown]: fully selected pixels equal
    /// those with everything selected ([all]), unselected pixels equal those without this local
    /// adjustment ([base]).
    void expectFollows(Uint8List out, Uint8List shown, Uint8List all, Uint8List base) {
      var asAll = 0, asBase = 0;
      for (var i = 0; i < kW * kH; i++) {
        final same = shown[i * 4 + 3] == 255 ? all : (shown[i * 4 + 3] == 0 ? base : null);
        if (same == null) continue;
        for (var k = 0; k < 3; k++) {
          // A mask shown as 255 can be slightly below 1, and the output of the previous local
          // adjustment is not dithered when none follows.
          expect((out[i * 4 + k] - same[i * 4 + k]).abs(), lessThanOrEqualTo(1), reason: '(${i % kW}, ${i ~/ kW}) channel $k');
        }
        identical(same, all) ? asAll++ : asBase++;
      }
      expect(asAll, greaterThan(300));
      expect(asBase, greaterThan(kW * kH ~/ 4));
    }

    test('developed photo: compares the developed colors, not those of the source', () async {
      final (developed, c) = await pickOnDeveloped();
      final doc = of([c]);
      expect(await render(doc, purpose: DocPurpose.developedSample), developed);
      final band = colorRangeBand(c.metric, c.range);
      final shown = await render(doc, mask: l);
      final stats = compare(
        'developed',
        shown,
        (i) => spanAt(c, i, developed),
        (i) => colorRangeSelect(distanceAt(c, i, developed), band),
      );
      expect(stats['full'] as int, greaterThan(300));
      expect(stats['between'] as int, greaterThan(300));
      var apart = 0;
      for (var i = 0; i < kW * kH; i++) {
        if ((shown[i * 4 + 3] - 255 * colorRangeSelect(distanceAt(c, i), band)).abs() > 64) apart++;
      }
      expect(apart, greaterThan(300), reason: 'comparing the source colors should give a clearly different result');

      // The effect uses the same image.
      expectFollows(
        await render(doc),
        shown,
        await render(of(const [everywhere])),
        await render(docOf([before], develop: develop)),
      );
    });

    test('history restore: its mask uses the developed image too', () async {
      final (_, c) = await pickOnDeveloped();
      final doc = of([c], restore: true);
      final all = await render(of(const [everywhere], restore: true));
      final base = await render(docOf([before], develop: develop));
      var changed = 0;
      for (var i = 0; i < kW * kH * 4; i++) {
        if ((all[i] - base[i]).abs() > 8) changed++;
      }
      expect(changed, greaterThan(kW * kH), reason: 'the picture of the snapshot must differ clearly from the current one');
      expectFollows(await render(doc), await render(doc, mask: l), all, base);
    });

    test('more components than one pass can fold: the group folded first uses the developed image too', () async {
      final (_, c) = await pickOnDeveloped();
      // Gradients that are 0 everywhere (the whole image lies before their start). Adding them
      // keeps the mask and only pushes the number of components beyond one pass.
      final comps = <MaskComponent>[
        c,
        for (var i = 0; i < kMaskFoldComponents; i++)
          LinearGradientComponent(id: NodeId('c_none$i'), start: const Vec2(0, 5000), end: const Vec2(0, 6000)),
      ];
      final groups = maskFoldGroups(comps);
      expect(groups.length, 2);
      expect(groups.first, contains(c));
      final one = of([c]), many = of(comps);
      // The intermediate has 8 bits: the mask is off by at most half a level and the effect by less
      // than 1.
      void close(Uint8List a, Uint8List b, String what) {
        for (var i = 0; i < a.length; i++) {
          if ((a[i] - b[i]).abs() > 1) fail('$what: (${(i ~/ 4) % kW}, ${(i ~/ 4) ~/ kW}) channel ${i % 4}, ${a[i]} against ${b[i]}');
        }
      }

      close(await render(many, mask: l), await render(one, mask: l), 'mask view');
      close(await render(many), await render(one), 'effect');
    });

    test('tiles match the whole image (effect and mask view)', () async {
      final doc = docOf([localOf('l', [stroke, picked], {'exposure': 0.9})]);
      TileLayer.debugTileEdge = 96;
      TileLayer.debugSingleTileMaxEdge = 96;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      expect(layer.tiles.length, greaterThan(4));
      expect(differing(await render(doc), layer, await tiles(DocRenderExecutor(shaders), doc)), 0);
      expect(differing(await render(doc, mask: l), layer, await tiles(DocRenderExecutor(shaders), doc, mask: l)), 0);
    });
  });

  group('without colors', () {
    const l = NodeId('l');
    const empty = ColorRangeComponent(id: NodeId('col'));
    final stroke = brush('b', const [Vec2(60, 80), Vec2(300, 160), Vec2(420, 260)]);
    List<(String, int)> nodesOf(EditDocument doc, {NodeId? mask}) => [
      for (final n in DocGraphBuilder.build(doc, maskLocal: mask).nodes) (n.id, n.fp),
    ];

    for (final op in MaskOp.values) {
      for (final invert in [false, true]) {
        test('next to a brush (${op.name}${invert ? ', inverted' : ''}): graph, keys, picture and mask view are as if it did not exist', () async {
          final withIt = docOf([localOf('l', [stroke, empty.copyWith(op: op)], {'exposure': 0.9}, invert: invert)]);
          final without = docOf([localOf('l', [stroke], {'exposure': 0.9}, invert: invert)]);
          expect(nodesOf(withIt), nodesOf(without));
          expect(nodesOf(withIt, mask: l), nodesOf(without, mask: l));
          final layer = DocRenderExecutor.outputLayer(withIt, DocPurpose.viewport, 0);
          final ex = DocRenderExecutor(shaders);
          expect(await ex.tileKeys(request(withIt), layer.tiles), await ex.tileKeys(request(without), layer.tiles));
          final out = await render(withIt);
          expect(out, await render(without));
          expect(out, isNot(chartPx), reason: 'the effect of the brush is still there');
          expect(await render(withIt, mask: l), await render(without, mask: l));
        });
      }
    }

    for (final invert in [false, true]) {
      test('alone${invert ? ', inverted' : ''}: the whole local adjustment has no effect', () async {
        final doc = docOf([localOf('l', [empty.copyWith(op: MaskOp.add)], {'exposure': 0.9}, invert: invert)]);
        expect(nodesOf(doc), nodesOf(docOf(const [])));
        expect(await render(doc), chartPx);
        expect(DocGraphBuilder.build(doc, maskLocal: l).maskEnd, isEmpty, reason: 'there is no mask to show');
      });
    }

    test('takes effect with the first color', () async {
      final doc = docOf([localOf('l', [color('col', const [0])], {'exposure': 0.9})]);
      expect(nodesOf(doc).map((n) => n.$1), contains('range:l:col'));
      expect(await render(doc), isNot(chartPx));
    });
  });

  test('cache: changing the range, adding a color or switching the operation neither paints nor warps the brush again, and the result matches the cold render', () async {
    TileLayer.debugTileEdge = 96;
    TileLayer.debugSingleTileMaxEdge = 96;
    final cache = TileCache(availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final stroke = brush('b', const [Vec2(60, 80), Vec2(300, 160), Vec2(420, 260)]);

    Future<int> step(String what, ColorRangeComponent c) async {
      final doc = docOf([localOf('l', [stroke, c], {'exposure': 0.8})]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final w0 = ex.debugRunsOf(DocNodeKind.coverageWarp), s0 = ex.debugStrokesDrawn;
      final t = await tiles(ex, doc);
      expect(differing(await render(doc), layer, t), 0, reason: what);
      expect(ex.debugStrokesDrawn - s0, what == 'cold' ? greaterThan(0) : 0, reason: '$what: strokes are not painted again');
      return ex.debugRunsOf(DocNodeKind.coverageWarp) - w0;
    }

    final n = DocRenderExecutor.outputLayer(docOf(const []), DocPurpose.viewport, 0).tiles.length;
    final first = color('col', const [0], op: MaskOp.intersect);
    expect(await step('cold', first), n, reason: 'the brush is warped once per tile');
    expect(await step('range', first.copyWith(range: 0.8)), 0);
    expect(await step('add a color', first.copyWith(samples: [_sample(0), _sample(2)])), 0);
    expect(await step('operation and opacity', first.copyWith(op: MaskOp.subtract, opacity: 0.6)), 0);
    expect(await step('change back', first), 0);
  });
}
