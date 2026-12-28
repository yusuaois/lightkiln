# RAW files and HDR

This page covers how photos are decoded and two ways to combine several exposures: merging RAW files into one DNG that
you can edit, and fusing ordinary photos into a finished picture.

## The native library

`native/raw_bridge/` builds `lightkiln_raw`, a C library with a small interface
([lightkiln_raw.h](../native/raw_bridge/include/lightkiln_raw.h)). It contains:

- LibRaw, which reads and demosaics RAW files.
- libjxl (decoder only), for DNG files with JPEG XL compression.
- libdeflate, for writing and reading compressed DNG tiles.
- The code of this project for wide-range DNG files and for merging.

Dart calls it through `dart:ffi` ([raw_bridge.dart](../lib/native/raw_bridge.dart)). Each call runs in a background
isolate. Memory from the library must be released by the library: use `lightkiln_free_pixels` for pixels and
`lightkiln_free_result` for the rest.

When you change a struct in the header, change the matching class in
[raw_bridge_bindings.dart](../lib/native/raw_bridge_bindings.dart) in the same commit. New fields go at the end. For the
merge structs, `lightkiln_merge_sizeof` lets a test compare the sizes.

## Decoding a RAW file

`lightkiln_decode_rgba8` returns the full-size picture as 8-bit sRGB:

1. LibRaw unpacks the file, applies the white balance of the camera, and demosaics.
1. LibRaw converts to linear sRGB with 16 bits, turned to the orientation of the camera. There is no automatic
   brightening.
1. The library converts to 8 bits with a lookup table that Dart passes in, in the same memory.

