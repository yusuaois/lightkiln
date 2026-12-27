import '../geometry/geometry_chain.dart';
import '../geometry/vec.dart';
import 'adjustment_params.dart';
import 'crop_params.dart';
import 'lens_correction_params.dart';
import 'perspective_params.dart';

/// Converts the v1 parameter models to [GeometryParams]. The geometry code does not depend on the
/// models.

extension CropParamsGeometry on CropParams {
  OrientGeometry get orientGeometry => OrientGeometry(
    quarterTurns: orientation,
    straighten: straighten,
    flipH: flipH,
    flipV: flipV,
  );

  CropBox get cropBox => CropBox(x: x, y: y, width: width, height: height);

  /// Only orientation and crop box, without lens and perspective.
  GeometryParams get geometry =>
      GeometryParams(orient: orientGeometry, crop: cropBox);
}

extension PerspectiveParamsGeometry on PerspectiveParams {
  PerspectiveGeometry get geometry => isIdentity
      ? PerspectiveGeometry.none
      : PerspectiveGeometry([for (final q in sourceQuad) Vec2(q.x, q.y)]);
}

extension LensCorrectionParamsGeometry on LensCorrectionParams {
  /// With distortion off the coefficients are 0 and nothing is scaled. TCA and vignetting do not
  /// affect the geometry of the G channel.
  LensGeometry get geometry => distortionEnabled
      ? LensGeometry(
          k1: distortionK1,
          k2: distortionK2,
          k3: distortionK3,
          k4: distortionK4,
          k5: distortionK5,
          centerX: opticalCenterX,
          centerY: opticalCenterY,
          scale: distortionScale,
        )
      : LensGeometry.none;
}

extension AdjustmentParamsGeometry on AdjustmentParams {
  GeometryParams get geometry => GeometryParams(
    lens: lensCorrection.geometry,
    perspective: perspective.geometry,
    orient: crop.orientGeometry,
    crop: crop.cropBox,
  );

  /// Builds the geometry chain on a canonical grid of [width]×[height].
  GeometryChain geometryChain(int width, int height) =>
      GeometryChain.of(SourceInfo(width, height), geometry);
}
