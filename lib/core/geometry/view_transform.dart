import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show Matrix4, MatrixUtils;

import 'geometry_chain.dart';
import 'raster_frame.dart';
import 'vec.dart';

/// Converts between display coordinates and normalized coordinates of [space].
///
/// Overlays use it to map gestures into the space of their data and to draw that data on screen.
@immutable
final class ChainView {
  final GeometryChain chain;
  final ViewTransform view;
  final GeoSpace space;

  ChainView(this.chain, Size displaySize, this.space)
    : view = ViewTransform(
        outputSize: chain.sizeOf(GeoSpace.output),
        displaySize: displaySize,
      );

  /// Converts display coordinates to normalized coordinates of [space]. Null outside the domain.
  ///
  /// With [clampToOutput] the point is first clamped to the output.
  Offset? displayToSpaceNorm(Offset d, {bool clampToOutput = true}) {
    var n = view.displayToOutputNorm(d);
    if (clampToOutput) {
      n = Offset(n.dx.clamp(0.0, 1.0), n.dy.clamp(0.0, 1.0));
    }
    return chain
        .mapNorm(Vec2.fromOffset(n), from: GeoSpace.output, to: space)
        ?.toOffset();
  }

  /// Converts normalized coordinates of [space] to display coordinates. Null beyond the horizon.
  Offset? spaceNormToDisplay(Offset n) {
    final o = chain.mapNorm(
      Vec2.fromOffset(n),
      from: space,
      to: GeoSpace.output,
    );
    return o == null ? null : view.outputNormToDisplay(o.toOffset());
  }

  /// Length on the display of a horizontal segment in [space] that starts at [center].
  ///
  /// [r] is relative to the width of [space]. Uses a local linearization.
  double spaceLengthToDisplay(double r, Offset center) {
    final p = chain.normToPx(space, Vec2.fromOffset(center));
    final j = chain.jacobian(p, from: space, to: GeoSpace.output);
    if (j == null) return 0;
    final len = chain.normToPx(space, Vec2(r, 0)).x;
    return view.outputLengthToDisplay(j.transform(Vec2(len, 0)).length);
  }

  /// Canvas matrix from the pixels of a [width]×[height] bitmap that covers all of [space] to the
  /// display.
  ///
  /// Null when a lens stage that is not the identity lies between [space] and the output.
  Matrix4? imageToDisplayMatrix(int width, int height) {
    final toOutput = chain.canvasMatrix(from: space, to: GeoSpace.output);
    if (toOutput == null) return null;
    final sz = chain.sizeOf(space);
    return view.outputToDisplayMatrix()
      ..multiply(toOutput)
      ..multiply(
        Matrix4.diagonal3Values(sz.width / width, sz.height / height, 1),
      );
  }

  /// Frame between normalized coordinates and the pixels of a [width]×[height] bitmap.
  static RasterFrame imageFrame(int width, int height) =>
      RasterFrame.covering(1, 1, width, height);
}

/// Maps between output, display and screen. Overlays take gestures, cursors and handles only from
/// here.
///
/// - Output: an image of [outputSize] pixels, at full size or any space shown at the same scale,
///   such as oriented space while editing the crop
/// - Display: the output scaled by `BoxFit.contain` to [displaySize] logical pixels, the local
///   coordinates of overlays inside the `InteractiveViewer`
/// - Screen: logical pixels of the viewport of the `InteractiveViewer`. Its child is a `Center`
///   that fills the viewport, and [viewerMatrix] maps the child to the viewport
@immutable
final class ViewTransform {
  final Size outputSize;
  final Size displaySize;
  final Matrix4? viewerMatrix;
  final Size? viewportSize;

  const ViewTransform({
    required this.outputSize,
    required this.displaySize,
    this.viewerMatrix,
    this.viewportSize,
  });

  /// Output in normalized coordinates (size 1×1), for data stored as normalized output coordinates.
  ///
  /// [outputToDisplay] and [displayToOutput] then use normalized values directly.
  const ViewTransform.normalized({
    required this.displaySize,
    this.viewerMatrix,
    this.viewportSize,
  }) : outputSize = const Size(1, 1);

  double get _sx => displaySize.width / outputSize.width;
  double get _sy => displaySize.height / outputSize.height;

  // ---- Output ↔ display ----

  Offset outputToDisplay(Vec2 o) => Offset(o.x * _sx, o.y * _sy);

