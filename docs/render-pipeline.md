# Render pipeline

Every picture that the app shows or saves comes from one renderer. It takes an `EditDocument`, builds a graph of nodes
from it, and runs that graph on the GPU. The preview, the thumbnails, the histogram, the color picker, the mask hint,
the input for the AI features, and the export differ only in where they stop in the graph and at which size they run.

This page describes the graph, the levels, rendering in parts, and the guarantees. [color.md](color.md),
[masks-and-brushes.md](masks-and-brushes.md), and [retouching.md](retouching.md) describe what the nodes compute.

## Request and result

[doc_executor.dart](../lib/render/graph/v2/doc_executor.dart) contains the renderer, `DocRenderExecutor`. A
`DocRenderRequest` holds the document, the source picture (`CanonicalSource`), the purpose, the level, and a
cancellation callback. A `DocRenderResult` holds the image, the rectangle of its space that it covers, and a
`DocManifest`. The manifest lists the nodes that ran, so a test can compare two renders without comparing pixels.

`DocPurpose` names the reason for a render. The table in [doc_purposes.dart](../lib/render/graph/v2/doc_purposes.dart)
maps each purpose to a tap, a level rule, a space, and the document to render. The crop editor renders the document
without its crop. The before/after comparison renders a document without edits. No node reads the purpose, so a caller
can't ask for "the same picture without sharpening".

The executor has three entry points:

| Method | Draws | Used by |
|---|---|---|
| `render` | the whole layer | thumbnails, histogram, color picker, guides, the coarse layer of the preview |
| `renderTiles` | chosen tiles of the layer | the zoomed preview, the mask hint |
| `renderRegions` | batches of rectangles | export |

Only purposes whose `DocPurposeSpec.tiles` is true can use the last two.

## Nodes

`DocGraphBuilder` in [doc_graph.dart](../lib/render/graph/v2/doc_graph.dart) turns a document into a list of nodes. It
looks at nothing but the document.

```mermaid
flowchart TD
  subgraph C["Canonical space C"]
    source[Source] --> denoise[Denoise] --> retouch["Retouch segments"]
    raster["Brush coverage"]
  end
  subgraph O["Output space O"]
    warp["Geometry warp"] --> develop[Develop] --> locals["Local adjustments, in order"] --> sharpen[Sharpen]
    cwarp["Coverage warp"] --> mask["Mask fold"]
    analytic["Gradients"] --> mask
    range["Luminance and color ranges"] --> mask
    mask --> locals
  end
  retouch --> warp
  raster --> cwarp
  develop -.-> range
```

1. **Source**: the decoded photo at the level that the render needs.
1. **Denoise** (`DocDenoiseNode`): present when noise reduction is on.
1. **Retouch** (`RetouchSegmentNode`): clone, heal, spot heal, and history brush strokes. A segment is a run of strokes
   that can be drawn in one pass, because none of them reads what another one in the run writes.
1. **Geometry warp** (`GeometryWarpNode`): lens correction, perspective, rotation, flip, and crop, in a single
   resampling step. It also applies the vignetting and chromatic aberration correction of the lens.
1. **Develop** (`DocDevelopNode`): the global color adjustments, including grain.
1. **Local adjustments** (`LocalApplyNode`, `HistoryApplyNode`): one after another, in document order. Each one blends
   its effect in through its mask.
1. **Sharpen** (`DocSharpenNode`): present when sharpening is on, and always last.

The order is fixed in the builder. Three choices are worth knowing:

- Denoising and retouching run in canonical space, before the warp. They don't change when you crop or rotate, and a
  cloned patch gets the same grading as the pixels around it.
- The picture is resampled once. A document without geometry isn't resampled at all: the warp reads each texel exactly.
- Sharpening runs after the local adjustments, on the final pixels, so it never amplifies contrast that a later step
  would change.

A node that wouldn't change anything is left out. `DocGraphBuilder.localApplies` decides this for local adjustments:
enabled, amount above zero, and an effect that isn't neutral. The same function tells the interface when to show the
mask instead of a result that looks like nothing happened.

### Taps

A tap (`DocTapKind`) ends the graph early. Everything before the tap is the same as in a full render. The result of
`retouched` is in canonical space, and all others are in output space.

| Tap | Result | Example |
|---|---|---|
| `retouched` | canonical picture after retouching | guide for subject selection |
| `developed` | after the global adjustments | sampling a color for a color range |
| `mask` | the mask of one local adjustment | mask hint: the red tint that **Show Mask Overlay** turns on |
| `localsApplied` | before sharpening | the picture that a history restore brings back |
| `full` | everything | preview, export |

