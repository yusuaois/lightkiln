# Masks and brushes

A local adjustment changes a part of the photo. Its mask says how strongly, for each pixel. A mask is built from
components: painted strokes, gradients, ranges of luminance or color, and selections made by a model. The document
stores the components, not the finished mask, so each one stays editable.

This page covers the data, how the components are evaluated and combined, and how brush strokes become pixels.
[color.md](color.md#local-adjustments) lists the effects that a mask can apply. [live-painting.md](live-painting.md)
describes what happens while you paint.

## Local adjustments

`LocalAdjustment` ([local_adjustment.dart](../lib/core/document/local_adjustment.dart)) holds:

- `components`: the mask components, in order.
- `effect`: `ParamsEffect` (a set of slider values), or `HistoryRestoreEffect` (bring back an earlier state of the photo
  from a snapshot).
- `amount` and `invert`, applied to the combined mask.
- `enabled`, a name, and `presetId`.

Dodge, burn, and sponge are presets of this structure, defined in
[brush_presets.dart](../lib/core/registry/brush_presets.dart). Dodge and burn combine a brush with a luminance range and
change the exposure. The sponge is a brush that changes the saturation. The renderer doesn't know about presets.

## Mask components

The classes are in [mask_component.dart](../lib/core/document/mask_component.dart). Each component has an operation, an
opacity, and an on/off switch.

| Component | Data | Evaluated on |
|---|---|---|
| `BrushComponent` | strokes, optional Auto Mask settings | canonical pixels, then warped to the output |
| `RasterComponent` | an 8-bit bitmap and its frame | canonical pixels, then warped to the output |
| `LinearGradientComponent` | start and end point | output pixels |
| `RadialGradientComponent` | center, radii, rotation, feather | output pixels |
| `LuminanceRangeComponent` | a curve | the picture after the global adjustments |
| `ColorRangeComponent` | up to `kColorRangeMaxSamples` colors, a range, a metric | the picture after the global adjustments |
| `UnknownComponent` | the original JSON | ignored, and written back unchanged |

### Gradients

All handles are stored in canonical space. For rendering, `GeometryChain` maps them to the output:

```text
linear:   t = dot(p − s, e − s) / |e − s|²                coverage = smoothstep(0, 1, t)
radial:   d = (x / rx)² + (y / ry)²                        coverage = 1 − smoothstep(1 − feather, 1, d)
```

`p` is the pixel, `s` and `e` are the ends of the gradient, and `(x, y)` is the position relative to the center, turned
by the rotation of the ellipse. The gradient itself isn't bent by lens correction or perspective: a straight edge stays
straight in the picture that you see. For a radial gradient, the radii and the angle follow the local scale and rotation
at its center (`similarityAt`).

### Luminance range

The luminance is the BT.709 weighted sum of the encoded RGB values after the global adjustments:

```text
coverage = smoothstep(lo − feather, lo, lum) · (1 − smoothstep(hi, hi + feather, lum))
```

The presets for shadows, midtones, and highlights are three fixed settings of the same curve. An upper end of 1 means
that there is no upper limit. `MaskFoldItem.range` turns the settings into the numbers for the shader.

### Color range

A color range selects pixels that are close to any of the sampled colors.
[color_distance.dart](../lib/core/color/color_distance.dart) defines the distance. With the metric `ycc`, it separates
luma `Y` from two color differences `U` and `V`:

```text
g  = 1 + λ · (Y_pixel / Y_sample − 1)
d² = w · (Y_pixel − Y_sample)² + (U_pixel − g · U_sample)² + (V_pixel − g · V_sample)²
```

- `w` is below 1, so brightness counts less than color.
- `g` scales the sampled color with the brightness of the pixel. The shaded side of a red wall is still red, with
  smaller color differences.
- The coverage is 1 up to a threshold and falls to 0 with a smoothstep. The slider sets the threshold
  (`colorRangeBand`).

The edit file stores the name of the metric. A metric that has been released never changes its weights or its
thresholds, because the look of existing edits depends on them. To improve the formula, add a new name.

Both ranges read the picture after the global adjustments. A later change of the exposure therefore moves the selection.
Near-gray and dark areas have little color to compare, so a color range also catches similar neutral tones there.

### Subject and smart selection

Both tools produce a `RasterComponent`. They work on a guide: the canonical picture after retouching, before the global
adjustments, rendered at a limited size ([canonical_guide.dart](../lib/services/local/canonical_guide.dart)). The bitmap
uses the frame of the guide, so it needs no conversion.

- **Subject selection** runs a segmentation model on points that you tap. See [models.md](models.md).
- **Smart selection** ([smart_region_service.dart](../lib/services/local/smart_region_service.dart)) grows a region from
  the tapped pixel. A neighbor joins when its color is close to the first pixel and it doesn't lie on a strong edge. A
  guided filter then fits the border to the edges in the picture.

The component records the tool, the points, and the size of the guide (`RasterProvenance`). Rendering uses only the
bitmap. If the bitmap can't be read, the component has no effect, the panel says that its data is missing, and the entry
stays in the file. An export continues, and a message names the photo afterwards.

## Combining components

The mask `c` starts at 0. Each component changes it with its own value `x` and opacity `o`:

```text
add:        c ← c + (1 − c) · o·x
subtract:   c ← c · (1 − o·x)
intersect:  c ← c · (1 − o + o·x)
```

At the end, `invert` replaces `c` with `1 − c`, and the result is multiplied by `amount`. The effect is blended in by
`c`.

There is no intermediate mask image. `foldMask` runs inside `local_apply.frag`, in the pass that applies the effect,
with floating-point values. Moving a gradient or changing the amount therefore costs one pass per tile. One pass can
fold `kMaskFoldComponents` components, of which `kMaskFoldTextures` can be strokes or bitmaps. A larger mask is folded
in groups by `mask_compose.frag` first. That shader also draws the *mask hint*, the red tint that **Show Mask Overlay**
turns on.

[mask_fold.dart](../lib/render/graph/v2/mask_fold.dart) prepares the uniforms and mirrors the shader in Dart. The mirror
answers one question that saves much work: is the mask zero everywhere on this rectangle? Then the adjustment is skipped
there. The answer must be conservative, because a skipped tile has to equal the full computation.

## Strokes

A `Stroke` ([stroke.dart](../lib/core/document/stroke.dart)) is a polyline of the points that the pointer produced, in
canonical pixels:

| Field | Meaning |
|---|---|
| `mode` | paint or erase |
| `radius` | radius of the tip in canonical pixels |
| `hardness` | 0 to 1: where the soft edge begins |
| `flow` | how much one reference length of the path deposits |
| `opacity` | the limit for the whole stroke |
| `pressure` | a `PressureMapping`: how pen pressure changes the size and the flow |
| `points` | position, pressure, and time since the previous point |

Local adjustments and retouch tools use the same class and the same rasterizer. The settings are stored with each
stroke, so changing the brush later doesn't affect strokes that already exist.

### Tip and coverage

The tip has one falloff curve, a function of the distance `d` from the path: 1 up to an inner radius, then a smoothstep
down to 0 at the outer radius. The hardness sets the inner radius. For one stroke, the coverage of a pixel is

```text
c    = opacity · min(fMax, 1 − (1 − flow)^F)
fMax = tip value at the distance to the nearest part of the path
F    = ∫ tip(distance) ds / L,   L = 0.25 · diameter
```

- `F` is the amount of tip that passed over the pixel, measured in reference lengths. The integral along each segment is
  computed directly, not by stamping copies of the tip. The result doesn't depend on how close together the points are.
- `flow` controls how fast the coverage builds up when you paint over the same place within one stroke. The tip curve is
  the upper limit, so the soft edge keeps its shape.
- `opacity` caps the stroke as a whole. A second stroke adds to the first one.

Strokes are composited in document order: a paint stroke with source-over, an erase stroke with destination-out.

### Thin strokes

A tip that is narrower than one pixel of the layer can't be drawn at its real width. Its shape is drawn at the smallest
width that antialiasing allows, and its value is scaled down so that the total area stays the same. A thin stroke
therefore fades evenly at coarse levels, instead of breaking into dots.

### Pressure

Each point has a pressure `p`. The mapping of the stroke applies a curve `c = p` or `c = p^γ`:

```text
radius(p) = radius · mix(minSize, 1, c)
flow(p)   = flow   · mix(minFlow, 1, c)
```

Only a pen produces a mapping. Strokes from a finger or a mouse have constant pressure. The radius never exceeds
`radius`, so every bounding box that is computed from it is safe.

### Smoothing

`StrokeSmoother` ([stroke_smoother.dart](../lib/input/stroke_smoother.dart)) filters the points while you paint. Each
output point depends only on this event and earlier ones, so a point never moves after it was drawn. The filter has a
time constant and a maximum distance between the pointer and the tip, both measured on screen. At strength 0 there is no
filter, and the points are stored as they arrived. When the pointer goes up, the stroke is extended to the last
position. The document stores the smoothed points.

## Rasterizing

[stroke_rasterizer.dart](../lib/render/raster/stroke_rasterizer.dart) and `raster/dab_coverage.frag` turn strokes into
an alpha texture.

- The path is cut into chunks of `kStrokeChunkPoints` points. One draw evaluates up to `kStrokeChunksPerDraw` chunks,
  and the shader combines them. The combined value is rounded to 8 bits after each chunk, so the grouping into draws
  doesn't affect the result.
- A longer stroke is divided by area: the bounding box is split into regions, and each region gets only the chunks that
  touch it. Regions that can't be divided further, for example where you scribble in one place, are drawn in several
  steps that hand the intermediate state on.
- [stroke_fold.dart](../lib/render/raster/stroke_fold.dart) decides which chunks are already combined into a stored
  state. During a live stroke, only new chunks are evaluated.
- Points closer than a fraction of a pixel of the layer are merged. The ends of the stroke are always kept.
- The renderer requests coverage for a region. Strokes whose bounds don't touch it are skipped. They would add exactly
  zero.

The coverage is computed at the canonical level of the render, and then warped to the output like the photo.

## Auto Mask

With Auto Mask on, a stroke covers only pixels whose color is similar to the color under the center of the tip.
`BrushComponent.refine` turns it on and holds the tolerance, so it applies to the whole component.

The color check, called the *gate*, is part of the stroke shader (`dab_coverage_gated.frag`). For each segment of the
path:

```text
t    = distance(pixel color, reference color) / tolerance
gate = 1 − smoothstep(0, 1, t)
```

The gate multiplies the contribution of the segment, both to `fMax` and to `F`.

- The pixel color comes from the canonical picture after retouching. Global adjustments don't move the edge of the mask,
  and neither does the output level choose another reference.
- The reference color of a point is read from a reduced level of that picture (`autoMaskRefLevel`), so noise in a single
  pixel has little influence. A segment uses the average of its two ends
  ([stroke_gate.dart](../lib/render/raster/stroke_gate.dart)).
- The reference follows the path. When the center of the brush crosses an edge, the stroke accepts the colors on the
  other side. Keep the center on the area that you want to cover.
- The gate compares colors, not shapes. It doesn't find the edge between two areas with the same color.
- For wide-range photos, the colors are converted to 8 bits first.

## Brush size and cursor

The panel size is relative to the picture width on screen. When a stroke starts, it is divided by the zoom and converted
to canonical pixels with the local scale at the first point. After that the radius is fixed. A brush therefore feels the
same at every zoom, and a stroke that you painted while zoomed in is smaller on the photo.

The cursor (`BrushTip` in [brush_cursor.dart](../lib/widgets/preview/brush_cursor.dart)) draws the circle in canonical
space and maps it to the screen point by point. Under perspective correction it is an ellipse, the same shape that the
stroke will get.

Panels, shortcuts, and the cursor all ask `activeBrushProvider` for the brush in hand. Go through it when you add a
control that changes or shows the brush.

## Rules

- Don't store a mask that can be computed. Store the inputs, except for model results, which can differ between versions
  of the model.
- Keep the fold and the color distance the same in Dart and in all shaders that contain them. The architecture test
  compares the shader blocks.
- Don't assume that a raster or range component is zero somewhere. Only strokes and gradients have bounds that can be
  checked.
- Pad stroke bounds by the radius plus the antialiasing width (`kStrokeAaPx`). Thin strokes reach that far.
- Keep the default values out of the file. An optional field that isn't set must not change how existing edits are
  encoded.