  Vec2 displayToOutput(Offset d) => Vec2(d.dx / _sx, d.dy / _sy);

  /// Converts normalized output coordinates to display coordinates.
  Offset outputNormToDisplay(Offset n) =>
      Offset(n.dx * displaySize.width, n.dy * displaySize.height);

  /// Converts display coordinates to normalized output coordinates.
  Offset displayToOutputNorm(Offset d) =>
      Offset(d.dx / displaySize.width, d.dy / displaySize.height);

  /// Converts a length in output pixels to the display. Both axes have the same scale.
  double outputLengthToDisplay(double l) => l * _sx;

  /// Canvas matrix from output to display.
  Matrix4 outputToDisplayMatrix() =>
      Matrix4.diagonal3Values(_sx, _sy, 1);

  // ---- Display ↔ screen (viewport) ----

  Offset get _centerOffset {
    final vp = viewportSize ?? displaySize;
    return Offset(
      (vp.width - displaySize.width) / 2,
      (vp.height - displaySize.height) / 2,
    );
  }

  Offset displayToScreen(Offset d) {
    final child = d + _centerOffset;
    final m = viewerMatrix;
    return m == null ? child : MatrixUtils.transformPoint(m, child);
  }

  /// Null when the viewport is singular (scale 0).
  Offset? screenToDisplay(Offset s) {
    final m = viewerMatrix;
    Offset child = s;
    if (m != null) {
      final inv = Matrix4.tryInvert(m);
      if (inv == null) return null;
      child = MatrixUtils.transformPoint(inv, s);
    }
    return child - _centerOffset;
  }

  Offset outputToScreen(Vec2 o) => displayToScreen(outputToDisplay(o));

  Vec2? screenToOutput(Offset screenLogical) {
    final d = screenToDisplay(screenLogical);
    return d == null ? null : displayToOutput(d);
  }

  /// Only for drawing things that are already in output space.
  Matrix4 outputToScreenMatrix() {
    final c = _centerOffset;
    final m = (viewerMatrix ?? Matrix4.identity()).clone()
      ..translateByDouble(c.dx, c.dy, 0, 1)
      ..multiply(outputToDisplayMatrix());
    return m;
  }

  /// The visible part of the output, in output pixels, and its display rectangle. Null when nothing
  /// is visible.
  ///
  /// The display rectangle is clipped to the image. Less than one logical pixel on screen counts as
  /// not visible.
  ({Rect output, Rect display})? visibleRegion() {
    final vp = viewportSize ?? displaySize;
    final m = viewerMatrix;
    final inv = m == null ? Matrix4.identity() : Matrix4.tryInvert(m);
    if (inv == null) return null;
    final corners = [
      Offset.zero,
      Offset(vp.width, 0),
      Offset(0, vp.height),
      Offset(vp.width, vp.height),
    ].map((c) => MatrixUtils.transformPoint(inv, c) - _centerOffset).toList();
    final left = corners.map((c) => c.dx).reduce(math.min).clamp(0.0, displaySize.width);
    final top = corners.map((c) => c.dy).reduce(math.min).clamp(0.0, displaySize.height);
    final right = corners.map((c) => c.dx).reduce(math.max).clamp(0.0, displaySize.width);
    final bottom = corners.map((c) => c.dy).reduce(math.max).clamp(0.0, displaySize.height);
    final zoom = m?.getMaxScaleOnAxis() ?? 1;
    if ((right - left) * zoom < 1 || (bottom - top) * zoom < 1) return null;
    final tl = displayToOutput(Offset(left, top));
    final br = displayToOutput(Offset(right, bottom));
    return (
      output: Rect.fromLTRB(tl.x, tl.y, br.x, br.y),
      display: Rect.fromLTRB(left, top, right, bottom),
    );
  }

  Rect? visibleOutputRect() => visibleRegion()?.output;

  /// Output LOD for the current zoom: the largest k whose resolution still covers the physical
  /// pixels.
  ///
  /// [zoom] is the scale of the viewport, [dpr] the device pixel ratio, [maxLod] the top of the
  /// pyramid.
  int displayLod({required double zoom, required double dpr, int maxLod = 30}) {
    final neededW = displaySize.width * zoom * dpr;
    final neededH = displaySize.height * zoom * dpr;
    var k = 0;
    while (k < maxLod &&
        outputSize.width / (1 << (k + 1)) >= neededW &&
        outputSize.height / (1 << (k + 1)) >= neededH) {
      k++;
    }
    return k;
  }
}
