// Image tools shared by the visual migration test (test/render/v2/migration_visual_test.dart) and
// the recorder of its v1 reference data: source images, differences, masks, IoU, centroids, ΔE,
// retouch windows, false color and diagonal energy.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

import 'package:lightkiln/core/document/document.dart';

import 'package:lightkiln/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:lightkiln/brushes/dodge_burn/dodge_burn_model.dart';
import 'package:lightkiln/brushes/shared/stamp/stamp_mark.dart';
import 'package:lightkiln/brushes/sponge/sponge_model.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart' show CropBox;
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/local_adjustment.dart' as v1m;
import 'package:lightkiln/core/models/local_params.dart';

import '../fixtures/sidecar_v1/golden_source.dart';
import 'image_metrics.dart';
import 'm2_reference.dart';
import 'sidecar_v2_helpers.dart';

const m2RetouchIds = {'spot_removal', 'healing', 'spot_heal'};
const m2EffectIds = {'dodge_burn', 'sponge'};

Future<Rgba8> readback(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
  return Rgba8(bd!.buffer.asUint8List(), image.width, image.height);
}

Rgba8 loadGolden(String name) => _loadPng('$kV1FixtureDir/golden/$name.png');

/// Loads a whole-image v1 render of a variant. Only global_grain has them (uncropped / no_grain).
Rgba8 loadM2ReferenceImage(String name, String variant) =>
    _loadPng('$kM2ReferenceDir/${name}_${variant}_v1.png');

Rgba8 _loadPng(String path) {
  final g = img.decodePng(File(path).readAsBytesSync())!;
  return Rgba8(g.convert(numChannels: 4).getBytes(order: img.ChannelOrder.rgba), g.width, g.height);
}