The result stays in native memory, wrapped in `SourcePixels` ([source_pixels.dart](../lib/render/source_pixels.dart)),
which counts its users. The renderer uploads the parts that it needs
([render-pipeline.md](render-pipeline.md#source-pyramid)).

### Two passes

The app shows a photo quickly first and improves it afterwards:

1. The file is decoded with the PPG demosaic method. It is fast, and the result has the final size. The screen shows a
   reduced level of it.
1. On desktop, a second decode with AHD, which has fewer artifacts at fine detail, runs in the background. When the
   scheduler is idle, `ImageNotifier` replaces the pixels (`upgradeRawToAhd`). Coordinates stay valid, because both
   methods produce the same grid.

On phones and tablets, the preview keeps the PPG result, because a second decode needs much memory. Export uses AHD on
every platform.

### Limits and cancellation

A full-size decode needs several times the memory of its result. All full-size decodes go through
`RawFullDecoder.decode` ([raw_full_decode.dart](../lib/services/image/raw_full_decode.dart)). On phones and
tablets, `RawDecodeSlot` allows one at a time in the whole app, including exports.

A decode can be cancelled with a `RawDecodeCancel` token. LibRaw checks it between rows and between stages, so opening
another photo doesn't wait for the previous one.

Going back to a photo that you opened recently shows its reduced picture from `DecodedImageCache`. The full-size pixels
are decoded again when the app is idle, or at once when a render needs them.

### Files that can't be decoded

A file can have a readable thumbnail and metadata, and still use a compression that isn't supported. That is
`RawUnsupportedCompressionException`, and the message names the compression. A damaged file is a different error.

## JPEG XL in DNG files

A DNG can store its picture as JPEG XL tiles. [wide_dng.cpp](../native/raw_bridge/src/wide_dng.cpp) reads the tile
structure, and [jxl_decode.cpp](../native/raw_bridge/src/jxl_decode.cpp) decodes the tiles with libjxl on several
threads. This works for pictures that are already demosaiced: floating-point files take the wide-range path below, and
integer files continue through LibRaw's color conversion. Mosaic data compressed with JPEG XL isn't supported.

## Other photos

[image_loader.dart](../lib/services/image/image_loader.dart) decodes JPEG, PNG, WebP, and TIFF with the codecs of
Flutter. Where the platform has no TIFF decoder, `package:image` takes over and returns the same grid. Photos with an
embedded color profile are converted to sRGB ([color.md](color.md#embedded-color-profiles)). A picture that is larger
than the largest texture is reduced when it is opened.

## Wide-range DNG files

A *wide-range* photo is a linear, floating-point DNG with three channels. It holds values above white, for example the
sky in a merged photo. The library returns it as a *wide* image: two texels per pixel, one with the high bytes and one
with the low bytes. The stored value is

```text
stored = P(L) / P(16)
```

`L` is linear sRGB, where 1 is the white of the first view. `P` is the sRGB encoding function, and its power curve
continues above 1, so that everything up to `L = 16` fits.

Where the photo is clipped, all three channels of the file have the same value, and white balance alone would turn that
area magenta. [wide_image.cpp](../native/raw_bridge/src/wide_image.cpp) makes it white.

`SourceDecoder.wide` marks such a source. The render pipeline has variants of its passes for it
([render-pipeline.md](render-pipeline.md#wide-range-photos)). Because a wide texture has twice the width, large photos
reach the texture limit of the GPU earlier. The preview then uses a coarser whole picture, with tiles on top.

## Merging RAW files into a DNG

You select two to `LIGHTKILN_MERGE_MAX_FRAMES` bracketed RAW files. The result is a wide-range DNG next to the first photo.
It opens like any other RAW file, and all adjustments stay available.

`RawMergeJob` ([raw_merge_job.dart](../lib/services/hdr/raw_merge_job.dart)) runs these steps:

```mermaid
flowchart LR
  probe["Check each file"] --> decode["Decode to linear values, one file at a time"]
  decode --> plan["Measure exposures, choose the reference"]
  plan --> align["Align (Dart)"]
  align --> run["Merge and write"]
  run --> rename["Rename the finished file"]
```

1. **Check.** `lightkiln_merge_probe` reads the headers. The files must have the same camera, size, and sensor layout.
   Sensors with four colors, stacked sensors, and files that are merged already are refused. The job estimates memory
   and disk space, and stops before it starts if there isn't enough. If all exposures are about equal, it asks whether
   to go on.
1. **Decode.** Each file is demosaiced to linear values in the color space of the camera and written to a temporary
   file. Only small copies stay in memory. Before the demosaic, sensor values close to saturation are raised to the
   level of the other colors around them. Otherwise the edges of blown areas would get a tint.
1. **Exposures.** The exposure ratio of two neighboring frames is measured from pixels that are well exposed in both.
   The values in the metadata are rounded, and serve as a fallback. The frame in the middle becomes the *reference*. It
   defines the framing, the white balance, and what counts as standing still.
1. **Align.** Dart estimates a transform for each frame from small gray pictures. See [Alignment](#alignment).
1. **Merge.** For every pixel:

   ```text
   L = Σ qᵢ · vᵢ / Σ qᵢ · tᵢ
   ```

   `vᵢ` is the value of frame `i`, `tᵢ` is its exposure relative to the reference, and `qᵢ` is its validity. The
   validity falls to 0 near the saturation limit and around clipped areas. Longer exposures count more, because they
   have less noise. The shortest frame always counts, so every pixel has a value. If even that frame is clipped, the
   pixel becomes neutral white instead of a tint.

1. **Write.** The file has half-precision values in compressed tiles, the color matrix and white balance of the
   reference, a baseline exposure, and a preview.

### Moving subjects

People and leaves are in a different place in each frame. The merge compares every frame, in blocks, with the frames
between it and the reference. The noise to expect at the ISO of each frame, the error of the exposure ratio, and small
alignment errors are taken into account. Where the difference is larger than the threshold for the chosen strength, that
frame gives way to a frame closer to the reference. If most of the picture seems to have moved, the alignment was
probably wrong. The merge then ignores the comparison and reports that.

### Files while the job runs

The result is written under a temporary name and renamed at the end. A note file in the temporary folder records the
names. If the app is closed in the middle of a merge, `RawMergeJob.clearLeftovers` uses the notes to remove the remains
at the next start. It deletes a file under the final name only if that file is empty.

### Automatic adjustment

With this option, [raw_merge_auto.dart](../lib/services/hdr/raw_merge_auto.dart) sets exposure, highlights, and shadows
from the brightness histogram of the result. The settings are ordinary slider values that you can change.

## Fusing ordinary photos

For JPEG and other finished photos, and as an alternative for RAW files, the app fuses the exposures directly
([hdr_fusion_service.dart](../lib/services/hdr/hdr_fusion_service.dart)). It uses the method of Mertens and others. It
needs no exposure times and no camera curve, and the result is a finished picture in the normal range, not a wide-range
file.

For each photo and pixel, a weight is computed:

```text
weight = contrast × saturation × exposure
```

The contrast is the absolute Laplacian of the luma. The exposure term is a Gaussian around middle gray. The weights of
all photos are normalized to a sum of 1. The photos are then blended per level: the Laplacian pyramid of each photo is
multiplied by the Gaussian pyramid of its weights, and the sum is put together again. Blending each frequency band over
a matching distance avoids visible borders. The pyramid goes down to a level of a few pixels. With fewer levels, smooth
skies get cloudy patches.

`HdrMergeJob` ([hdr_merge_job.dart](../lib/services/hdr/hdr_merge_job.dart)) decodes the photos and runs alignment and
fusion in an isolate. It checks the available memory first. The result is saved next to the first photo, as JPEG, or as
PNG if the source format is lossless.

## Alignment

Both kinds of merge use `ImageAlignmentService`
([image_alignment_service.dart](../lib/services/hdr/image_alignment_service.dart)). Each photo is aligned with the
reference on its own:

1. Find Harris corners in a small gray version, spread over a grid so that one detailed area can't use up all points.
1. Match the patch around each corner in the reference with normalized cross-correlation. This measure ignores
   differences in brightness and contrast.
1. Fit a transform with RANSAC to remove wrong matches.
1. Repeat the match in a larger version, starting from the position that each point found in the small one.
1. Fit a homography, which describes a rotating camera. If the points are too few or too close together, fit a
   similarity instead: shift, rotation, and scale.

A photo that hardly moved is used as it is, because resampling would soften it. If the points don't agree, or the motion
is too large for one series, the photo counts as not aligned. The job then stops and asks whether to continue without
aligning it.

For fused photos, the result is cropped to the area that all photos cover. A merged DNG keeps the size of the reference.

## Rules

- Run every native call in an isolate, and release its memory in a `finally` block.
- Don't start a full-size decode outside `RawFullDecoder`. Two at the same time can exhaust the memory of a phone.
- Don't write a result under its final name before it is complete.
- Keep `native/raw_bridge/test/` passing when you change the library ([testing.md](testing.md)).
- The merge results must not depend on the number of threads or on the size of the strips. The native tests check this,
  and `hdr_merge.cpp` is compiled without contracted floating-point operations for the same reason.