## Levels

The size of a render is given as a level of detail (LOD) `k`: one pixel of the result covers `2^k` pixels of the
full-size output, so the layer has `⌈width / 2^k⌉ × ⌈height / 2^k⌉` pixels.

### Source pyramid

The canonical side has levels too. Level `m + 1` is level `m` reduced by averaging 2×2 pixels
([source_pyramid.dart](../lib/render/source_pyramid.dart), `core/pyramid_down.frag`):

- Pixel `(i, j)` averages exactly the texels `[2i, 2i+2) × [2j, 2j+2)`. At an odd edge it averages the texels that
  exist. A level therefore has the same pixels whether it is built as a whole or block by block.
- The average uses the encoded values, not linear light. The display scales pictures the same way, so detail with high
  contrast keeps its brightness when the zoom crosses from one level to the next.
- One pixel of level `m` is exactly `2^m` source pixels wide. `DocRenderExecutor.levelFrame` returns that frame. Where
  the size isn't a multiple of `2^m`, the frame is slightly larger than the photo.

The full-size pixels of a RAW photo live in native memory (`SourcePixels`), not in a texture. The app keeps one reduced
level as a texture, and uploads only the blocks that a finer render reads. A photo can therefore be larger than the
largest texture of the GPU.

### Which level the warp reads

`GeometryChain.warpSourceLodFor(k)` returns the canonical level for output level `k`. A document that only crops, flips,
or turns by quarter turns reads level `k`. Anything that resamples reads one level finer and averages several samples
per output pixel, because interpolating an already reduced picture would lose sharpness.
[coordinates.md](coordinates.md) defines the mapping.

### Sizes that follow the level

Radii in the document are in full-size pixels. Nodes scale them by the level, so a stroke, a heal, or the sharpening
radius covers the same part of the photo at every level. Two nodes need more than a smaller radius:

- **Denoise** on a coarse level runs at full size and reduces the result, so that the zoomed-out preview shows what the
  export contains. A render marked `transient` (while you drag a slider) denoises the coarse level itself with adapted
  parameters, which is faster. `transient` therefore changes pixels, and is part of the request and of the cache key.
- **Grain** at a coarse level is the average of the full-size noise under each pixel.

## Parts of a picture

### Tiles

[tile_id.dart](../lib/render/tiles/tile_id.dart) divides a layer into a grid with cells of `kTileEdge` pixels, anchored
at the origin of the space. A layer whose sides are both at most `kSingleTileMaxEdge` is a single tile. The preview
requests the tiles that you can see. Export uses larger rectangles (`TileLayer.blocks`, `kExportBlockEdge`) because each
rectangle has a fixed cost.

### How much a rectangle reads

For each output rectangle, the executor works out what every earlier node must provide:

- **Sharpen** reads its rectangle plus a halo of `sharpenHalo` pixels. The nodes before it draw the enlarged rectangle,
  and sharpening writes only the tile.
- **Develop** and the **local adjustments** read the same pixel that they write.
- **Geometry warp** reads the region that `warpInputRect` returns. It maps the rectangle back through the geometry with
  the same formulas as the shader, and adds the sampling footprint, the color shift of the chromatic aberration
  correction, and a margin for rounding. When no safe region exists, it returns null and the warp reads the whole layer.
- **Retouch** composites only the strokes that touch the region. A stroke can read from elsewhere, so `RetouchPlan`
  follows each source area back through the earlier strokes.
- **Denoise** reads its region plus `DenoisePlan.halo`.
- **Brush coverage** is rasterized on the region that the tiles of one call need together, with only the strokes that
  touch it.

A rule makes this exact: a shader computes positions and texel indices from the pixel coordinates of the *layer*. The
rectangle of the bound texture is used only to look up a texel. A tile then does the same arithmetic as the whole layer.
[shaders.md](shaders.md) has the details.

### Whole layer or patches

`render` runs one pass per retouch segment over the whole canonical layer. The other two entry points keep the
unretouched layer, called the *base*, and draw *patches* on top: one per stroke, or several for a stroke that covers a
large area. A patch contains what was there before plus its stroke. Patches are cached one by one, so adding a stroke
doesn't recompute the others. Both ways give the same pixels.

### Export

[exporter.dart](../lib/render/export/exporter.dart) renders the output layer block by block, reads each block back, and
copies it into `ExportPixels`, a buffer outside the Dart heap. Super-resolution, the watermark, and the encoder work on
that buffer. The complete picture is never a texture, so its size isn't limited by the GPU. The exporter writes the file
after the encoder has finished. If any block fails, there is no file.

