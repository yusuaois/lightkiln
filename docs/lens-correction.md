# Lens correction

Lens correction removes distortion, dark corners (vignetting), and colored edges (lateral chromatic aberration). You can
set the values by hand, or let the app find them with **Auto**, which looks up the lens in the Lensfun database.

The values are part of the geometry of a document. The renderer applies all three corrections in the pass that also
crops and rotates, so the photo is resampled once.

## Distortion

The model is a polynomial of the radius with five coefficients:

```text
f(r) = s · r · (1 + k1·r² + k2·r⁴ + k3·r⁶ + k4·r⁸ + k5·r¹⁰)
```

`r` is the distance of a point in the source from the optical center, divided by half the diagonal. `f(r)` is its
distance in the corrected picture. `s` is a scale. It enlarges the result so that no area outside the photo shows at the
borders.

Rendering needs the opposite direction: which source point belongs to an output pixel. There is no closed formula for
it, so `LensPoly` ([lens_stage.dart](../lib/core/geometry/lens_stage.dart)) and the warp shader search for `r` with
Newton's method. Strong coefficients can make `f` turn back at some radius, and the photo would fold over itself. The
code finds that radius and never searches beyond it. [coordinates.md](coordinates.md#inverse-mapping) describes what
happens to pixels without a source point.

## Lateral chromatic aberration

A lens can project red and blue at a slightly different size than green. The correction has one factor each for red and
blue. The warp shader reads these channels at a position that is scaled around the optical center. Green stays in place
and defines the geometry, so masks and strokes don't depend on this correction.

## Vignetting

The brightness is divided by a polynomial of the radius, in linear light:

```text
v(ρ) = 1 + v1·ρ² + v2·ρ⁴ + v3·ρ⁶
```

`ρ` is measured in the corrected picture, before the scale `s`.

## Auto

`autoLensCorrection` ([lensfun_database.dart](../lib/services/lens/lensfun_database.dart)) needs the names of the camera
and the lens, the focal length, the aperture, and the aspect ratio of the photo. It works in three steps.

### 1. Find the lens

[lens_match.dart](../lib/services/lens/lens_match.dart) follows the matching rules of Lensfun:

- The camera is found by maker and model. It gives the lens mount and the crop factor.
- The name of the lens is split into words and numbers. All of them must appear in the name in the database. The mount,
  the focal range, and the maximum aperture must fit, and the score decides between several candidates.
- For a camera with a built-in lens, the mount is enough.
- A calibration that was made on a smaller sensor than that of the camera isn't used, because the corners weren't
  measured.

If nothing matches well, **Auto** changes nothing. A wrong correction is harder to notice than a missing one.

### 2. Interpolate the calibration

The database has calibrations for some focal lengths, apertures, and distances.
[lens_fit.dart](../lib/services/lens/lens_fit.dart) interpolates between them as Lensfun does: a cubic curve over the
focal length for distortion and chromatic aberration, and a weighted average over focal length, aperture, and distance
for vignetting. The subject distance isn't known, so it is treated as far away. Without an aperture there is no
vignetting correction.

### 3. Convert to the polynomial of the app

Lensfun describes the opposite direction: it maps a radius in the *corrected* picture to a radius in the source. It also
has several models, and measures radii in units of the short side of the calibration sensor. The conversion:

1. Samples the model of the database over the picture and inverts it numerically.
1. Fits the five coefficients to the samples with least squares.
1. Checks that the polynomial increases beyond the corner of the picture. If not, it fits again with a stronger penalty
   on the higher terms.
1. Computes the smallest scale that fills the frame.

If the remaining error is too large, the distortion isn't corrected. This concerns circular fisheye lenses, which this
polynomial can't describe. Vignetting is refitted too, because its radius is measured in the corrected picture. For
chromatic aberration, terms that depend on the radius are averaged into one factor for each channel.

The result is a set of ordinary slider values. The panel shows the name of the matched lens, and you can change every
value.

## The database

The XML files come from the Lensfun project, as the submodule `assets/lensfun`. They are bundled as assets and copied to
the application support folder at the first start and after an update of the app. They are read when the lens panel
needs them, in an isolate. A damaged file is skipped, and the others are used.

`LensfunUpdateService` ([lensfun_update_service.dart](../lib/services/lens/lensfun_update_service.dart)) can download a
newer version from the repository of the project. A download replaces the files only when every file in it can be read.

## Rules

- Keep `lens_match.dart` and `lens_fit.dart` close to the rules of Lensfun. The tests in `test/lens/` run over the whole
  database, so a change that breaks a lens shows up.
- Don't copy coefficients from the database into the document. They describe the opposite direction.
- Write the scale to the edit file only when it isn't 1. Existing edits must keep their encoding.
