# Coordinates and geometry

Every position in an edit is stored in one space: the pixel grid of the decoded photo. Lens correction, perspective,
rotation, and crop never move stored data. They only change how that grid is projected to the output. A brush stroke
therefore stays on the same detail when you straighten or recrop the photo later.

All coordinate math lives in [lib/core/geometry/](../lib/core/geometry/). Code elsewhere asks `GeometryChain` or
`ViewTransform` for a mapping and doesn't write its own.

## Spaces

`GeoSpace` lists the spaces in forward order. Four stages connect them:

```text
canonical ──L──> lensCorrected ──H──> perspectiveCorrected ──O──> oriented ──K──> output
   C          lens distortion      perspective        quarter turns,      crop        O
                                                    straighten, flip
```

- **Canonical space (C)** is the grid of the decoded photo, `W × H` pixels. The document stores strokes, gradients,
  clone offsets, and sampled points here.
- **Output space (O)** is the finished picture at full size, after the crop.
- The spaces in between exist for computation. `oriented` is also the space that the crop editor works in.

The app adds two more spaces around the output, both in logical pixels: the *display* (the picture fitted into the
preview area) and the *screen* (after zoom and pan). `ViewTransform` maps between output, display, and screen.

## The source grid

`SourceInfo` in [source_info.dart](../lib/core/geometry/source_info.dart) describes the grid: `width`, `height`, the
orientation convention, and the decoder that produced it.

- RAW files (`SourceOrientation.libraw`): the output of LibRaw after it applied its own flip. `flip` is the LibRaw bit
  field (mirror, flip, transpose), not an EXIF orientation from 1 to 8.
- Other photos (`SourceOrientation.flutterCodec`): the grid that the image decoder returns. The decoder applies the EXIF
  orientation of JPEG and WebP, but not that of PNG and TIFF. `exif` records the value from the file and is
  informational.

The preview decode and the full decode of a RAW file use different demosaic methods but produce the same grid, so an
edit made on one fits the other.

## Pixel centers

A pixel `(i, j)` covers `[i, i+1) × [j, j+1)`, and its center is at `(i + 0.5, j + 0.5)`. The function `pixelCenter` in
[raster_frame.dart](../lib/core/geometry/raster_frame.dart) is the only place that adds the half pixel. In shaders,
`FlutterFragCoord()` and texel centers follow the same convention.

`RasterFrame` places a bitmap in a space. It holds the rectangle the bitmap covers (`extent`) and the size of the bitmap
in pixels:

```text
u = (x − x0) · width / (x1 − x0)
```

Each axis has its own ratio, which absorbs the rounding of reduced sizes. Use a `RasterFrame` for masks, guide images,
and any other bitmap that covers a region at a different resolution.

## Forward mapping

`GeometryChain.of(source, params)` builds the four stages. `toOutput` maps C to O.

**Lens (L).** The optical center is `o = (cx·W, cy·H)`, `R = ½·√(W² + H²)` is half the diagonal, and `s` is the zoom
applied after the correction:

```text
d  = x − o,   r = ‖d‖ / R
g(r) = 1 + k1·r² + k2·r⁴ + k3·r⁶ + k4·r⁸ + k5·r¹⁰
x' = o + s · d · g(r)
```

Geometry follows the green channel. Lateral chromatic aberration and vignetting change colors, not coordinates.

**Perspective (H).** `PerspectiveGeometry.sourceQuad` gives the normalized position in the input of each corner of the
output square. `solveHomography` turns the four pairs into a 3×3 matrix. In pixels, with `S = diag(W, H, 1)`:

```text
H = S · Hₙ⁻¹ · S⁻¹,   (x, y, w) = H · (x', 1),   x'' = (x / w, y / w)
```

A point with `w ≤ 0` lies beyond the horizon and has no image.

**Orientation (O).** `q` counts quarter turns, and `c` and `c_o` are the centers before and after:

```text
x''' = c_o + Rot(q·90° + straighten) · Flip · (x'' − c)
```

