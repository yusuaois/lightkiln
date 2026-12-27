import 'dart:math' as math;
import 'dart:ui' as ui;

import '../core/document/document.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../core/registry/retouch_tools.dart';
import '../render/graph/shader_registry.dart';
import '../render/graph/v2/named_uniforms.dart';
import '../render/graph/v2/passes.dart';
import '../render/raster/stroke_fold.dart';
import '../render/raster/stroke_rasterizer.dart';
import '../render/tiles/tile_id.dart';
import 'clone_tool.dart';
import 'heal_tool.dart';
import 'history_tool.dart';

/// Rendering side of a retouch tool. The data side (tool id, version, codec) is in
/// `lib/core/registry/retouch_tools.dart` and matches by [toolId], so that the document model stays
/// plain data.
///
/// A tool only decides where a stroke takes its content and how it is mixed in. It does not deal
/// with coordinates, tiles, caching or layers: the rasterizer provides the coverage
/// ([RetouchPaintContext.coverage]) and the executor prepares the canvas and inputs.
abstract class RetouchToolRuntime {
  const RetouchToolRuntime();

  String get toolId;

  /// Shaders of this tool, checked with those of the render graph. A missing one makes the whole
  /// render fail.
  Set<ShaderId> get shaders;

  /// Returns the range that a stroke reads from the segment input, in C pixels, including halo and
  /// bilinear neighbors. Null when it does not read its own layer (history brush). A stroke whose
  /// range touches the target of an earlier one in the segment starts a new segment.
  ui.Rect? readFootprint(RetouchStroke s);

  /// Whether a stroke can be rendered. If not (history brush without its snapshot, spot heal
  /// without a source), it is skipped and its data stays.
  bool canRender(RetouchStroke s, EditDocument doc) => true;

  /// Draws a stroke onto the segment canvas, with one srcOver draw per stroke.
  Future<void> paint(RetouchPaintContext ctx, RetouchStroke s);

  /// Returns how far the coverage rectangle extends beyond the stroke bounds, in C pixels. Heal
  /// tools read a ring around the target ([retouchCoverageRect]).
  double coverageHalo(Stroke s) => 0;

  /// Returns the pixel rectangle on the grid of [frame] that is read from the segment input to draw
  /// [rect], the coverage rectangle of a stroke or part of it. Null when it reads none (history
  /// brush).
  ///
  /// Includes bilinear neighbors and is clamped to the layer, because the shader clamps positions
  /// outside to the texel at the edge. Region renders composite only this part of the segment input
  /// ([RetouchPlan]).
  TileRect? readPixels(RetouchStroke s, TileRect rect, RasterFrame frame) => null;

  /// Whether a stroke with a large coverage rectangle may be split into pieces with a patch each.
  /// Heal cannot, because its membrane is solved for the whole stroke.
  bool get splittable => true;

  /// Whether the strokes need membranes (heal tools). These depend only on the segment input and
  /// the executor caches them ([RetouchPaintContext.membranes]).
  bool get hasMembranes => false;
}

/// Returns [rect] shifted by [o], which can be fractional pixels, rounded outward and expanded by 1
/// pixel for bilinear neighbors, clamped to the layer of [frame]. A rectangle completely outside
/// becomes a row or column at the edge, where the shader clamps its samples.
TileRect shiftedReadRect(TileRect rect, Vec2 o, RasterFrame frame) {
  final w = frame.width, h = frame.height;
  final l = (rect.left + o.x).floor() - 1, t = (rect.top + o.y).floor() - 1;
  final r = (rect.right + o.x).ceil() + 1, b = (rect.bottom + o.y).ceil() + 1;
  return TileRect(
    l.clamp(0, w - 1),
    t.clamp(0, h - 1),
    r.clamp(1, w),
    b.clamp(1, h),
  );
}

