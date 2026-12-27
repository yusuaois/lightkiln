// Helpers for the alignment tests: coordinate-coded source images, object A, decoy B, a fake
// segmenter.
import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

const int kAlignW = 240, kAlignH = 160;
const kAlignSource = SourceInfo(kAlignW, kAlignH);

/// Object A: an off-center L shape.
bool inA(double x, double y) => (x >= 40 && x < 80 && y >= 30 && y < 46) || (x >= 40 && x < 56 && y >= 30 && y < 80);

/// Object B: a square near the point reflection of A through the center, with a different shape.
bool inB(double x, double y) => x >= 178 && x < 198 && y >= 100 && y < 120;

/// Value of [f] at [s] when it is at least 2 px from the border of the shape, null when it is
/// closer.
bool? robust(bool Function(double, double) f, Vec2 s) {
  var any = false, all = true;
  for (final dx in [-2.0, 0.0, 2.0]) {
    for (final dy in [-2.0, 0.0, 2.0]) {
      final v = f(s.x + dx, s.y + dy);
      any = any || v;
      all = all && v;
    }
  }
  return all ? true : (any ? null : false);
}

/// Source image whose R and G encode the pixel's own coordinates (B = 128).
Future<ui.Image> coordinateSource() {
  final px = Uint8List(kAlignW * kAlignH * 4);
  for (var y = 0; y < kAlignH; y++) {
    for (var x = 0; x < kAlignW; x++) {
      final i = (y * kAlignW + x) * 4;
      px[i] = x;
      px[i + 1] = y;
      px[i + 2] = 128;
      px[i + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kAlignW, kAlignH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// Triangle wave of the fine coordinates: period [_kFinePeriod] pixels, slope ±[_kFineSlope] per
/// pixel, values in 0..240.
const int _kFinePeriod = 32, _kFineSlope = 15, _kFinePeak = _kFineSlope * _kFinePeriod ~/ 2;

/// Phase of the second fine image, a quarter period: the turning points of the two images are 8 px
/// apart.
const int _kFineShift = _kFinePeriod ~/ 4;

int _fineValue(int i) {
  final t = i % _kFinePeriod;
  return _kFineSlope * (t <= _kFinePeriod ~/ 2 ? t : _kFinePeriod - t);
}

/// Source image with fine coordinates: R and G are triangle waves of x and y, B = 128.
///
/// The wave is linear between pixel centers, so bilinear interpolation keeps it exact.
/// [coordinateSource] has only whole-pixel precision: when the geometry is nearly axis-aligned at a
/// scale near 1, its quantization errors are correlated at both ends of an object and do not
/// cancel.
///
/// The values are symmetric about a turning point, and the coarse coordinate (±0.5 px) cannot tell
/// the sides apart. [shifted] therefore selects a second image a quarter period out of phase, and
/// [decodeFine] uses, per axis, the image whose turning point is farther away. The result is good
/// to about 1/15 px.
Future<ui.Image> fineCoordinateSource({bool shifted = false}) {
  final s = shifted ? _kFineShift : 0;
  final px = Uint8List(kAlignW * kAlignH * 4);
  for (var y = 0; y < kAlignH; y++) {
    for (var x = 0; x < kAlignW; x++) {
      final i = (y * kAlignW + x) * 4;
      px[i] = _fineValue(x + s);
      px[i + 1] = _fineValue(y + s);
      px[i + 2] = 128;
      px[i + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kAlignW, kAlignH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// Returns the candidate on the triangle wave of phase [shift] that is closest to the [coarse]
/// coordinate (±0.5 px).
double _refine(double coarse, int fine, int shift) {
  final w = coarse - 0.5 + shift; // Argument of the wave, in pixel indices.
  final f = fine / _kFineSlope;
  final n0 = (w / _kFinePeriod).floor() - 1;
  var best = w, bestD = double.infinity;
  for (var n = n0; n <= n0 + 2; n++) {
    for (final c in [n * _kFinePeriod + f, (n + 1) * _kFinePeriod - f]) {
      final d = (c - w).abs();
      if (d < bestD) {
        bestD = d;
        best = c;
      }
    }
  }
  // The coarse error is at most 0.5. A candidate more than 1 px away means this is not a linear
  // region (clamped edge, blending), so fall back to the coarse coordinate.
  return bestD <= 1 ? best - shift + 0.5 : coarse;
}

double _refineAxis(double coarse, int a, int b) {
  int margin(int v) => v < _kFinePeak - v ? v : _kFinePeak - v;
  return margin(a) >= margin(b) ? _refine(coarse, a, 0) : _refine(coarse, b, _kFineShift);
}

/// Decodes a coordinate image to subpixel precision.
///
/// All three images are rendered with the same geometry: [coarse] from [coordinateSource], [fine]
/// and [fineShifted] from [fineCoordinateSource] with `shifted` false and true.
Vec2 decodeFine(Uint8List coarse, Uint8List fine, Uint8List fineShifted, int i) {
  final c = decode(coarse, i);
  return Vec2(
    _refineAxis(c.x, fine[i * 4], fineShifted[i * 4]),
    _refineAxis(c.y, fine[i * 4 + 1], fineShifted[i * 4 + 1]),
  );
}

/// The three source images used to decode coordinates: [coordinateSource] and both phases of
/// [fineCoordinateSource].
final class CoordImages {
  final ui.Image coarse, fine, fineShifted;
  const CoordImages._(this.coarse, this.fine, this.fineShifted);

  static Future<CoordImages> create() async =>
      CoordImages._(await coordinateSource(), await fineCoordinateSource(), await fineCoordinateSource(shifted: true));

  void dispose() {
    coarse.dispose();
    fine.dispose();
    fineShifted.dispose();
  }
}

/// Renders the three coordinate images with [doc] for the viewport at output LOD 0 and returns a
/// function that maps output pixel i to the C coordinates it shows, to subpixel precision.
Future<Vec2 Function(int i)> renderShown(ShaderRegistry shaders, CoordImages images, EditDocument doc) async {
  Future<Uint8List> one(ui.Image src) async {
    final r = await renderAlign(shaders, src, doc, DocPurpose.viewport);
    try {
      return await readRgba(r.image);
    } finally {
      r.dispose();
    }
  }

  final a = await one(images.coarse), b = await one(images.fine), c = await one(images.fineShifted);
  return (i) => decodeFine(a, b, c, i);
}

Future<Uint8List> readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Decodes the C coordinates shown by a pixel of a coordinate image: under bilinear sampling, the
/// decoded value + 0.5.
Vec2 decode(Uint8List px, int i) => Vec2(px[i * 4] + 0.5, px[i * 4 + 1] + 0.5);

Future<DocRenderResult> renderAlign(
  ShaderRegistry shaders,
  ui.Image coords,
  EditDocument doc,
  DocPurpose p, {
  NodeId? mask,
}) => DocRenderExecutor(shaders).render(
  DocRenderRequest(
    document: doc,
    purpose: p,
    source: CanonicalSource(coords, kAlignSource),
    outputLod: p.spec.lod is OutLodByCaller ? 0 : null,
    maskLocal: mask,
  ),
);

/// Deterministic fake segmenter: on the guide of [p] (samGuide or smartRegionGuide), returns the
/// 4-connected region around the seed whose content belongs to A.
///
/// The raster component takes its frame from the guide; no crop math is involved.
Future<RasterComponent> fakeSegment(
  ShaderRegistry shaders,
  ui.Image coords,
  EditDocument doc,
  DocPurpose p,
  Vec2 seedC,
  String id,
) async {
  final g = await renderAlign(shaders, coords, doc, p);
  final frame = g.canonicalFrame!;
  final px = await readRgba(g.image);
  g.dispose();
  final w = frame.width, h = frame.height;
  final mask = Uint8List(w * h);
  final seed = frame.pixelAt(seedC)!;
  final queue = Queue<(int, int)>()..add(seed);
  while (queue.isNotEmpty) {
    final (x, y) = queue.removeFirst();
    if (x < 0 || y < 0 || x >= w || y >= h) continue;
    final i = y * w + x;
    if (mask[i] != 0) continue;
    final s = decode(px, i);
    if (!inA(s.x, s.y)) continue;
    mask[i] = 255;
    queue
      ..add((x + 1, y))
      ..add((x - 1, y))
      ..add((x, y + 1))
      ..add((x, y - 1));
  }
  final a = MaskAsset(mask, w, h);
  return RasterComponent(
    id: NodeId(id),
    asset: AssetRef(a.id, w, h, mask),
    frame: frame,
    provenance: RasterProvenance(
      producer: 'test',
      seeds: [(seedC.x, seedC.y, 1)],
      guideTap: 'retouched',
      guideMaxEdge: math.max(w, h),
    ),
  );
}
