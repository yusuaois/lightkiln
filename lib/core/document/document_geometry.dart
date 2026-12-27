import 'package:flutter/foundation.dart';

import '../geometry/geometry_chain.dart';
import '../geometry/vec.dart';
import '../models/lens_correction_params.dart';
import '../models/perspective_params.dart';
import 'raw_json.dart';

/// Geometry of a document: lens, perspective, orientation and crop.
///
/// These are the full settings: coefficients stay when distortion is off, and the lens also holds
/// TCA and vignetting. [GeometryChain] gets only [params], the part that changes coordinates. Lens
/// and perspective reuse the v1 value types and are encoded by codec_v2.
@immutable
final class DocumentGeometry {
  final LensCorrectionParams lens;
  final PerspectiveParams perspective;
  final OrientGeometry orient;
  final CropBox crop;

  /// Unknown keys, including those in lens / perspective / orient / crop.
  JsonExtras get extras => _extras ?? JsonExtras.empty;
  final JsonExtras? _extras;

  const DocumentGeometry({
    this.lens = LensCorrectionParams.neutral,
    this.perspective = PerspectiveParams.identity,
    this.orient = OrientGeometry.none,
    this.crop = CropBox.full,
    JsonExtras? extras,
  }) : _extras = extras;

  static const identity = DocumentGeometry();

  /// Geometry parameters for [GeometryChain].
  ///
  /// With distortion off the coefficients are 0 and nothing is scaled. TCA and vignetting do not
  /// change coordinates.
  GeometryParams get params => GeometryParams(
    lens: lens.distortionEnabled
        ? LensGeometry(
            k1: lens.distortionK1,
            k2: lens.distortionK2,
            k3: lens.distortionK3,
            k4: lens.distortionK4,
            k5: lens.distortionK5,
            centerX: lens.opticalCenterX,
            centerY: lens.opticalCenterY,
            scale: lens.distortionScale,
          )
        : LensGeometry.none,
    perspective: perspective.isIdentity
        ? PerspectiveGeometry.none
        : PerspectiveGeometry([
            for (final q in perspective.sourceQuad) Vec2(q.x, q.y),
          ]),
    orient: orient,
    crop: crop,
  );

  /// Builds the geometry chain on the grid of [source].
  GeometryChain chainFor(SourceInfo source) => GeometryChain.of(source, params);

  DocumentGeometry copyWith({
    LensCorrectionParams? lens,
    PerspectiveParams? perspective,
    OrientGeometry? orient,
    CropBox? crop,
  }) => DocumentGeometry(
    lens: lens ?? this.lens,
    perspective: perspective ?? this.perspective,
    orient: orient ?? this.orient,
    crop: crop ?? this.crop,
    extras: _extras,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is DocumentGeometry &&
          lens == other.lens &&
          perspective == other.perspective &&
          orient == other.orient &&
          crop == other.crop &&
          extras == other.extras);

  @override
  int get hashCode => Object.hash(lens, perspective, orient, crop, extras);
}