/// Returns the range that a stroke writes, in C pixels: its bounds and the antialiased edge. This
/// is the target for splitting into segments.
///
/// At LOD m the antialiased edge is 2^(m−1) C pixels. 4 C pixels are exact up to LOD 3; beyond
/// that, edges of adjacent strokes may overlap by less than a pixel, which is negligible. Strokes
/// thinner than r* on the layer (`dab_coverage.frag`) reach 0 only 2^m C pixels from their center
/// line, for which this is exact up to LOD 2. Pixel dependencies use [retouchCoverageRect] instead.
ui.Rect retouchTargetBounds(RetouchStroke s) =>
    (s.stroke.bounds ?? ui.Rect.zero).inflate(4);

/// Returns the width of the ring in C pixels that heal tools read around the target, which provides
/// the boundary colors.
double healHalo(Stroke s) => healHaloForRadius(s.radius);

/// Returns [healHalo] for a brush radius in C pixels. For estimating the range of checkpoints
/// before a stroke exists.
double healHaloForRadius(double radius) => 0.5 * radius + 4;

/// Built-in tools, matched by [RetouchTool.toolId].
const retouchRuntimes = <RetouchToolRuntime>[
  CloneToolRuntime(),
  HealToolRuntime(toolId: 'heal'),
  HealToolRuntime(toolId: 'spotHeal'),
  HistoryToolRuntime(),
];

RetouchToolRuntime? retouchRuntimeFor(String toolId) {
  for (final t in retouchRuntimes) {
    if (t.toolId == toolId) return t;
  }
  return null;
}

/// Part of the retouched image of a snapshot on the canonical layer
/// ([RetouchPaintContext.snapshot]).
typedef RetouchSnapshotImage = ({ui.Image image, TileRect rect});

/// Returns the coverage rectangle of [s] on the pixel grid of [frame], the canonical layer: its
/// bounds expanded by [halo] and the antialiased edge, rounded outward, plus 2 pixels on each side,
/// clipped to the layer. Null when it does not touch the layer.
///
/// Painting and dependencies both use this pixel rectangle and not one in C, because on coarse LODs
/// antialiasing and rounding exceed the margin in C.
TileRect? retouchCoverageRect(Stroke s, RasterFrame frame, {double halo = 0}) {
  final b = s.bounds;
  if (b == null) return null;
  final c = b.inflate(halo);
  final x0 = math.max(0, frame.toPixelX(c.left).floor() - 2);
  final y0 = math.max(0, frame.toPixelY(c.top).floor() - 2);
  final x1 = math.min(frame.width, frame.toPixelX(c.right).ceil() + 2);
  final y1 = math.min(frame.height, frame.toPixelY(c.bottom).ceil() + 2);
  if (x1 <= x0 || y1 <= y0) return null;
  return TileRect(x0, y0, x1, y1);
}

/// What a retouch tool can use to draw a stroke.
final class RetouchPaintContext {
  final ShaderRegistry shaders;
  final StrokeRasterizer rasterizer;

  /// Canvas in canonical pixels (the grid of [frame]), already showing the content before this
  /// stroke. When only a part is drawn, the canvas is translated to it and layer coordinates still
  /// apply.
  final ui.Canvas canvas;

  /// The part [inputRect] of the segment input, which all strokes of a segment read. Must contain
  /// what this stroke reads.
  final ui.Image input;
  final TileRect inputRect;
  final RasterFrame frame;

  /// Pixel range of the source [0, W]×[0, H] on the canvas. Clone and heal take nothing from
  /// outside.
  final ui.Rect sourcePixels;

  /// Draws only this part, in layer pixels. Null means the whole coverage rectangle of the stroke.
  final TileRect? clip;

  /// Returns the retouched image of snapshot [id] on the same frame, covering at least [rect] of
  /// the layer. The executor renders and owns it. Null when it cannot be rendered.
  final Future<RetouchSnapshotImage?> Function(NodeId id, TileRect rect) snapshot;

  /// Returns the membranes of heal tools ([RetouchToolRuntime.hasMembranes]). The executor caches
  /// them, because they depend only on the segment input and not on the canvas, and calls `compute`
  /// when missing. The caller owns the images (put them into [keepAlive]). Null means to compute
  /// them directly.
  final Future<List<ui.Image>> Function(
    RetouchStroke s,
    Future<List<ui.Image>> Function() compute,
  )? membranes;

