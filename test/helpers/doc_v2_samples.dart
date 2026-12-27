// Synthetic source images and v2 documents shared by the render tests. Every node type occurs in at
// least one document.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:ui' show Rect;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';

import 'render_helpers.dart';
import 'wide_samples.dart';

/// From the environment variable `LIGHTKILN_WIDE`: turns all source images and sample documents made
/// here into wide-range photos whose encoded values are multiplied by it. Above 1 there is content
/// brighter than white, so the same tests cover wide-range photos.
final double? kWideGain = double.tryParse(Platform.environment['LIGHTKILN_WIDE'] ?? '');

/// Synthetic source image with the statistics of a photo: a smooth color gradient, band-limited
/// value noise (cells of 6–24 px, no subpixel lines) and a few patches with soft edges.
///
/// Consistency across LODs has to be measured on such statistics, because 1 px lines and
/// checkerboards alias under any resampling. With [sensorNoise] > 0 every pixel also gets
/// independent noise with a standard deviation of about [sensorNoise], like the preview of a RAW;
/// denoise statistics across LODs need it.
Future<ui.Image> photoLikeSource(int w, int h, {int seed = 3, double sensorNoise = 0}) {
  final rnd = math.Random(seed);
  final noiseRnd = math.Random(seed + 1);
  double gauss() {
    // The sum of 12 uniform values minus 6 is close to N(0, 1).
    var t = 0.0;
    for (var i = 0; i < 12; i++) {
      t += noiseRnd.nextDouble();
    }
    return t - 6;
  }

  List<Float64List> lattice(int cell) {
    final gw = w ~/ cell + 2, gh = h ~/ cell + 2;
    return [for (var c = 0; c < 3; c++) Float64List.fromList([for (var i = 0; i < gw * gh; i++) rnd.nextDouble() - 0.5])];
  }

  double smooth(double t) => t * t * (3 - 2 * t);
  final octaves = [(24, 60.0, lattice(24)), (12, 40.0, lattice(12)), (6, 22.0, lattice(6))];
  final blobs = [
    for (var i = 0; i < 6; i++)
      (rnd.nextDouble() * w, rnd.nextDouble() * h, 30 + rnd.nextDouble() * 80, [
        for (var c = 0; c < 3; c++) rnd.nextDouble() * 255,
      ]),
  ];
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      final base = [40 + 170.0 * x / w, 30 + 190.0 * y / h, 200 - 150.0 * (x + y) / (w + h)];
      for (final (cell, amp, lat) in octaves) {
        final gw = w ~/ cell + 2;
        final fx = x / cell, fy = y / cell;
        final ix = fx.floor(), iy = fy.floor();
        final tx = smooth(fx - ix), ty = smooth(fy - iy);
        for (var c = 0; c < 3; c++) {
          final l = lat[c];
          final a = l[iy * gw + ix], b = l[iy * gw + ix + 1];
          final cc = l[(iy + 1) * gw + ix], d = l[(iy + 1) * gw + ix + 1];
          base[c] += amp * ((a + (b - a) * tx) * (1 - ty) + (cc + (d - cc) * tx) * ty);
        }
      }
      for (final (bx, by, r, col) in blobs) {
        final dd = math.sqrt((x - bx) * (x - bx) + (y - by) * (y - by));
        final t = 1 - smooth(((dd - r * 0.7) / (r * 0.3)).clamp(0.0, 1.0));
        for (var c = 0; c < 3; c++) {
          base[c] += (col[c] - base[c]) * t * 0.8;
        }
      }
      for (var c = 0; c < 3; c++) {
        final n = sensorNoise > 0 ? sensorNoise * gauss() : 0.0;
        px[o + c] = (base[c] + n).round().clamp(0, 255);
      }
      px[o + 3] = 255;
    }
  }
  if (kWideGain case final gain?) return _wideShown(widened(px, w, h, gain: gain), w, h);
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// Copies the full-size pixels of [image], which was made by [photoLikeSource].
Future<SourcePixels> sourcePixelsOf(ui.Image image) async {
  final own = SourcePixels.of(image);
  if (own != null) return SourcePixels.copyOf(own.bytes, own.width, own.height, wide: own.wide);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return SourcePixels.copyOf(data!.buffer.asUint8List(), image.width, image.height);
}

