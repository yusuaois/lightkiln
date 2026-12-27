import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/document/stroke.dart';
import '../../core/geometry/raster_frame.dart';

/// Limit for the long edge of the canonical level that reference colors are read from. The finest
/// pyramid level within it is used.
const kAutoMaskRefMaxEdge = 1024;

/// Lower limit of the tolerance. The upper limit is 1.
const kAutoMaskMinTolerance = 0.01;

/// Returns the level that provides reference colors for a source of [width] × [height]. Level m has
/// `ceil(w / 2^m) × ceil(h / 2^m)` pixels.
int autoMaskRefLevel(int width, int height) {
  var m = 0;
  while (math.max((width + (1 << m) - 1) >> m, (height + (1 << m) - 1) >> m) > kAutoMaskRefMaxEdge) {
    m++;
  }
  return m;
}

/// Returns the reference color of each point of a stroke: the texel of [level] that it falls into,
/// nearest neighbor and clamped to the layer.
///
/// [rgba] holds that level as RGBA8 (sRGB encoded), and [level] is its frame, whose extent uses
/// canonical coordinates like the stroke. The result has 3 bytes (R, G, B) per point and depends
/// neither on LOD nor on tiles. [head] holds known results for the first points, which are copied.
Uint8List strokeRefColors(StrokePoints points, RasterFrame level, Uint8List rgba, {Uint8List? head}) {
  assert(rgba.length == level.width * level.height * 4);
  final n = points.length;
  final out = Uint8List(n * 3);
  if (head != null) out.setAll(0, head);
  for (var i = (head?.length ?? 0) ~/ 3; i < n; i++) {
    final tx = level.toPixelX(points.x(i)).floor().clamp(0, level.width - 1);
    final ty = level.toPixelY(points.y(i)).floor().clamp(0, level.height - 1);
    final o = (ty * level.width + tx) * 4;
    out[3 * i] = rgba[o];
    out[3 * i + 1] = rgba[o + 1];
    out[3 * i + 2] = rgba[o + 2];
  }
  return out;
}

/// What rasterizing with a color gate (Auto Mask) needs. Shared by the strokes of a call.
@immutable
final class StrokeGate {
  /// The part [guideRect] of the canonical layer on the pixel grid of the coverage: RGBA8, sRGB
  /// encoded, opaque.
  final ui.Image guide;

  /// Integer position of [guide] on the pixel grid of the coverage frame. Must contain [neededFor]
  /// of what is drawn.
  final ui.Rect guideRect;

  /// Integer range of the canonical layer on the pixel grid of the coverage frame. The coverage
  /// layer can be larger; pixels outside use the texel at the edge.
  final ui.Rect layerRect;

  /// Tolerance, clamped to [kAutoMaskMinTolerance]..1.
  final double tolerance;

  /// Returns the reference colors of a stroke ([strokeRefColors]).
  final Uint8List Function(Stroke stroke) refsOf;

  const StrokeGate({
    required this.guide,
    required this.guideRect,
    required this.layerRect,
    required this.tolerance,
    required this.refsOf,
  });

  /// Returns the part of the canonical layer needed to draw [canvas], an integer rectangle on the
  /// pixel grid of the coverage frame: the texels its pixels fall into when clamped to [layerRect].
  ui.Rect neededFor(ui.Rect canvas) => ui.Rect.fromLTRB(
    canvas.left.clamp(layerRect.left, layerRect.right - 1),
    canvas.top.clamp(layerRect.top, layerRect.bottom - 1),
    canvas.right.clamp(layerRect.left + 1, layerRect.right),
    canvas.bottom.clamp(layerRect.top + 1, layerRect.bottom),
  );
}