/// Deterministic random noise, so that a clone or heal footprint changes pixels wherever it lands.
Future<ui.Image> noiseSource() {
  final px = Uint8List(kGoldenSrcW * kGoldenSrcH * 4);
  var s = 12345;
  for (var i = 0; i < kGoldenSrcW * kGoldenSrcH; i++) {
    for (var c = 0; c < 3; c++) {
      s = (s * 1103515245 + 12345) & 0x7fffffff;
      px[i * 4 + c] = 40 + (s >> 16) % 176;
    }
    px[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kGoldenSrcW, kGoldenSrcH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// Flat source with HSL lightness 0.5 and saturation 0.5 (191, 115, 64), used to measure the
/// footprints of dodge, burn and sponge.
///
/// The lightness is at the peak of the midtone range. Dodge and burn (exposure 1) and sponge (flow
/// 0.5) do not clip at full coverage, so the effect is linear in the mask.
Future<ui.Image> flatSource() {
  final px = Uint8List(kGoldenSrcW * kGoldenSrcH * 4);
  for (var i = 0; i < kGoldenSrcW * kGoldenSrcH; i++) {
    px[i * 4] = 191;
    px[i * 4 + 1] = 115;
    px[i * 4 + 2] = 64;
    px[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kGoldenSrcW, kGoldenSrcH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// Flat mid-gray source, sRGB 0.5: the point at which the strengths of dodge and burn are
/// calibrated.
Future<ui.Image> graySource() {
  final px = Uint8List(kGoldenSrcW * kGoldenSrcH * 4)..fillRange(0, kGoldenSrcW * kGoldenSrcH * 4, 128);
  for (var i = 0; i < kGoldenSrcW * kGoldenSrcH; i++) {
    px[i * 4 + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kGoldenSrcW, kGoldenSrcH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// Perceptual change of [a] relative to [b] inside [region]: lightness |ΔL*|, or chroma |ΔC*| with
/// [chroma]. Returns the mean and the 99th percentile.
///
/// Strength is compared perceptually because RGB differences are not a fair measure: the v1 sponge
/// changes saturation in HSL while v2 blends by luminance in linear light, so fully desaturated
/// grays differ in lightness.
(double, double) perceptualStats(Rgba8 a, Rgba8 b, List<bool> region, {bool chroma = false}) {
  final v = <double>[];
  for (var i = 0; i < region.length; i++) {
    if (!region[i]) continue;
    final (l1, a1, b1) = srgbToLab(a.px[i * 4], a.px[i * 4 + 1], a.px[i * 4 + 2]);
    final (l0, a0, b0) = srgbToLab(b.px[i * 4], b.px[i * 4 + 1], b.px[i * 4 + 2]);
    v.add(chroma ? (math.sqrt(a1 * a1 + b1 * b1) - math.sqrt(a0 * a0 + b0 * b0)).abs() : (l1 - l0).abs());
  }
  if (v.isEmpty) return (0, 0);
  v.sort();
  return (v.reduce((x, y) => x + y) / v.length, v[((v.length - 1) * 0.99).round()]);
}

/// Mean and 99th percentile of [of] inside the region where either difference map [a] or [b]
/// exceeds 2.
(double, int) deltaStats(Uint8List a, Uint8List b, Uint8List of) {
  final v = [
    for (var i = 0; i < of.length; i++)
      if (a[i] > 2 || b[i] > 2) of[i],
  ]..sort();
  if (v.isEmpty) return (0, 0);
  return (v.fold(0, (s, x) => s + x) / v.length, v[((v.length - 1) * 0.99).round()]);
}

/// Largest RGB difference per pixel.
Uint8List maxDelta(Rgba8 a, Rgba8 b) {
  final out = Uint8List(a.w * a.h);
  for (var i = 0; i < out.length; i++) {
    var d = 0;
    for (var c = 0; c < 3; c++) {
      d = math.max(d, (a.px[i * 4 + c] - b.px[i * 4 + c]).abs());
    }
    out[i] = d;
  }
  return out;
}

List<bool> threshold(Uint8List d, int t) => [for (final v in d) v > t];
List<bool> union(List<bool> a, List<bool> b) => [for (var i = 0; i < a.length; i++) a[i] || b[i]];

/// IoU without pixels where [valid] is false and without a 2 px border.
double iou(List<bool> a, List<bool> b, int w, int h, {List<bool>? valid}) {
  var inter = 0, uni = 0;
  for (var y = 2; y < h - 2; y++) {
    for (var x = 2; x < w - 2; x++) {
      final i = y * w + x;
      if (valid != null && !valid[i]) continue;
      if (a[i] && b[i]) inter++;
      if (a[i] || b[i]) uni++;
    }
  }
  return uni == 0 ? 1 : inter / uni;
}

/// |a ∩ b| / |a|
double recall(List<bool> a, List<bool> b, {List<bool>? valid}) {
  var inter = 0, n = 0;
  for (var i = 0; i < a.length; i++) {
    if (valid != null && !valid[i]) continue;
    if (!a[i]) continue;
    n++;
    if (b[i]) inter++;
  }
  return n == 0 ? 1 : inter / n;
}

List<bool> dilate(List<bool> m, int w, int h, int r) {
  final out = List<bool>.filled(m.length, false);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (!m[y * w + x]) continue;
      for (var dy = -r; dy <= r; dy++) {
        for (var dx = -r; dx <= r; dx++) {
          final xx = x + dx, yy = y + dy;
          if (xx >= 0 && yy >= 0 && xx < w && yy < h) out[yy * w + xx] = true;
        }
      }
    }
  }
  return out;
}

/// Mean ΔE00 with [mask] masked out (masked pixels get the same color on both sides), as (full
/// resolution, after 2× box downsampling).
///
/// The criterion uses the downsampled value. The v1 pipeline sampled nearest-neighbor for lens and
/// perspective and cropped with FilterQuality.high (cubic); the current one does a single bilinear
/// resample. Grid lines and textures 1 px wide therefore always differ pixel by pixel. Downsampling
/// removes these subpixel differences and still reveals geometric shifts (≥ 1 px) and wrong colors.
(double, double) deltaEOutside(Rgba8 a, Rgba8 b, List<bool>? mask) {
  var bb = b;
  if (mask != null) {
    final pb = Uint8List.fromList(b.px);
    for (var i = 0; i < mask.length; i++) {
      if (!mask[i]) continue;
      for (var c = 0; c < 4; c++) {
        pb[i * 4 + c] = a.px[i * 4 + c];
      }
    }
    bb = Rgba8(pb, b.w, b.h);
  }
  return (deltaE00Stats(a, bb).mean, deltaE00Stats(boxDownsample(a, 2), boxDownsample(bb, 2), border: 1).mean);
}

/// Mean energy of diagonal luma gradients, 4·gx²·gy² / |g|² (= |g|²·sin²2θ), over the changed
/// pixels.
///
/// The background has only horizontal and vertical grid lines, whose energy is 0. The v1 spot heal
/// leaves radial streaks every 22.5°.
double diagonalEnergy(Rgba8 im, List<bool> changed, ui.Rect rect) {
  var sum = 0.0, n = 0;
  for (var y = math.max(1, rect.top.ceil()); y < math.min(im.h - 1, rect.bottom.floor()); y++) {
    for (var x = math.max(1, rect.left.ceil()); x < math.min(im.w - 1, rect.right.floor()); x++) {
      if (!changed[y * im.w + x]) continue;
      final gx = luma(im, x + 1.5, y + 0.5) - luma(im, x - 0.5, y + 0.5);
      final gy = luma(im, x + 0.5, y + 1.5) - luma(im, x + 0.5, y - 0.5);
      final g2 = gx * gx + gy * gy;
      if (g2 > 0) sum += 4 * gx * gx * gy * gy / g2;
      n++;
    }
  }
  return n == 0 ? 0 : sum / n;
}

double luma(Rgba8 im, double x, double y) {
  // Bilinear.
  final x0 = (x - 0.5).floor().clamp(0, im.w - 2), y0 = (y - 0.5).floor().clamp(0, im.h - 2);
  final fx = (x - 0.5 - x0).clamp(0.0, 1.0), fy = (y - 0.5 - y0).clamp(0.0, 1.0);
  double l(int xx, int yy) {
    final o = (yy * im.w + xx) * 4;
    return 0.2126 * im.px[o] + 0.7152 * im.px[o + 1] + 0.0722 * im.px[o + 2];
  }

  final top = l(x0, y0) * (1 - fx) + l(x0 + 1, y0) * fx;
  final bot = l(x0, y0 + 1) * (1 - fx) + l(x0 + 1, y0 + 1) * fx;
  return top * (1 - fy) + bot * fy;
}

/// Window of every retouch stroke in the output (the bounding box in C mapped to the output,
/// expanded by [pad] px) together with the stroke.
List<(ui.Rect, RetouchStroke)> retouchWindows(EditDocument doc, {double pad = 3}) {
  final chain = doc.chain;
  final out = chain.outputSize;
  final outRect = ui.Rect.fromLTWH(0, 0, out.width.toDouble(), out.height.toDouble());
  return [
    for (final l in doc.retouch.layers)
      for (final s in l.strokes)
        if (s is RetouchStroke && s.stroke.bounds != null)
          if (chain.outputBoundsOf(s.stroke.bounds!, pad: pad) case final r?)
            if (r.overlaps(outRect)) (r.intersect(outRect), s),
  ];
}

({double x, double y, int n}) centroid(List<bool> m, int w, ui.Rect r) {
  var sx = 0.0, sy = 0.0, n = 0;
  for (var y = r.top.floor(); y < r.bottom.ceil(); y++) {
    for (var x = r.left.floor(); x < r.right.ceil(); x++) {
      if (m[y * w + x]) {
        sx += x;
        sy += y;
        n++;
      }
    }
  }
  return n == 0 ? (x: 0, y: 0, n: 0) : (x: sx / n, y: sy / n, n: n);
}

/// Recovers the coverage of one clone stroke inside [win]: c = ⟨A − T, S − T⟩ / |S − T|² (RGB,
/// 0..255).
///
/// [a] has the stroke, [s] has the source everywhere in the footprint and [t] lacks the stroke.
/// Pixels with |S − T| < 40 are unreliable (valid = false). Everything outside the window is false.
({List<bool> inside, List<bool> valid}) stampCoverage(Rgba8 a, Rgba8 s, Rgba8 t, ui.Rect win) {
  final n = a.w * a.h;
  final inside = List<bool>.filled(n, false), valid = List<bool>.filled(n, false);
  for (var y = math.max(0, win.top.floor()); y < math.min(a.h, win.bottom.ceil()); y++) {
    for (var x = math.max(0, win.left.floor()); x < math.min(a.w, win.right.ceil()); x++) {
      final i = y * a.w + x;
      var dot = 0.0, n2 = 0.0;
      for (var c = 0; c < 3; c++) {
        final d = (s.px[i * 4 + c] - t.px[i * 4 + c]).toDouble();
        dot += (a.px[i * 4 + c] - t.px[i * 4 + c]) * d;
        n2 += d * d;
      }
      if (n2 < 40 * 40) continue;
      valid[i] = true;
      inside[i] = dot / n2 > 0.5;
    }
  }
  return (inside: inside, valid: valid);
}

/// Bounding box of a stroke in the output: every point is mapped forward and its radius scaled by
/// the local scale there. Null when a point has no image.
ui.Rect? outputFootprint(EditDocument doc, Stroke s) {
  final chain = doc.chain;
  ui.Rect? r;
  for (final c in s.points.points) {
    final o = chain.toOutput(c);
    final sim = chain.similarityAt(c);
    if (o == null || sim == null) return null;
    final b = ui.Rect.fromCircle(center: ui.Offset(o.x, o.y), radius: s.radius * sim.scale);
    r = r == null ? b : r.expandToInclude(b);
  }
  return r;
}

/// False color of a heal: for the changed pixels of the healed area, the 95th percentile of the
/// distance in the (a*, b*) plane to the nearest color that occurs in the surrounding ring.
double falseColor(Rgba8 im, List<bool> changed, ui.Rect rect) {
  final ring = <(double, double)>{};
  final big = rect.inflate(6);
  final inside = <(double, double)>[];
  for (var y = math.max(0, big.top.ceil()); y < math.min(im.h, big.bottom.floor()); y++) {
    for (var x = math.max(0, big.left.ceil()); x < math.min(im.w, big.right.floor()); x++) {
      final o = (y * im.w + x) * 4;
      final (_, a, b) = srgbToLab(im.px[o], im.px[o + 1], im.px[o + 2]);
      final inRect = rect.contains(ui.Offset(x + 0.5, y + 0.5));
      if (!inRect) {
        ring.add((a.roundToDouble(), b.roundToDouble()));
      } else if (changed[y * im.w + x]) {
        inside.add((a, b));
      }
    }
  }
  if (inside.isEmpty || ring.isEmpty) return 0;
  final ds = [
    for (final (a, b) in inside)
      ring.fold(double.infinity, (m, r) => math.min(m, math.sqrt(math.pow(a - r.$1, 2) + math.pow(b - r.$2, 2)))),
  ]..sort();
  return ds[((ds.length - 1) * 0.95).round()];
}

// ---- Selection rules (the test and the reference recorder must agree) ----

/// The v1 retouch strokes. A stroke is a run of marks of one brush with the same createdAt; strokes
/// of several brushes are sorted by (createdAt, registration order, position), as in the migration
/// and the v1 PixelBrushNode.
///
/// The strokes in the v2 retouch layers have the same order.
List<(String, List<StampMark>)> m2V1RetouchStrokes(AdjustmentParams v1) {
  final strokes = <(DateTime, int, int, String, List<StampMark>)>[];
  const order = ['spot_removal', 'healing', 'spot_heal', 'history_brush'];
  for (var b = 0; b < order.length; b++) {
    final marks = v1.brushMarks[order[b]] ?? const <StampMark>[];
    var start = 0;
    for (var i = 1; i <= marks.length; i++) {
      if (i == marks.length || marks[i].createdAt != marks[start].createdAt) {
        strokes.add((marks[start].createdAt, b, start, order[b], marks.sublist(start, i)));
        start = i;
      }
    }
  }
  strokes.sort((a, b) {
    final t = a.$1.compareTo(b.$1);
    if (t != 0) return t;
    return a.$2 != b.$2 ? a.$2.compareTo(b.$2) : a.$3.compareTo(b.$3);
  });
  return [for (final s in strokes) (s.$4, s.$5)];
}

List<(RetouchLayer, RetouchStroke)> m2V2RetouchStrokes(EditDocument doc) => [
  for (final l in doc.retouch.layers)
    for (final s in l.strokes)
      if (s is RetouchStroke) (l, s),
];

/// The two geometries in which retouch footprints are measured: as is, and without the crop on both
/// sides (orientation, straighten, lens and perspective stay) for strokes that the crop cuts off.
/// Pixel brushes and local adjustments such as dodge are removed in both.
List<(AdjustmentParams, EditDocument)> m2RetouchViews(AdjustmentParams v1, EditDocument doc) {
  final bare1 = v1.copyWith(brushMarks: const {});
  final bare2 = doc.copyWith(
    retouch: RetouchStack.empty,
    locals: [
      for (final l in doc.locals)
        if (l.presetId == null) l,
    ],
  );
  return [
    (bare1, bare2),
    (
      bare1.copyWith(crop: bare1.crop.copyWith(x: 0, y: 0, width: 1, height: 1)),
      bare2.copyWith(geometry: bare2.geometry.copyWith(crop: CropBox.full)),
    ),
  ];
}

/// Chooses the geometry in which a retouch stroke is measured: the first whose output contains the
/// whole footprint, computed from the document by mapping the points and radii of the stroke
/// forward.
///
/// Only a thin sliver of a stroke that reaches beyond the picture is visible, and its centroid is
/// extremely sensitive to the subpixel position of the edge; such strokes are measured without the
/// crop. Returns (view, footprint). `outside` means the stroke lies outside the output. A null view
/// with a footprint means it reaches beyond both, past the source image.
({int? view, ui.Rect? footprint, bool outside}) m2StrokeView(
  List<(AdjustmentParams, EditDocument)> views,
  Stroke stroke,
) {
  for (var v = 0; v < views.length; v++) {
    final d = views[v].$2;
    final size = d.chain.outputSize;
    final r = outputFootprint(d, stroke);
    if (r == null) continue;
    if (v == 0 && !r.overlaps(ui.Rect.fromLTWH(0, 0, size.width * 1.0, size.height * 1.0))) {
      return (view: null, footprint: null, outside: true);
    }
    if (r.left >= 0 && r.top >= 0 && r.right <= size.width && r.bottom <= size.height) {
      return (view: v, footprint: r, outside: false);
    }
  }
  return (view: null, footprint: null, outside: false);
}

/// Turns heal marks into clone marks to measure footprints: every pixel changes with the same
/// weight as in a clone.
List<StampMark> m2AsClone(List<StampMark> ms, {double scale = 1, double? hardness}) => [
  for (final m in ms)
    SpotMark(
      source: m.source,
      target: m.target,
      createdAt: m.createdAt,
      radius: m.radius * scale,
      hardness: hardness ?? m.hardness,
    ),
];

/// Keeps only the geometry, with neutral develop parameters, to measure dodge, burn and sponge.
AdjustmentParams m2Geom1(AdjustmentParams v1) =>
    AdjustmentParams(crop: v1.crop, lensCorrection: v1.lensCorrection, perspective: v1.perspective);

/// Groups the v1 dodge, burn and sponge marks by (mode, range, strength), in order of appearance.
/// The migration turns each group into one local adjustment.
List<(String, List<StampMark>)> m2EffectGroups(AdjustmentParams v1) {
  final groups = <String, (String, List<StampMark>)>{};
  for (final id in m2EffectIds) {
    for (final m in v1.brushMarks[id] ?? const <StampMark>[]) {
      final key = switch (m) {
        final DodgeBurnMark d => '$id|${d.mode}|${d.range}|${d.exposure}',
        final SpongeMark s => '$id|${s.mode}|${s.flow}',
        _ => '$id|?',
      };
      (groups[key] ??= (id, <StampMark>[])).$2.add(m);
    }
  }
  return groups.values.toList();
}

/// Replaces the strength of a group by a fixed value to measure footprints (exposure 1, midtones;
/// flow 0.5).
StampMark m2NormalizedEffect(StampMark m) => switch (m) {
  final DodgeBurnMark d => d.copyWith(exposure: 1.0, range: DodgeBurnRange.midtones),
  final SpongeMark s => s.copyWith(flow: 0.5),
  _ => m,
};

/// Full coverage: one large hard tip with the same parameters (the radius limit is 0.5 source
/// widths). The difference is read at the output center.
StampMark m2FullEffectMark(StampMark first) => switch (first) {
  final DodgeBurnMark d => d.copyWith(target: const ui.Offset(0.5, 0.5), radius: 0.5, hardness: 1.0),
  final SpongeMark s => s.copyWith(target: const ui.Offset(0.5, 0.5), radius: 0.5, hardness: 1.0),
  final m => m,
};

/// The v1 local adjustments whose coverage is compared: enabled and not neutral.
List<v1m.LocalAdjustment> m2V1Locals(AdjustmentParams v1) =>
    v1.locals.where((l) => l.enabled && !l.params.isNeutral).toList();

/// Effect used for all v1 local adjustments when comparing coverage: exposure +3.
const m2LocalPlus3 = LocalParams(exposure: 3);

/// Removes the marks of the brushes in [ids].
AdjustmentParams withoutMarks(AdjustmentParams v1, Set<String> ids) => v1.copyWith(
  brushMarks: {
    for (final e in v1.brushMarks.entries)
      if (!ids.contains(e.key)) e.key: e.value,
  },
);