/// Mimics an open RAW: level [level] of the pyramid of [image] (made by [photoLikeSource]), with
/// the full-size pixels attached.
Future<ui.Image> rawShownOf(ShaderRegistry shaders, ui.Image image, {int level = 1}) async {
  final pixels = await sourcePixelsOf(image);
  if (pixels.wide) return wideShown(shaders, pixels.bytes, pixels.width, pixels.height, level: level);
  final shown = await pyramidLevelFromPixels(shaders, pixels, level);
  SourcePixels.attach(shown, pixels);
  return shown;
}

/// Builds a source image from [px] (RGBA). In a wide-range run the encoded values stay the same.
Future<ui.Image> sourceImageOf(Uint8List px, int w, int h) {
  if (kWideGain != null) return _wideShown(widened(px, w, h), w, h);
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// Reads the pixels of an executor result [image] that is [width] pixels wide. Wide-range images
/// are narrowed to 8 bits first.
Future<Uint8List> resultBytes(ShaderRegistry shaders, ui.Image image, int width) async {
  final shown = isWide(image, width) ? await narrowImage(shaders, image) : image;
  final data = await shown.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (shown != image) shown.dispose();
  return data!.buffer.asUint8List();
}

Future<ui.Image> _wideShown(Uint8List bytes, int w, int h) async => wideShown(await loadShaderRegistry(), bytes, w, h);

SourceInfo sourceOf(int w, int h) => kWideGain != null ? wideSourceOf(w, h) : SourceInfo(
  w,
  h,
  orientation: const SourceOrientation.libraw(0),
  decoder: const SourceDecoder.libraw('0.22.0', Demosaic.ahd),
);

Stroke strokeOf(String id, List<Vec2> pts, {double radius = 30, double hardness = 0.6, double flow = 1, double opacity = 1, StrokeMode mode = StrokeMode.paint}) =>
    Stroke(
      id: NodeId(id),
      mode: mode,
      radius: radius,
      hardness: hardness,
      flow: flow,
      opacity: opacity,
      points: StrokePoints.fromVecs(pts),
    );

LocalAdjustment localOf(String id, List<MaskComponent> comps, Map<String, double> params, {double amount = 1, bool invert = false}) =>
    LocalAdjustment(
      id: NodeId(id),
      amount: amount,
      invert: invert,
      components: comps,
      effect: ParamsEffect(LocalParamValues(params)),
    );

/// Raster component that covers the whole source image, with the left half selected.
RasterComponent halfRaster(String id, SourceInfo src, {int w = 64, int h = 48}) {
  final px = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w ~/ 2; x++) {
      px[y * w + x] = 255;
    }
  }
  final a = MaskAsset(px, w, h);
  return RasterComponent(
    id: NodeId(id),
    asset: AssetRef(a.id, w, h, px),
    frame: RasterFrame(Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()), w, h),
  );
}

