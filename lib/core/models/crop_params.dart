import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../geometry/geometry_chain.dart';
import 'geometry_adapter.dart';

@immutable
class CropParams {
  /// Crop box, normalized to 0–1.
  final double x;
  final double y;
  final double width;
  final double height;

  /// Quarter turns: 0–3 for 0°, 90°, 180° and 270° clockwise.
  final int orientation;

  /// Straighten angle in degrees, −45 to 45.
  final double straighten;

  final bool flipH;
  final bool flipV;

  const CropParams({
    this.x = 0.0,
    this.y = 0.0,
    this.width = 1.0,
    this.height = 1.0,
    this.orientation = 0,
    this.straighten = 0.0,
    this.flipH = false,
    this.flipV = false,
  });

  static const identity = CropParams();

  bool get isIdentity =>
      x == 0.0 &&
      y == 0.0 &&
      width == 1.0 &&
      height == 1.0 &&
      orientation == 0 &&
      straighten == 0.0 &&
      !flipH &&
      !flipV;

  /// Whether [orientation] swaps width and height.
  bool get orientationSwapsAxes => orientation % 2 == 1;

  GeometryChain _chain(int srcW, int srcH) =>
      GeometryChain.of(SourceInfo(srcW, srcH), geometry);

  /// Aspect ratio of the cropped output, from the output size of [GeometryChain].
  double outAspectFor(double srcW, double srcH) {
    final out = _chain(srcW.round(), srcH.round()).outputSize;
    return out.width / out.height;
  }

  CropParams copyWith({
    double? x,
    double? y,
    double? width,
    double? height,
    int? orientation,
    double? straighten,
    bool? flipH,
    bool? flipV,
  }) => CropParams(
    x: x ?? this.x,
    y: y ?? this.y,
    width: width ?? this.width,
    height: height ?? this.height,
    orientation: orientation ?? this.orientation,
    straighten: straighten ?? this.straighten,
    flipH: flipH ?? this.flipH,
    flipV: flipV ?? this.flipV,
  );

  /// Width / height of the picture before the crop, after the quarter turns.
  double photoAspectFor(int srcW, int srcH) => orientationSwapsAxes ? srcH / srcW : srcW / srcH;

  /// Replaces the box by the largest centered one with width / height [aspect]. For [photo] see
  /// [photoAspectFor].
  CropParams withLargestFrame(double aspect, double photo) {
    final w = math.min(1.0, aspect / photo), h = math.min(1.0, photo / aspect);
    return copyWith(x: 0.5 - w / 2, y: 0.5 - h / 2, width: w, height: h);
  }

  /// Turns the picture by 90°. The box turns with it and frames the same content.
  CropParams turned({required bool clockwise}) => copyWith(
    x: math.max(0, clockwise ? 1 - (y + height) : y),
    y: math.max(0, clockwise ? x : 1 - (x + width)),
    width: height,
    height: width,
    orientation: (orientation + (clockwise ? 1 : -1)) % 4,
  );

  Map<String, dynamic> toJson() => {
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'orientation': orientation,
    'straighten': straighten,
    'flipH': flipH,
    'flipV': flipV,
  };

  factory CropParams.fromJson(Map<String, dynamic> j) => CropParams(
    x: (j['x'] as num?)?.toDouble() ?? 0.0,
    y: (j['y'] as num?)?.toDouble() ?? 0.0,
    width: (j['width'] as num?)?.toDouble() ?? 1.0,
    height: (j['height'] as num?)?.toDouble() ?? 1.0,
    orientation: (j['orientation'] as num?)?.toInt() ?? 0,
    straighten: (j['straighten'] as num?)?.toDouble() ?? 0.0,
    flipH: j['flipH'] as bool? ?? false,
    flipV: j['flipV'] as bool? ?? false,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is CropParams &&
          x == other.x &&
          y == other.y &&
          width == other.width &&
          height == other.height &&
          orientation == other.orientation &&
          straighten == other.straighten &&
          flipH == other.flipH &&
          flipV == other.flipV);

  @override
  int get hashCode =>
      Object.hash(x, y, width, height, orientation, straighten, flipH, flipV);
}