## 8-bit intermediates and dithering

Intermediate results are 8-bit RGBA textures. That is the format that Flutter gives a rasterized picture on every
platform. Rounding after each step would turn smooth skies into visible bands, so the shaders add a small offset before
they round:

```text
quantize8(v) = floor(v · 255 + 0.5 + d) / 255,   −½ < d < ½
```

`d` depends on the pixel index in the layer and on a number for the node (`DitherSalt` in
[dither.dart](../lib/render/dither.dart)). All three channels use the same `d`, so gray stays gray. A value that is
already on an 8-bit step doesn't change. Two renders of the same document therefore dither the same way, whichever tiles
they draw.

- The source levels, denoising, and the warp always dither.
- In the chain from develop to the last local adjustment, every step except the last one dithers. The last step rounds,
  so the final picture gets no added noise.
- A local adjustment uses `quantize8Near`: a channel that it changes by only a small fraction of a level keeps its
  value.
- Masks, brush coverage, sharpening, and retouching don't dither.

Values that need more than 8 bits, such as the blurred luma for sharpening, are packed into several channels.

## Wide-range photos

A linear DNG can contain detail brighter than white. A standard 8-bit texture can't hold it, so such a photo uses *wide*
textures with two texels per pixel, side by side. `isWide` in
[intermediate_format.dart](../lib/render/graph/intermediate_format.dart) tells the two apart by comparing the width of
the texture with the width of the rectangle that it covers.

- Every pass that handles colors, up to the last local adjustment, has a variant for wide pictures compiled from the
  same source ([shaders.md](shaders.md)).
- `narrowImage` converts to 8 bits before sharpening. Values above white become white. Anything that you want to keep
  must be brought below white by the adjustments before that point.
- The tone curve continues above white for these photos, up to `ToneCurve.wideTop`.
- The pixels decide whether a photo is wide, not the information stored in the edit file.

A standard photo runs none of these variants.

## Guarantees

The rest of the app relies on four properties. Each one has tests that compare bytes. The tests build their own
pictures, run in the host suite, and also run on real devices, because GPUs differ ([testing.md](testing.md)).

**A tile equals the same pixels of the whole picture**, whatever the tile size and the grouping into calls. Tests:
[tile_seam_test.dart](../test/render/v2/tile_seam_test.dart),
[retouch_region_test.dart](../test/render/v2/retouch_region_test.dart),
[source_tiling_test.dart](../test/render/v2/source_tiling_test.dart), and
[export_blocks_test.dart](../test/render/export/export_blocks_test.dart).

**A render with a cache equals a render without one.** Two results with the same key have the same pixels. Tests:
[render_cache_random_test.dart](../test/render/v2/render_cache_random_test.dart) applies random edits and compares every
step with a cold render. [tile_key_test.dart](../test/render/v2/tile_key_test.dart) changes every field of a document
and checks its effect on the keys. [tile_invalidation_test.dart](../test/render/v2/tile_invalidation_test.dart) checks
that only the affected work runs again.

**Export and preview agree at the same level.** They run the same nodes with the same parameters.
[consistency_test.dart](../test/render/v2/consistency_test.dart) compares their manifests and their pixels. It also
compares coarser previews with a reduced export, within a tolerance: a coarse level averages before the color math, so
it can't match exactly. A RAW preview can use a faster demosaic than the export ([raw-and-hdr.md](raw-and-hdr.md)),
which changes fine detail but not the pipeline.

**The last frame while painting equals the picture after pointer up.** The live session draws real results, and the
cache takes them over when the stroke ends. Tests: [live_session_test.dart](../test/render/v2/live_session_test.dart),
[live_mask_session_test.dart](../test/render/v2/live_mask_session_test.dart), and
[schedule_random_test.dart](../test/render/v2/schedule_random_test.dart). [live-painting.md](live-painting.md) lists the
cases in which a stroke outline is shown instead.

## Rules

- Render through `DocRenderExecutor`. Don't add a second path for a special case. Add a purpose or a tap.
- Derive everything from the document. If a render needs a switch, the switch belongs in the document or in the request,
  where it reaches the cache key.
- Don't skip a pass when something is missing. A shader or a LUT that can't be loaded must fail the export, because a
  picture with a missing effect looks finished.
- Compute sizes from full-size pixels and the level. A constant in "preview pixels" changes its meaning with the window
  size.
- Don't dither a value that a later pass uses as data.
- Dispose of every image that you create, also when an exception is thrown. Images hold GPU memory that the garbage
  collector doesn't see.