/// Sample documents with history restore, [w] wide and [h] high:
/// - `restore`: the geometry is not the identity (rotation, straighten, crop). The snapshot differs
///   from the current document in develop, denoise, retouch layers and local adjustments. The
///   history restore sits between two parametric local adjustments and its mask is a brush minus a
///   linear gradient. The current document sharpens.
/// - `nested`: two levels. The current document restores `h_r2`, whose history restore refers to
///   the older `h_r1`, which in turn refers to the oldest `h_r0`. Another local adjustment refers
///   to `h_r1` directly, so one snapshot is used in two places. The geometry has perspective.
Map<String, EditDocument> historyRestoreDocs(int w, int h) {
  final src = sourceOf(w, h);
  final cx = w / 2, cy = h / 2;
  BrushComponent brush(String id, List<Vec2> pts, {double radius = 50, double hardness = 0.6}) => BrushComponent(
    id: NodeId(id),
    strokes: [strokeOf('s_$id', pts, radius: radius, hardness: hardness)],
  );
  LocalAdjustment restore(String id, String snapshot, List<MaskComponent> comps, {double amount = 1}) =>
      LocalAdjustment(id: NodeId(id), amount: amount, components: comps, effect: HistoryRestoreEffect(NodeId(snapshot)));
  HistorySnapshot snap(int day, DevelopParams develop, {RetouchStack retouch = RetouchStack.empty, List<LocalAdjustment> locals = const []}) =>
      HistorySnapshot(
        label: 'd$day',
        at: DateTime.utc(2026, 11, day),
        fromRevision: day,
        develop: develop,
        retouch: retouch,
        locals: locals,
      );
  final cloned = EditDocument(source: src)
      .appendRetouchStroke(
        RetouchStroke(
          stroke: strokeOf('s_hr_clone', [Vec2(cx - 80, cy - 40), Vec2(cx + 10, cy - 10)], radius: 30, hardness: 0.7),
          toolId: 'clone',
          toolVersion: 1,
          data: OffsetToolData(Vec2(cx * 0.4, cy * 0.2)),
        ),
        newLayerId: const NodeId('r_hr'),
      )
      .retouch;
  final r0 = snap(1, const DevelopParams(exposure: -1.2, saturation: -40));
  final r1 = snap(
    2,
    const DevelopParams(exposure: 0.9, contrast: 20, denoiseLuma: 40, sharpenAmount: 50),
    retouch: cloned,
    locals: [
      localOf('l_r1_own', [brush('c_r1_own', [Vec2(cx - 160, cy + 40), Vec2(cx + 150, cy + 10)])], {'exposure': -1.0}),
      restore('l_r1_n', 'h_r0', [brush('c_r1_n', [Vec2(cx + 40, cy - 110), Vec2(cx + 120, cy + 90)], radius: 45)]),
    ],
  );
  final r2 = snap(
    3,
    const DevelopParams(temperature: 7500, shadows: 30),
    locals: [
      restore('l_r2_n', 'h_r1', [brush('c_r2_n', [Vec2(cx - 120, cy - 60), Vec2(cx + 160, cy + 60)], radius: 70)]),
      localOf('l_r2_own', [brush('c_r2_own', [Vec2(cx - 200, cy), Vec2(cx - 60, cy + 90)], radius: 35)], {'saturation': 40}),
    ],
  );
  final own = localOf('l_hr_a', [brush('c_hr_a', [Vec2(cx - 220, cy - 100), Vec2(cx - 20, cy - 70)], radius: 45)], {'exposure': 0.8});
  final after = localOf('l_hr_c', [brush('c_hr_c', [Vec2(cx + 20, cy + 20), Vec2(cx + 200, cy + 100)], radius: 40)], {'contrast': 40});
  return {
    'restore': EditDocument(
      source: src,
      develop: const DevelopParams(exposure: -0.3, saturation: 20, sharpenAmount: 40),
      geometry: const DocumentGeometry(
        orient: OrientGeometry(quarterTurns: 1, straighten: 3),
        crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
      ),
      locals: [
        own,
        restore('l_hr', 'h_r1', [
          brush('c_hr', [Vec2(cx - 150, cy - 30), Vec2(cx + 30, cy + 50), Vec2(cx + 170, cy - 20)], radius: 60),
          LinearGradientComponent(
            id: const NodeId('c_hr_g'),
            op: MaskOp.subtract,
            start: Vec2(cx + 60, cy),
            end: Vec2(cx + 200, cy + 40),
          ),
        ]),
        after,
      ],
      snapshots: {const NodeId('h_r0'): r0, const NodeId('h_r1'): r1},
    ),
    'nested': EditDocument(
      source: src,
      develop: const DevelopParams(exposure: 0.2, contrast: 10),
      geometry: const DocumentGeometry(perspective: PerspectiveParams(topLeftX: 0.06, topRightX: -0.06)),
      locals: [
        restore('l_hn', 'h_r2', [brush('c_hn', [Vec2(cx - 180, cy - 20), Vec2(cx + 180, cy + 30)], radius: 90)]),
        own,
        restore('l_hn1', 'h_r1', [brush('c_hn1', [Vec2(cx - 60, cy + 110), Vec2(cx + 140, cy + 120)], radius: 30)], amount: 0.6),
      ],
      snapshots: {const NodeId('h_r0'): r0, const NodeId('h_r1'): r1, const NodeId('h_r2'): r2},
    ),
  };
}