  /// Whether the coverage of the stroke is `deferred` (`StrokeRasterizer.rasterize`). Live sessions
  /// set it for frames, where no pass waits. The caller rasterizes the canvas in the same way.
  final bool deferred;

  /// Folded result of the final chunks of a stroke being painted (`fold` of
  /// `StrokeRasterizer.rasterize`), not owned by this object. Only live sessions set it.
  final StrokeFold? fold;

  /// For wide-range photos: returns the content before this stroke on [rect] of the layer, because
  /// wide images cannot be mixed with srcOver on the canvas (`core/wide_mix.frag`). Null for
  /// standard photos.
  final Future<ui.Image> Function(TileRect rect)? under;

  bool get wide => under != null;

  /// Images that recorded draws refer to. The executor disposes them after the segment is
  /// rasterized.
  final List<ui.Image> keepAlive;

  RetouchPaintContext({
    required this.shaders,
    required this.rasterizer,
    required this.canvas,
    required this.input,
    required this.inputRect,
    required this.frame,
    required this.sourcePixels,
    required this.snapshot,
    this.clip,
    this.membranes,
    this.deferred = false,
    this.fold,
    this.under,
    List<ui.Image>? keepAlive,
  }) : keepAlive = keepAlive ?? [];

  /// Draws the stroke onto the canvas: fills [rect], the rectangle of [coverage], with the shader
  /// of [u] and disposes the shader.
  Future<void> draw(NamedUniforms u, ui.Image coverage, ui.Rect rect) async {
    if (wide) return blendWide(await passToRect(u, TileRect.enclosing(rect), deferred: deferred), coverage, rect);
    canvas.drawRect(rect, ui.Paint()..shader = u.shader);
    u.dispose();
  }

  /// Mixes [over], of the size of [rect], by [coverage] into the content before the stroke and
  /// draws the result onto the canvas, for wide-range photos. Takes ownership of [over].
  Future<void> blendWide(ui.Image over, ui.Image coverage, ui.Rect rect) async {
    keepAlive.add(over);
    final at = TileRect.enclosing(rect);
    final below = await under!(at);
    keepAlive.add(below);
    final out = await mixWide(shaders, below, over, coverage, deferred: deferred);
    keepAlive.add(out);
    drawPixels(canvas, out, at);
  }

  /// Scale from C pixels to canvas pixels. Both axes are equal for an isotropic frame.
  double get scaleX => frame.width / frame.extent.width;
  double get scaleY => frame.height / frame.extent.height;

  /// Pixel range of the layer.
  TileRect get layerRect => TileRect(0, 0, frame.width, frame.height);

  /// Converts an offset in C to canvas pixels.
  Vec2 offsetToPixels(Vec2 o) => Vec2(o.x * scaleX, o.y * scaleY);

  /// Binds the segment input to `uInput` of [u] with its rectangle in the layer (`uInRect`) and the
  /// range of the layer (`uValidRect`). The shader samples by pixel index of the layer, whichever
  /// part the input covers.
  void bindInput(NamedUniforms u) {
    final r = inputRect;
    u.vec4('uInRect', r.left.toDouble(), r.top.toDouble(), r.width.toDouble(), r.height.toDouble());
    u.vec4('uValidRect', 0, 0, frame.width.toDouble(), frame.height.toDouble());
    u.sampler('uInput', input);
  }

  /// Rasterizes the coverage of the stroke on its coverage rectangle ([retouchCoverageRect])
  /// intersected with [clip]. The canvas is translated and the points stay the same, so a pixel is
  /// bit-identical in every rectangle. Returns the image, which the caller disposes, and its pixel
  /// rectangle in the layer, or null when that is empty.
  Future<(ui.Image, ui.Rect)?> coverage(Stroke s, {double halo = 0}) async {
    var r = retouchCoverageRect(s, frame, halo: halo);
    if (r != null && clip != null) r = r.intersect(clip!);
    if (r == null || r.isEmpty) return null;
    final img = await rasterizer.rasterize(frame, [s], region: r.toRect(), fold: fold, deferred: deferred);
    return (img, r.toRect());
  }
}
