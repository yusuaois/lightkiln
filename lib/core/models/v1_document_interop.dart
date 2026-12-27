import '../document/document.dart';
import '../geometry/geometry_chain.dart';
import 'adjustment_params.dart';
import 'crop_params.dart';

/// Converts between v1 parameters and the global part of [EditDocument].
///
/// Used where global parameters still have the v1 shape: .xmp presets, XMP import, AI suggestions
/// and grouped sync. Covers develop, geometry and super-resolution, not local adjustments or
/// retouch layers (v1 locals are converted in `persistence/migrations/v1_locals.dart`).
extension AdjustmentParamsDevelop on AdjustmentParams {
  /// Global develop fields of v1 (`lutIntensity` is `lutIntensityA` in v2).
  DevelopParams toDevelop({DevelopParams base = DevelopParams.neutral}) =>
      base.copyWith(
        exposure: exposure,
        temperature: temperature,
        tint: tint,
        contrast: contrast,
        highlights: highlights,
        shadows: shadows,
        whites: whites,
        blacks: blacks,
        saturation: saturation,
        vibrance: vibrance,
        sharpenAmount: sharpenAmount,
        sharpenRadius: sharpenRadius,
        sharpenMasking: sharpenMasking,
        denoiseLuma: denoiseLuma,
        denoiseColor: denoiseColor,
        lutNameA: lutNameA,
        lutIntensityA: lutIntensity,
        lutNameB: lutNameB,
        lutIntensityB: lutIntensityB,
        curves: curves,
        hsl: hsl,
        grain: grain,
      );
}

extension DocumentGeometryCrop on DocumentGeometry {
  /// Orientation and crop box as v1 [CropParams], which the crop UI uses.
  CropParams get cropParams => CropParams(
    x: crop.x,
    y: crop.y,
    width: crop.width,
    height: crop.height,
    orientation: orient.quarterTurns,
    straighten: orient.straighten,
    flipH: orient.flipH,
    flipV: orient.flipV,
  );

  DocumentGeometry withCropParams(CropParams c) => copyWith(
    orient: OrientGeometry(
      quarterTurns: c.orientation,
      straighten: c.straighten,
      flipH: c.flipH,
      flipV: c.flipV,
    ),
    crop: CropBox(x: c.x, y: c.y, width: c.width, height: c.height),
  );
}

extension EditDocumentV1Global on EditDocument {
  /// Global parameters as v1: develop, geometry and super-resolution. No local adjustments or brush
  /// marks.
  AdjustmentParams get v1Global {
    final d = develop;
    return AdjustmentParams(
      exposure: d.exposure,
      temperature: d.temperature,
      tint: d.tint,
      contrast: d.contrast,
      highlights: d.highlights,
      shadows: d.shadows,
      whites: d.whites,
      blacks: d.blacks,
      saturation: d.saturation,
      vibrance: d.vibrance,
      sharpenAmount: d.sharpenAmount,
      sharpenRadius: d.sharpenRadius,
      sharpenMasking: d.sharpenMasking,
      denoiseLuma: d.denoiseLuma,
      denoiseColor: d.denoiseColor,
      lutNameA: d.lutNameA,
      lutIntensity: d.lutIntensityA,
      lutNameB: d.lutNameB,
      lutIntensityB: d.lutIntensityB,
      curves: d.curves,
      hsl: d.hsl,
      grain: d.grain,
      crop: geometry.cropParams,
      lensCorrection: geometry.lens,
      perspective: geometry.perspective,
      srEnabled: output.srEnabled,
      srScale: output.srScale,
    );
  }

  /// Writes the global parameters of a v1 view back.
  ///
  /// Local adjustments, retouch layers, snapshots and unknown keys stay. `locals` and `brushMarks`
  /// in [g] are ignored.
  EditDocument withV1Global(AdjustmentParams g) {
    final next = copyWith(
      develop: g.toDevelop(base: develop),
      geometry: geometry
          .withCropParams(g.crop)
          .copyWith(lens: g.lensCorrection, perspective: g.perspective),
      output: output.copyWith(srEnabled: g.srEnabled, srScale: g.srScale),
    );
    return next == this ? this : next;
  }
}
