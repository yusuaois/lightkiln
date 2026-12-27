# Retouching

Retouching replaces pixels of the photo: a dust spot, a power line, a stain. The tools are clone, heal, spot heal, and
the history brush. This page also covers dodge, burn, sponge, and history restore, which feel like retouch tools but are
local adjustments.

All of them store strokes, never pixels. [masks-and-brushes.md](masks-and-brushes.md#strokes) explains strokes and their
coverage.

## Where retouching happens

`RetouchStack` ([retouch.dart](../lib/core/document/retouch.dart)) is a list of `RetouchLayer` objects. A layer holds
strokes of any tool, in order, and has an opacity and an on/off switch.

Retouch strokes are drawn in canonical space, after noise reduction, and before the geometry and all color adjustments.
This has three consequences:

- A copied patch gets the same grading as its surroundings. You can retouch first and grade later, or the other way
  round.
- The offset between source and target is a fixed vector on the photo. Rotating or cropping doesn't change it.
- The tools copy what the camera recorded plus earlier retouching. They never copy a global or local adjustment.

A stroke reads the result of the strokes before it, so you can clone from an area that you have already cleaned.

## A tool has two halves

- The data half is in [retouch_tools.dart](../lib/core/registry/retouch_tools.dart): the id that is stored in the file,
  its version, and the encoding of the tool data. It has no dependency on rendering.
- The render half is a `RetouchToolRuntime` ([retouch_runtime.dart](../lib/retouch/retouch_runtime.dart)). It answers
  three questions: which area does a stroke read (`readFootprint`, `readPixels`), can it be rendered (`canRender`), and
  how is it painted (`paint`).

The executor supplies the coverage, the input picture, and the canvas. A tool doesn't deal with tiles, levels, or the
cache.

| Tool | Reads | Tool data |
|---|---|---|
| `clone` | the picture below, shifted by an offset | `OffsetToolData` |
| `heal` | the picture below, shifted by an offset, and a ring around the stroke | `OffsetToolData` |
| `spotHeal` | the same as `heal` | `SpotHealData`: the offset, or that it is pending |
| `history` | a snapshot, at the same position | `HistoryToolData`: the id of the snapshot |

In the formulas below, `T(p)` is the picture before the stroke, `o` is the offset, `cov` is the coverage of the stroke,
and the opacity of the stroke is part of `cov`.

## Clone

```text
out(p) = mix(T(p), T(p + o), cov(p))
```

The offset can have a fraction, so the shader interpolates between four texels. Where the source lies outside the photo,
the pixel stays as it is.

The offset is measured when you put down the first stroke after choosing a source point. Later strokes keep it, so the
source moves along with the brush. Choosing a new source point starts over.

## Heal

Cloning also copies the brightness and tint of the source, which shows as a patch. Healing keeps only the texture of the
source and takes the color from the surroundings of the target:

```text
S(p)   = T(p + o)
D(p)   = S(p) − M_S(p)
out(p) = mix(T(p), M_T(p) + D'(p), cov(p))
```

- `M_T` is a smooth interpolation of the colors in a ring around the stroke into its interior. It is called the
  *membrane*: imagine a rubber sheet that is fixed to the ring.
- `M_S` is the same interpolation for the ring around the source.
- `D` is the texture: how the source differs from its own smooth surroundings. At the ring, `M_T` equals `T` and `D` is
  zero, so there is no seam.
- `D'` limits the chroma of `D` to `kHealChromaLimit`. Luma passes unchanged. Fine colored texture stays below the
  limit. A large object of another color in the source leaves only its light and shade, not a tint.

Where the source lies outside the photo, `D` is zero and the membrane alone fills the spot.

### Computing the membrane

Solving the interpolation exactly takes many iterations. The renderer approximates it with an image pyramid, in a few
passes of `retouch/heal.frag`:

1. Draw the ring: known pixels have weight 1, the interior has weight 0.
1. Push: reduce by 2×2 averages down to one pixel. The average is weighted. After each step, the weight is raised to
   `min(1, 4a)`, so a block counts as known when one of its pixels is known. Without this step, the interior of a long
   stroke would get the average color of a large area.
1. Pull: enlarge the coarser level and let the known pixels of the finer level cover it, up to full size.

The renderer solves two membranes, one for the target and one for the source, instead of one for their difference. The
difference has negative values, which an 8-bit texture can't hold.

A membrane depends on the whole outline of the stroke. A healing stroke is therefore never divided into pieces, and
while you paint, each update computes the whole stroke again. See [live-painting.md](live-painting.md#strokes-that-lag).

## Spot heal

Spot heal is a healing stroke that finds its own source. A new stroke is stored as *pending*. It isn't rendered yet, and
the screen shows its trace. After pointer up, the search runs and writes the offset into the stroke.

### Finding the source

[spot_heal_search.dart](../lib/retouch/spot_heal_search.dart) tries offsets and scores each one on luma detail, which is
the luma minus its local average:

- **Ring match**: the mean squared difference between the ring around the target and the ring around the candidate. A
  small value means that lines and texture continue across the border.
- **Interior energy**: a penalty when the inside of the candidate has more texture than the ring of the target. It
  avoids filling a plain sky with leaves.
- **Distance**: nearer candidates win when the rest is equal.

Colors don't take part, because the membrane matches them. A candidate is rejected when it leaves the photo, or when its
stroke or the inner part of its ring overlaps the target.

The search scans a disk around the stroke in steps of a fraction of the radius, keeps the best few, and refines them
pixel by pixel. It works on a reduced picture for large strokes. Several isolates share the scan. The result is the same
for any number of them, because rows are merged in scan order.

### When the search runs

Rendering never searches. `SpotHealResolver` ([spot_heal_resolver.dart](../lib/state/document/spot_heal_resolver.dart))
looks after all pending strokes of the current document, one at a time, in document order. It doesn't matter whether a
stroke is new, was loaded from a file, or came back with redo.

- The result goes into the current document and into every history entry and snapshot that contains the stroke. Undo
  therefore never brings back a stroke without a source.
- The same stroke has one source everywhere, also inside snapshots.
- If there is no suitable source, the stroke is removed from the document and the history, and a message appears.
- An export resolves pending strokes itself before it renders.

## History brush

The history brush paints an earlier state of the photo back in. Its source is a snapshot
([snapshot.dart](../lib/core/document/snapshot.dart)): a full copy of the develop settings, the retouch layers, and the
local adjustments of a history entry.

This tool uses the retouched picture of the snapshot, so it undoes retouching in the painted area and nothing else. The
snapshot has no geometry. The current one always applies.

The snapshot enters the document in the same edit as the first stroke that uses it. If it refers to other snapshots,
they come along. A snapshot refers only to older ones, so there can't be a cycle.

## History restore

History restore is a local adjustment with the effect `HistoryRestoreEffect`. It blends in the *finished* picture of a
snapshot, with its colors and local adjustments:

```text
out(p) = mix(current(p), snapshot(p), mask(p))
```

The mask can use every kind of component. The picture of the snapshot is rendered with the current geometry, up to the
point before sharpening. It is computed inside the render that needs it, only where the mask isn't zero.

## Dodge, burn, and sponge

These tools paint local adjustments, defined as presets in
[brush_presets.dart](../lib/core/registry/brush_presets.dart):

- **Dodge** and **burn**: a brush, intersected with a luminance range for shadows, midtones, or highlights, and a
  positive or negative exposure.
- **Sponge**: a brush with a change in saturation.

They run after the global adjustments, so the luminance range means what you see. You can open the result in the local
adjustments panel and change its components like any other.

## Order and patches

Strokes apply in document order. Two strokes can be drawn in one pass only if the second one doesn't read an area that
the first one writes. `segmentRetouchStrokes` ([doc_graph.dart](../lib/render/graph/v2/doc_graph.dart)) divides each
layer into such *segments*. All strokes of a segment read the picture as it was before the segment. The result is the
same as drawing one stroke after another.

For tiles, `RetouchPlan` ([retouch_plan.dart](../lib/retouch/retouch_plan.dart)) works out one patch per stroke, or
several for a stroke whose rectangle has more than `kRetouchPatchMaxPixels` pixels. For each patch, the plan lists the
earlier patches that it draws over and those that it reads. The cache key of a patch contains the keys of both. A change
to one stroke therefore recomputes that stroke and those that depend on it, and no others.

When a layer has an opacity below 1, the layer is blended with the picture before it, inside the rectangles of its
strokes.

## Add a retouch tool

1. Define the data half in `retouch_tools.dart`: an id that never changes, a version, and a value class for the tool
   data with `encodeData` and `decodeData`. A file with an unknown tool keeps the stroke as `UnknownRetouchStroke`.
1. Write the shader. Read the input through `RetouchPaintContext.bindInput`, so that it works on a part of the layer.
   [shaders.md](shaders.md#add-a-shader) explains how to register it.
1. Implement `RetouchToolRuntime` and add it to `retouchRuntimes`. Make `readPixels` return every pixel that the shader
   can touch, including one more for interpolation. If the area is too small, tiles show seams.
1. Add the tool to the panel in [retouch_section.dart](../lib/retouch/retouch_section.dart), and its default name.
1. Extend `document_samples.dart` in `test/helpers`, so that the key test and the random tests use the tool.

## Limits

- Heal copies texture from one place. A target that crosses an edge in the background needs a source with the same edge
  in the same direction.
- Spot heal searches near the stroke. When the area repeats nothing similar, choose the source with the healing brush.
- The tools work on the full-size photo. A stroke with a radius of a few pixels shows its real effect only at a zoom
  that displays those pixels.
