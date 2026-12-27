// `history_apply.frag` (the pass of history restore) against an independent Dart reference (mask
// group of the device suite): the mask fold, whose code is identical to the one in local_apply.frag
// (brush / raster coverage, linear / radial gradient, luminance range, color range; add / subtract
// / intersect, opacity, amount, invert), mix(in, snap, c) and quantization to 8 bits. The reference
// follows the definition in the header of mask_compose.frag with double. Comparing two renders
// would not do, as some mobile GPU compilers silently miscompile a kind of valid loop in the same
// way both times.
//
// The pass ends with quantize8Near and writes exact 8-bit values, so the GPU's conversion to 8 bits
// does not matter. Limits:
// - Dither off: at most 0.5 + [_floatSlack] levels from the unrounded reference v·255, v = mix(in,
//   snap, c). A change below 1/8 level outputs the input, which is also within this limit.
// - Dither on: at most 0.5 + [_ditherAmp] + [_floatSlack] levels (see lib/render/dither.dart for
//   the amplitude).
// - Pixels with mask 0 equal the input bit for bit and pixels with mask 1 equal the snapshot, with
//   and without dither.
// - References that fold only the first few components are clearly different, so a loop with too
//   few iterations is detected.
//
// Each test prints a line `HISTREF|{json}`. When there are so many components that they are folded
// in groups (maskFoldGroups), mask_compose.frag draws the results of the first groups; that is not
// tested here.
//   Host: fvm flutter test test/render/v2/history_apply_reference_test.dart
//   Device: flutter run test/device/render_v2_device_suite.dart -d <android device>
//   --dart-define=SUITE=mask
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/color/color_distance.dart';
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/mask_fold.dart';
import 'package:lightkiln/render/graph/v2/named_uniforms.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/range_mask_reference.dart';
import '../../helpers/render_helpers.dart';

/// Margin for floating-point arithmetic, in levels: the shader computes mask and mix with float32,
/// the reference with double.
const double _floatSlack = 0.02;

/// Amplitude of the dither in levels: ±(0.5 − 1/64).
const double _ditherAmp = 0.5 - 1 / 64;

/// Canvas size, with odd sides so that texel centers do not fall on powers of 2.
const int _w = 67, _h = 45;

Future<ui.Image> _toImage(Uint8List rgba) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, _w, _h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Opaque random colors.
Uint8List _randomRgb(int seed) {
  final r = math.Random(seed);
  final px = Uint8List(_w * _h * 4);
  for (var i = 0; i < px.length; i += 4) {
    for (var c = 0; c < 3; c++) {
      px[i + c] = r.nextInt(256);
    }
    px[i + 3] = 255;
  }
  return px;
}

/// Coverage: about [zeros] of the pixels are 0, [ones] are 255 and the rest is random.
Uint8List _coverage(int seed, {double zeros = 0.25, double ones = 0.25}) {
  final r = math.Random(seed);
  return Uint8List.fromList([
    for (var i = 0; i < _w * _h; i++)
      switch (r.nextDouble()) {
        final u when u < zeros => 0,
        final u when u < zeros + ones => 255,
        _ => r.nextInt(256),
      },
  ]);
}

/// A component: textured ([coverage], one byte per pixel), analytic (source, a and b of
/// [MaskFoldItem]) or a color range ([color]).
final class _Comp {
  final MaskOp op;
  final double opacity;
  final Uint8List? coverage;
  final double source;
  final (double, double, double, double) a, b;
  final ColorRangeComponent? color;

  const _Comp.texture(Uint8List this.coverage, {this.op = MaskOp.add, this.opacity = 1})
    : source = 0,
      a = (0, 0, 0, 0),
      b = (0, 0, 0, 0),
      color = null;

  const _Comp.analytic(this.op, this.opacity, this.source, this.a, [this.b = (0, 0, 0, 0)])
    : coverage = null,
      color = null;

  _Comp.color(ColorRangeComponent this.color)
    : op = color.op,
      opacity = color.opacity,
      coverage = null,
      source = MaskFoldItem.kColor,
      a = (0, 0, 0, 0),
      b = (0, 0, 0, 0);