/// Sample documents by name. [w]×[h] is the source size.
Map<String, EditDocument> sampleDocs(int w, int h) {
  final src = sourceOf(w, h);
  final cx = w / 2, cy = h / 2;
  EditDocument doc({
    DevelopParams develop = DevelopParams.neutral,
    DocumentGeometry geometry = DocumentGeometry.identity,
    RetouchStack retouch = RetouchStack.empty,
    List<LocalAdjustment> locals = const [],
    Map<NodeId, Snapshot> snapshots = const {},
  }) => EditDocument(
    source: src,
    develop: develop,
    geometry: geometry,
    retouch: retouch,
    locals: locals,
    snapshots: snapshots,
  );

  const develop = DevelopParams(
    exposure: 0.4,
    contrast: 25,
    highlights: -30,
    shadows: 20,
    saturation: 15,
    vibrance: 10,
    temperature: 6200,
    hsl: HslBands.neutral,
  );
  const lens = LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.08,
    distortionScale: 1.02,
    vignettingEnabled: true,
    vignettingK1: -0.3,
    enabled: true,
    caRed: 1.0006,
    caBlue: 0.9995,
  );
  const persp = PerspectiveParams(topLeftX: 0.06, topRightX: -0.06);
  const crop = DocumentGeometry(
    orient: OrientGeometry(quarterTurns: 1, straighten: 3),
    crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
  );
  final locals = [
    localOf('l_brush', [
      BrushComponent(
        id: const NodeId('c_brush'),
        strokes: [
          strokeOf('s_b1', [Vec2(cx - 200, cy - 60), Vec2(cx - 40, cy - 90), Vec2(cx + 120, cy - 40)], radius: 40, hardness: 0.5),
          strokeOf('s_b2', [Vec2(cx - 150, cy + 80), Vec2(cx + 60, cy + 120)], radius: 25, hardness: 0.9, flow: 0.4),
          strokeOf('s_b3', [Vec2(cx - 60, cy - 80), Vec2(cx - 60, cy + 40)], radius: 15, mode: StrokeMode.erase),
        ],
      ),
    ], {'exposure': 0.8, 'saturation': -20}),
    localOf('l_grad', [
      LinearGradientComponent(id: const NodeId('c_lin'), start: Vec2(cx, h * 0.15), end: Vec2(cx + 40, h * 0.45)),
      RadialGradientComponent(
        id: const NodeId('c_rad'),
        op: MaskOp.subtract,
        center: Vec2(cx + 150, cy + 60),
        rx: 120,
        ry: 70,
        rotation: 0.4,
        feather: 0.6,
      ),
    ], {'exposure': -0.6, 'contrast': 20}),
    localOf('l_sam', [
      halfRaster('c_sam', src),
      const LuminanceRangeComponent(id: NodeId('c_lum'), curve: LumPresetCurve(LumPreset.midtones)),
    ], {'temperatureShift': 800, 'vibrance': 30}, amount: 0.8),
  ];
  // A brush component with edge-aware refinement (including an erase stroke), combined with a brush
  // component without it and a gradient.
  final refineLocals = [
    localOf('l_refine', [
      BrushComponent(
        id: const NodeId('c_refine'),
        strokes: [
          strokeOf('s_r1', [Vec2(cx - 180, cy - 20), Vec2(cx - 20, cy - 70), Vec2(cx + 140, cy - 10)], radius: 45, hardness: 0.5),
          strokeOf('s_r2', [Vec2(cx - 90, cy + 30), Vec2(cx - 90, cy - 60)], radius: 14, mode: StrokeMode.erase),
        ],
        refine: const EdgeRefine(tolerance: 0.15, edgeStrength: 0.8),
      ),
      BrushComponent(
        id: const NodeId('c_plain'),
        strokes: [strokeOf('s_p1', [Vec2(cx + 60, cy + 90), Vec2(cx + 180, cy + 60)], radius: 30, hardness: 0.7)],
      ),
      LinearGradientComponent(
        id: const NodeId('c_rlin'),
        op: MaskOp.subtract,
        start: Vec2(cx, h * 0.8),
        end: Vec2(cx, h * 0.6),
      ),
    ], {'exposure': 0.9, 'saturation': -30}),
  ];
  final snapAt = DateTime.utc(2026, 11, 1);
  final retouch = RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r_main'),
        strokes: [
          RetouchStroke(
            stroke: strokeOf('s_clone', [Vec2(cx - 120, cy + 10), Vec2(cx - 60, cy + 30)], radius: 22, hardness: 0.7),
            toolId: 'clone',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(140, -60)),
          ),
          RetouchStroke(
            stroke: strokeOf('s_heal', [Vec2(cx + 80, cy - 70), Vec2(cx + 110, cy - 50)], radius: 18, hardness: 0.6),
            toolId: 'heal',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(-90, 70)),
          ),
          RetouchStroke(
            stroke: strokeOf('s_spot', [Vec2(cx + 20, cy + 90)], radius: 14, hardness: 0.8),
            toolId: 'spotHeal',
            toolVersion: 1,
            data: const SpotHealData(offset: Vec2(45, 10)),
          ),
          RetouchStroke(
            stroke: strokeOf('s_hist', [Vec2(cx - 30, cy - 120), Vec2(cx + 30, cy - 120)], radius: 20),
            toolId: 'history',
            toolVersion: 1,
            data: const HistoryToolData(snapshotId: NodeId('h_before')),
          ),
        ],
      ),
    ],
  );
  final snapshots = <NodeId, Snapshot>{
    // Snapshot with a different exposure and no retouch. The history brush uses only its denoise
    // and retouch layers, so it restores the content without the clone.
    const NodeId('h_before'): HistorySnapshot(label: '之前', at: snapAt, fromRevision: 1),
  };
  return {
    'neutral': doc(),
    'develop': doc(develop: develop),
    'lens': doc(geometry: const DocumentGeometry(lens: lens)),
    'perspective': doc(geometry: const DocumentGeometry(perspective: persp)),
    'crop': doc(geometry: crop),
    'locals': doc(develop: develop, locals: locals),
    'retouch': doc(retouch: retouch, snapshots: snapshots),
    'everything': doc(
      develop: develop,
      geometry: const DocumentGeometry(
        lens: lens,
        perspective: persp,
        orient: OrientGeometry(quarterTurns: 1, straighten: 3),
        crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
      ),
      retouch: retouch,
      locals: locals,
      snapshots: snapshots,
    ),
    // Edge-aware refinement: the guide is the retouched image, and the geometry resamples.
    'refine': doc(develop: develop, geometry: crop, retouch: retouch, locals: refineLocals, snapshots: snapshots),
    'denoise': doc(develop: const DevelopParams(denoiseLuma: 60, denoiseColor: 60)),
    'sharpen': doc(develop: const DevelopParams(sharpenAmount: 60, sharpenRadius: 1.2)),
    'grain': doc(develop: const DevelopParams(grain: GrainParams(amount: 50, size: 1.5))),
  };
}

/// Documents without grain, sharpen or denoise, whose statistics change with the LOD.
const crossLodDocs = ['neutral', 'develop', 'lens', 'perspective', 'crop', 'locals', 'retouch', 'everything'];

/// Returns [d] with Auto Mask parameters on every brush component, so their coverage goes through
/// the color gate.
EditDocument withAutoMask(EditDocument d, {double tolerance = 0.2}) => d.copyWith(
  locals: [
    for (final l in d.locals)
      l.isPlaceholder
          ? l
          : l.copyWith(
              components: [
                for (final c in l.components)
                  c is BrushComponent ? c.withRefine(EdgeRefine(tolerance: tolerance, edgeStrength: 0.5)) : c,
              ],
            ),
  ],
);