Rotation is clockwise because `y` points down. An odd `q` swaps width and height. Multiples of 90° use exact values
instead of `sin` and `cos`.

**Crop (K).** `CropBox` is normalized to the oriented size `W_o × H_o`:

```text
offset = (round(bx·W_o), round(by·H_o))
size   = (round(bw·W_o), round(bh·H_o))
x''''  = x''' − offset
```

The offset is a whole number of pixels. A crop, flip, or quarter turn therefore maps pixel centers to pixel centers and
needs no interpolation.

## Inverse mapping

Rendering runs backward: for each output pixel, find the point in C and sample there. `toCanonical` applies the inverse
stages from K to L. All of them have a closed form except the lens, which solves

```text
ρ · g(ρ) = r_out
```

for `ρ` with Newton's method. The polynomial is only monotonic up to `rMono`, the first root of its derivative. Past
that radius the image would fold over itself, and the point has no preimage.

- `toCanonical` returns `null` for a point without a preimage. Always handle it.
- The fragment shader [geometry_warp.frag](../assets/shaders/core/geometry_warp.frag) needs a color for every pixel. It
  clamps the radius to `rMono` and the position to the photo, which extends the edge pixels. Masks get zero coverage
  there instead.

The shader doesn't define the geometry a second time. `GeometryChain.warpGeometry` packs K⁻¹, O⁻¹, and H⁻¹ into one
matrix and passes the lens polynomial, so one sampling step covers the whole chain. Its Newton step count must equal
`kWarpNewtonIterations`. [warp_contract_test.dart](../test/geometry/warp_contract_test.dart) compares the shader with
the Dart chain.

## Lengths

A length changes with position once a lens or perspective correction is active. `similarityAt(p)` reduces the Jacobian
at `p` to one scale and one rotation (or mirrored rotation):

```text
scale = √|det J|
```

The brush cursor, the radius of a new stroke, and radial gradients all use this local scale. `jacobian` returns the full
matrix.

## Units of stored values

| Value | Stored as |
|---|---|
| Stroke points, gradient end points, radial center, sampled points, clone offset | C pixels |
| Stroke radius, radial radii | C pixels |
| Crop box | fraction of the oriented size |
| Perspective corners, optical center | fraction of `W` and `H` |
| Lens polynomial radius | fraction of half the diagonal |
| Sharpening and denoising radii | full-size pixels, scaled to the rendered level |

A stroke may contain points outside the photo. They still matter: the part of the brush tip that reaches into the
picture paints normally.

## Files recorded on a different grid

A decoder update can change how many border pixels a RAW file yields, and a photo can be replaced by a resized copy.
Stored pixel coordinates then point to the wrong place.

The edit file records the grid it was made on. After decoding, `SourceInfo.sameGrid` compares it with the real one. When
they differ:

1. The document opens read-only. `DocumentState.readOnly` blocks edits, and nothing is written.
1. The preview shows the edit converted to the new grid by `EditDocument.retarget`.
1. A banner offers to convert the edit permanently. `remapToSource` backs up the old file first, then writes the
   converted one.

`retarget` scales coordinates by `(W'/W, H'/H)` and radii by the geometric mean of the two ratios. Normalized values
stay as they are. The same function carries local adjustments over when settings are synced to a photo of another size.
If the aspect ratio differs, round shapes can't stay round, and the result is an approximation.

## Rules

- Take every mapping from `GeometryChain`, `ChainView`, or `ViewTransform`.
  [architecture_test.dart](../test/architecture_test.dart) fails when code outside the geometry folder adds a half pixel
  or rotates image content on a canvas.
- Store positions and lengths in C pixels.
- Don't cache geometry by object identity. `GeometryChain` compares by grid size and parameters.
- When you render a tile, translate the canvas and keep the matrix of the whole layer. A matrix with the tile origin
  multiplied in rounds differently, and the tile wouldn't match the whole picture. See
  [render-pipeline.md](render-pipeline.md).
- To add a geometry parameter, extend `GeometryParams` and one stage. Preview, export, overlays, and mask editing follow
  from the chain.