  /// Value x before the fold (linearMask / radialMask / rangeMask in mask_compose.frag; textured
  /// components read .a). [px] and [py] are the L0 output position.
  double x(int i, int j, double px, double py, Uint8List developed) {
    if (coverage case final cov?) return cov[j * _w + i] / 255;
    if (color case final c?) {
      final k = (j * _w + i) * 4;
      final p = colorFeature(c.metric, developed[k] / 255, developed[k + 1] / 255, developed[k + 2] / 255);
      var d = double.infinity;
      for (final s in c.samples) {
        d = math.min(d, colorDistance(c.metric, p, colorFeature(c.metric, s[0], s[1], s[2])));
      }
      return colorRangeSelect(d, colorRangeBand(c.metric, c.range));
    }
    if (source == MaskFoldItem.kLinear) {
      final dx = a.$3 - a.$1, dy = a.$4 - a.$2;
      final lenSq = dx * dx + dy * dy;
      if (lenSq < 1e-12) return 0;
      return glslSmoothstep(0, 1, ((px - a.$1) * dx + (py - a.$2) * dy) / lenSq);
    }
    if (source == MaskFoldItem.kRadial) {
      final lx0 = px - a.$1, ly0 = py - a.$2;
      final lx = b.$1 * lx0 - b.$2 * ly0, ly = b.$2 * lx0 + b.$1 * ly0;
      final rx = math.max(a.$3, 1e-3), ry = math.max(a.$4, 1e-3);
      final d = lx * lx / (rx * rx) + ly * ly / (ry * ry);
      final feather = b.$3.clamp(0.0, 1.0);
      final inside = feather < 1e-6 ? glslStep(d, 1) : 1 - glslSmoothstep(1 - feather, 1, d);
      return b.$4 > 0.5 ? 1 - inside : inside;
    }
    final k = (j * _w + i) * 4;
    final lum = 0.2126 * developed[k] / 255 + 0.7152 * developed[k + 1] / 255 + 0.0722 * developed[k + 2] / 255;
    return rangeMaskOf(a, lum);
  }
}

/// Settings of one draw: components, amount, invert, LOD (2^[k]) and the origin of the rectangle in
/// the output layer.
final class _Setup {
  final List<_Comp> comps;
  final double amount;
  final bool invert;
  final int k, ox, oy;
  const _Setup(this.comps, {this.amount = 1, this.invert = false, this.k = 0, this.ox = 0, this.oy = 0});

  /// Mask at pixel (i, j) as defined in the header of mask_compose.frag: starting from c = 0, c ←
  /// op(c, o·x) for each component, then invert and multiply by the amount. With [count], folds
  /// only that many components.
  double fold(int i, int j, Uint8List developed, {int? count}) {
    final s = (1 << k).toDouble();
    final px = (i + 0.5) * s + ox * s, py = (j + 0.5) * s + oy * s;
    var c = 0.0;
    final n = count ?? comps.length;
    for (var m = 0; m < n; m++) {
      final comp = comps[m];
      final o = comp.opacity.clamp(0.0, 1.0);
      final x = comp.x(i, j, px, py, developed).clamp(0.0, 1.0) * o;
      c = switch (comp.op) {
        MaskOp.add => c + (1 - c) * x,
        MaskOp.subtract => c * (1 - x),
        MaskOp.intersect => c * (1 - o + x),
      };
      c = c.clamp(0.0, 1.0);
    }
    if (invert) c = 1 - c;
    return (c * amount.clamp(0.0, 1.0)).clamp(0.0, 1.0);
  }
}

