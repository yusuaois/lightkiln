# Documentation

The first two pages are for people who use Lightkiln. All other pages explain how it works inside, for people who want to
build, understand, or change it.

## Using the app

- [features.md](features.md): the full feature list ([简体中文](features.zh-CN.md)).
- [supported-cameras.md](supported-cameras.md): photo formats, and cameras for tethering
  ([简体中文](supported-cameras.zh-CN.md)).

## Start here

1. [architecture.md](architecture.md): the path from a document to pixels, the source folders, and where to add
   something.
1. [development.md](development.md): install the tools, build, and prepare a change.
1. [coordinates.md](coordinates.md): the coordinate spaces that all other pages use.

## Rendering

- [render-pipeline.md](render-pipeline.md): the render graph, its nodes, levels, tiles, and guarantees.
- [color.md](color.md): the math of every adjustment.
- [shaders.md](shaders.md): how to write a shader that works on every GPU.
- [caching-and-scheduling.md](caching-and-scheduling.md): content keys, the preview, and who uses the GPU when.
- [raw-and-hdr.md](raw-and-hdr.md): decoding RAW files, wide-range photos, and merging exposures.
- [lens-correction.md](lens-correction.md): distortion, color fringes, vignetting, and the lens database.

## Editing

- [masks-and-brushes.md](masks-and-brushes.md): local adjustments, mask components, strokes, and Auto Mask.
- [retouching.md](retouching.md): clone, heal, spot heal, and the history brush.
- [live-painting.md](live-painting.md): how a stroke shows its real result while you paint.

## Around the editor

- [files.md](files.md): edit files, presets, XMP, LUTs, and settings.
- [models.md](models.md): subject selection, super-resolution, and adjustment suggestions.
- [tethering.md](tethering.md): cameras over USB and watched folders.
- [tour.md](tour.md): the tour at the first start, and how to change it ([简体中文](tour.zh-CN.md)).
- [testing.md](testing.md): the tests, and how to run them on a device.
- [reading-logs.md](reading-logs.md): how to find the cause of a problem in a log ([简体中文](reading-logs.zh-CN.md)).