void main() {
  late ShaderRegistry shaders;
  late Uint8List input, snapshot, developed;
  late ui.Image inputImage, snapshotImage, developedImage;
  setUpAll(() async {
    shaders = await loadShaderRegistry();
    input = _randomRgb(11);
    snapshot = _randomRgb(23);
    developed = _randomRgb(37);
    inputImage = await _toImage(input);
    snapshotImage = await _toImage(snapshot);
    developedImage = await _toImage(developed);
  });
  tearDownAll(() {
    inputImage.dispose();
    snapshotImage.dispose();
    developedImage.dispose();
  });

  Future<Uint8List> render(_Setup s, {required bool dither}) async {
    final textures = <ui.Image>[];
    try {
      final items = <MaskFoldItem>[];
      for (final c in s.comps) {
        if (c.coverage case final cov?) {
          final rgba = Uint8List(_w * _h * 4);
          for (var i = 0; i < cov.length; i++) {
            rgba.fillRange(i * 4, i * 4 + 4, cov[i]);
          }
          final img = await _toImage(rgba);
          textures.add(img);
          items.add(MaskFoldItem.texture(img, op: c.op, opacity: c.opacity));
        } else if (c.color case final color?) {
          items.add(MaskFoldItem.color(color));
        } else {
          items.add(MaskFoldItem.analytic(c.op, c.opacity, c.source, c.a, c.b));
        }
      }
      final u = NamedUniforms.of(shaders, ShaderId.historyApply);
      u.vec2('uSize', _w.toDouble(), _h.toDouble());
      bindMaskFold(
        u,
        items: items,
        rect: TileRect(s.ox, s.oy, s.ox + _w, s.oy + _h),
        lodScale: (1 << s.k).toDouble(),
        amount: s.amount,
        invert: s.invert,
        placeholder: inputImage,
        developed: developedImage,
      );
      bindDither(u, DitherSalt.local(0), originX: s.ox, originY: s.oy, enabled: dither);
      u.sampler('uInput', inputImage);
      u.sampler('uSnapshot', snapshotImage);
      u.debugExpectAll(shaderUniformNames[ShaderId.historyApply]!);
      final out = await passToImage(u, _w, _h);
      try {
        return await _bytes(out);
      } finally {
        out.dispose();
      }
    } finally {
      for (final t in textures) {
        t.dispose();
      }
    }
  }

  /// Compares every pixel with the reference and returns statistics, including for each count in
  /// [alts] the number of pixels where folding only that many components clearly differs.
  Future<Map<String, Object>> check(String name, _Setup s, {required bool dither, List<int> alts = const []}) async {
    final got = await render(s, dither: dither);
    final bound = 0.5 + (dither ? _ditherAmp : 0) + _floatSlack;
    var farthest = 0.0, zeros = 0, ones = 0, values = 0;
    final apart = List<int>.filled(alts.length, 0);
    String? first;
    for (var j = 0; j < _h; j++) {
      for (var i = 0; i < _w; i++) {
        final c = s.fold(i, j, developed);
        final at = (j * _w + i) * 4;
        if (c == 0) zeros++;
        if (c == 1) ones++;
        final altC = [for (final n in alts) s.fold(i, j, developed, count: n)];
        final altApart = List<bool>.filled(alts.length, false);
        for (var ch = 0; ch < 3; ch++) {
          final inV = input[at + ch] / 255, snapV = snapshot[at + ch] / 255;
          final v = inV * (1 - c) + snapV * c;
          final g = got[at + ch];
          final d = (g - v * 255).abs();
          values++;
          if (d > farthest) farthest = d;
          if (d > bound) first ??= '($i, $j) channel $ch: output $g, reference ${(v * 255).toStringAsFixed(3)} (c = ${c.toStringAsFixed(5)})';
          if (c == 0 && g != input[at + ch]) first ??= '($i, $j) channel $ch: mask 0, output $g ≠ input ${input[at + ch]}';
          if (c == 1 && g != snapshot[at + ch]) first ??= '($i, $j) channel $ch: mask 1, output $g ≠ snapshot ${snapshot[at + ch]}';
          for (var a = 0; a < alts.length; a++) {
            final va = inV * (1 - altC[a]) + snapV * altC[a];
            if ((va - v).abs() * 255 > 2) altApart[a] = true;
          }
        }
        if (got[at + 3] != 255) first ??= '($i, $j): alpha ${got[at + 3]}';
        for (var a = 0; a < alts.length; a++) {
          if (altApart[a]) apart[a]++;
        }
      }
    }
    final stats = <String, Object>{
      'case': name,
      'dither': dither,
      'values': values,
      'farthest': double.parse(farthest.toStringAsFixed(4)),
      'maskZero': zeros,
      'maskOne': ones,
      'altApart': apart,
    };
    // ignore: avoid_print
    print('HISTREF|${jsonEncode(stats)}');
    expect(first, isNull, reason: '$name (dither ${dither ? 'on' : 'off'}): $first');
    return stats;
  }

  // One brush component (add, opacity 1): the mask is the coverage, 0 → input, 255 → snapshot, and
  // the reverse when inverted.
  final brushOnly = _Setup([_Comp.texture(_coverage(101))]);
  for (final invert in [false, true]) {
    for (final dither in [false, true]) {
      test('brush coverage${invert ? ' (inverted)' : ''}: exactly input / snapshot at 0 / 255, mix in between (dither ${dither ? 'on' : 'off'})', () async {
        final s = _Setup(brushOnly.comps, invert: invert);
        final stats = await check('brush${invert ? 'Inverted' : ''}', s, dither: dither);
        final pixels = _w * _h;
        expect(stats['maskZero'] as int, greaterThan(pixels ~/ 8), reason: 'some pixels must have mask 0');
        expect(stats['maskOne'] as int, greaterThan(pixels ~/ 8), reason: 'some pixels must have mask 1');
      });
    }
  }

  // Six components, three of them textured: add / subtract / intersect, opacity, linear and radial
  // gradient, luminance range; amount and invert.
  final mixed = [
    _Comp.texture(_coverage(201), opacity: 0.9),
    const _Comp.analytic(MaskOp.subtract, 0.7, MaskFoldItem.kLinear, (5, 5, 60, 40)),
    _Comp.analytic(MaskOp.intersect, 0.8, MaskFoldItem.kRadial, (33, 22, 25, 15), (math.cos(-0.4), math.sin(-0.4), 0.5, 0)),
    const _Comp.analytic(MaskOp.add, 0.6, MaskFoldItem.kRange, (3, 0.3, 0.7, 0.1)),
    _Comp.texture(_coverage(202, zeros: 0.5, ones: 0)),
    _Comp.texture(_coverage(203, zeros: 0, ones: 0.1), op: MaskOp.intersect, opacity: 0.5),
  ];
  for (final (amount, invert) in const [(1.0, false), (0.6, false), (1.0, true), (0.7, true)]) {
    for (final dither in [false, true]) {
      test('six components: amount $amount${invert ? ', inverted' : ''} (dither ${dither ? 'on' : 'off'})', () async {
        final s = _Setup(mixed, amount: amount, invert: invert);
        final stats = await check('mixed', s, dither: dither, alts: [1, mixed.length - 1]);
        final apart = stats['altApart'] as List<int>;
        final pixels = _w * _h;
        expect(apart[0], greaterThan(pixels ~/ 4), reason: 'folding only the first component should be clearly different');
        expect(apart[1], greaterThan(pixels ~/ 4), reason: 'leaving out the last component should be clearly different');
      });
    }
  }

  // The three presets of the luminance range, as the only component.
  for (final preset in const [0.0, 1.0, 2.0]) {
    test('luminance range: preset ${preset.toInt()}', () async {
      final s = _Setup([_Comp.analytic(MaskOp.add, 1, MaskFoldItem.kRange, (preset, 0, 0, 0))]);
      await check('range$preset', s, dither: false);
    });
  }

  // Color range, which reads the image after develop, with colors taken from a few pixels of it:
  // alone and folded with other components.
  ColorRangeComponent colorRange(ColorMetric metric, {MaskOp op = MaskOp.add, double opacity = 1}) {
    List<double> at(int i) => [for (var c = 0; c < 3; c++) (developed[i * 4 + c] / 255 * 1e4).round() / 1e4];
    return ColorRangeComponent(
      id: const NodeId('col'),
      op: op,
      opacity: opacity,
      samples: [at(100), at(900), at(1700), at(2500)],
      range: 1,
      metric: metric,
    );
  }

  for (final metric in ColorMetric.values) {
    test('color range: ${metric.name}', () async {
      final stats = await check('color${metric.name}', _Setup([_Comp.color(colorRange(metric))]), dither: false);
      final pixels = _w * _h;
      expect(stats['maskOne'] as int, greaterThan(pixels ~/ 100), reason: 'some pixels must be fully selected');
      expect(stats['maskZero'] as int, greaterThan(pixels ~/ 8), reason: 'some pixels must not be selected');
      expect(pixels - (stats['maskOne'] as int) - (stats['maskZero'] as int), greaterThan(pixels ~/ 20), reason: 'some pixels must be in the transition');
    });
  }
  for (final dither in [false, true]) {
    test('color range folded with other components: amount 0.7, inverted (dither ${dither ? 'on' : 'off'})', () async {
      final comps = [
        _Comp.texture(_coverage(301), opacity: 0.9),
        _Comp.color(colorRange(ColorMetric.ycc, op: MaskOp.intersect, opacity: 0.8)),
        const _Comp.analytic(MaskOp.add, 0.5, MaskFoldItem.kLinear, (5, 5, 60, 40)),
      ];
      final stats = await check('colorMixed', _Setup(comps, amount: 0.7, invert: true), dither: dither, alts: [1, 2]);
      final apart = stats['altApart'] as List<int>;
      expect(apart[0], greaterThan(_w * _h ~/ 4), reason: 'folding only the first component should be clearly different');
      expect(apart[1], greaterThan(_w * _h ~/ 8), reason: 'leaving out the last component should be clearly different');
    });
  }

  // LOD 1 and a rectangle away from the origin (a tile): position for analytic masks = pixel
  // center·2 + origin·2.
  for (final dither in [false, true]) {
    test('LOD 1, rectangle at (64, 32): gradients are evaluated at L0 positions (dither ${dither ? 'on' : 'off'})', () async {
      final s = _Setup(
        [
          const _Comp.analytic(MaskOp.add, 1, MaskFoldItem.kLinear, (140, 70, 250, 140)),
          _Comp.analytic(MaskOp.add, 0.9, MaskFoldItem.kRadial, (200, 110, 40, 30), (math.cos(0.3), math.sin(0.3), 0.3, 1)),
        ],
        amount: 0.8,
        k: 1,
        ox: 64,
        oy: 32,
      );
      await check('lod1Tile', s, dither: dither, alts: [1]);
    });
  }
}
