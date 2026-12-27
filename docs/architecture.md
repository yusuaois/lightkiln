# Architecture

Lightkiln is a Flutter app for developing RAW photos. The decoder and a few other parts are native code. Everything that
changes the look of a photo runs in fragment shaders, through the interface that Flutter offers on every platform.

Three ideas hold the code together:

1. **A document describes the edits.** It is an immutable value and the only source of truth. It holds numbers, strokes,
   and masks, but no edited pixels.
1. **One renderer draws every picture.** The preview, the thumbnails, the histogram, the export, and the inputs for the
   models are the same function of the same document. They differ in size and in where they stop.
1. **Results are cached by content.** A cache key is a hash of everything that affects the pixels. An edit makes new
   keys, so nothing has to be invalidated by hand.

## From a document to pixels

```mermaid
flowchart TB
  file["Photo file"] --> decode["Decoder: LibRaw, libjxl, or Flutter"]
  sidecar["Edit file (.lightkiln.json)"] <--> doc["EditDocument"]
  ui["Panels, brushes, crop"] -->|new document| doc
  decode --> source["CanonicalSource"]
  doc --> request["DocRenderRequest: document, source, purpose, level"]
  source --> request
  request --> executor["DocRenderExecutor"]
  cache[("TileCache")] <--> executor
  executor --> result["DocRenderResult"]
  result --> preview["Preview"]
  result --> small["Thumbnails, histogram, color picker"]
  result --> model["Inputs for models"]
  result --> export["Export"]
```

The steps for one slider movement:

1. The panel gives `DocumentNotifier` a function from the old document to the new one.
1. `documentProvider` holds the new `EditDocument`. `debouncedDocumentProvider` passes it on at a limited rate while you
   drag.
1. `ViewportRenderNotifier` decides which parts of the preview are out of date and sends a `DocRenderRequest` for them.
1. `DocRenderExecutor` builds the render graph for the document, asks the cache for each node, and runs the shaders that
   are left.
1. The new `DocRenderResult` replaces the old picture on the screen.
1. When you let go, the document becomes one entry in the history, and the edit file is written after a short pause.

The pages for these steps: [render-pipeline.md](render-pipeline.md) for the graph,
[caching-and-scheduling.md](caching-and-scheduling.md) for the preview, [files.md](files.md) for the edit file.

## The document

`EditDocument` ([edit_document.dart](../lib/core/document/edit_document.dart)) has these parts:

| Part | Content |
|---|---|
| `source` | Size and orientation of the decoded photo |
| `develop` | Global adjustments: light, color, curves, HSL, LUTs, noise reduction, sharpening, grain |
| `geometry` | Lens correction, perspective, rotation, flip, crop |
| `retouch` | Layers of clone, heal, spot heal, and history brush strokes |
| `locals` | Local adjustments: a mask made of components, and an effect |
| `snapshots` | Earlier states that the history brush paints from |
| `output` | Options that apply to the export, such as super-resolution |
| `extras` | Data in the file that this version doesn't know |

Every position is stored in canonical space, the pixel grid of the decoded photo. Crop and rotation don't change the
stored strokes. See [coordinates.md](coordinates.md).

The classes are immutable, and an edit shares all unchanged parts with the previous document. This makes the history
cheap, and lets derived data hang on the object it was computed from. Fingerprints, for example, are kept in an
`Expando` for each object. Functions that edit a document are in
[document_edits.dart](../lib/core/document/document_edits.dart).

The panels for global adjustments, presets, XMP, and suggestions use `AdjustmentParams`, a flat view of the global
values. `v1Global` and `withV1Global` ([v1_document_interop.dart](../lib/core/models/v1_document_interop.dart)) convert
between it and the document.

## Technology

| Part | Built with |
|---|---|
| User interface | Flutter and Material 3, with a side panel on wide windows and tabs on phones |
| State | Riverpod, see [State](#state) |
| RAW decoding | LibRaw in C++, called through `dart:ffi` in background isolates: [raw-and-hdr.md](raw-and-hdr.md) |
| Rendering | `FragmentProgram` with GLSL shaders: [render-pipeline.md](render-pipeline.md) |
| Models | ONNX Runtime with EdgeSAM and Real-ESRGAN: [models.md](models.md) |
| Lens data | Lensfun database: [lens-correction.md](lens-correction.md) |
| Tethering | libgphoto2 over USB, and watched folders: [tethering.md](tethering.md) |
| Storage | JSON edit files next to the photos, presets as `.xmp`: [files.md](files.md) |
| Languages | `easy_localization`, with English and Simplified Chinese |

## Source tree

| Folder | Content |
|---|---|
| [lib/core](../lib/core) | Document model, geometry, color math, registries for tools and mask types, theme, shortcuts |
| [lib/persistence](../lib/persistence) | Edit files: encoding, migration, safe writing |
| [lib/render](../lib/render) | Render graph, executor, caches, rasterizing of strokes, export |
| [lib/retouch](../lib/retouch) | The runtime half of the retouch tools, with their panel and overlay |
| [lib/input](../lib/input) | Pointer events to stroke points, smoothing |
| [lib/state](../lib/state) | Riverpod notifiers: the current document, the photo list, scheduling, tools |
| [lib/services](../lib/services) | Things outside the app: files, cameras, models, updates, notifications |
| [lib/screens](../lib/screens), [lib/widgets](../lib/widgets) | User interface |
| [lib/native](../lib/native) | `dart:ffi` bindings |
| [lib/brushes](../lib/brushes) | Models for reading strokes from version 1 edit files |
| [native/raw_bridge](../native/raw_bridge) | C++ library around LibRaw, libjxl, and libdeflate |
| [native/camera](../native/camera) | Program for tethering on Windows |
| [assets/shaders](../assets/shaders) | Fragment shaders |
| [test](../test), [tool/perf](../tool/perf) | Tests, and scripts that measure performance |

### Who can depend on whom

```text
screens, widgets  →  state  →  render, services  →  persistence, core
```

- `core/document`, `core/geometry`, `core/color`, and `persistence` don't import state, services, or widgets. They run
  in isolates and in tests without a window.
- `render/graph` takes everything it needs as part of the request. It doesn't read providers. The one file in `render`
  that does is `thumbnail_renderer.dart`, which connects thumbnails to the scheduler.
- The registries in `core/registry` hold the data half of a tool or a mask type: its id, its fields, its encoding. The
  shader half is in `render/graph/v2` or `retouch`. A file can therefore be read and written without the renderer.
- Services don't show dialogs. They return a result or throw, and the widget decides what to say.

These are conventions. [architecture_test.dart](../test/architecture_test.dart) checks a list of narrower rules on the
source text, such as "pixel-center math only in the geometry module" and "shaders are loaded only through
`ShaderRegistry`". A failure message names the rule.

## State

The app uses Riverpod with `Notifier` and `NotifierProvider`. [providers.dart](../lib/state/providers.dart) exports the
providers that several parts use. The main ones:

| Provider | Holds |
|---|---|
| `shotsNotifierProvider` | The photo list. Each entry has a path, a thumbnail, a rating, and a document |
| `documentProvider` | The document of the selected photo, its history, and an open transaction |
| `imageNotifierProvider` | The decoded photo |
| `viewportRenderProvider` | What the preview shows: the base picture and the tiles |
| `renderSchedulerProvider` | Who can use the GPU next |
| `sidecarSyncProvider` | The state of each edit file |

### Edits and transactions

`DocumentNotifier` ([document_state.dart](../lib/state/document/document_state.dart)) is the only way to change a
document:

- `apply` makes one edit and one history entry.
- `begin`, `preview`, and `commit` make a transaction. Every `preview` changes the picture, and `commit` makes one
  history entry. `cancel` restores the state from before.
- `edit` is for sliders. It opens a transaction during a drag and applies directly otherwise.

An edit belongs to one photo. A task that finishes later, such as a subject mask, checks that its photo is still
selected, or uses `applyTo` with the path.

A widget that starts a drag or a transaction must end it when it is removed in the middle, for example because you
switch to another tab with a second finger. `TrackedSlider` and `commitAfterUnmount` do this.

### What is on the screen

The preview is often a little behind the document. Code that needs the picture that is *visible*, such as the histogram,
must not assume that it matches `documentProvider`. `lastRenderedDocumentProvider` and `developOutputProvider` hold the
last finished render and its document. The zoom and the position of the preview are the opposite: they are always
current, because brush positions are computed from them.

## Add a global adjustment

1. Add the field to `DevelopParams` ([develop_params.dart](../lib/core/document/develop_params.dart)) and to
   `AdjustmentParams`, with a neutral default value. Extend the conversion in `v1_document_interop.dart`.
1. Encode and decode it in [document_codec.dart](../lib/persistence/codec_v2/document_codec.dart). The field then takes
   part in the cache keys. An existing file doesn't have it, so give the decoder a default, and leave the field out
   while it has its default value.
1. Add the uniform to [develop.frag](../assets/shaders/develop.frag) and bind it in `applyDocDevelopUniforms`
   ([develop_uniforms.dart](../lib/render/develop_uniforms.dart)). A tone adjustment goes into `ToneCurve` instead and
   needs no uniform. The `_wide` variant includes the same file. See [shaders.md](shaders.md) and [color.md](color.md).
1. Add the slider to a section in `lib/widgets/develop/sections/`, the texts to both translation files, and a history
   label to `describeChange` ([edit_labels.dart](../lib/state/document/edit_labels.dart)).
1. Decide whether the value belongs to a `SyncItem` for copying between photos, and to presets and XMP.
1. Add the field to `test/helpers/document_samples.dart`. The tests for cache keys, files, and random edits use these
   samples.
1. Write a reference test that compares the shader with the formula in Dart. See [testing.md](testing.md).

If an effect reads neighboring pixels, it is a node of its own and not part of `develop.frag`. It has to tell the
executor how far it reads. See [render-pipeline.md](render-pipeline.md#how-much-a-rectangle-reads).

## Add a tool

- **A retouch tool** paints pixels in canonical space. See [retouching.md](retouching.md#add-a-retouch-tool).
- **A mask component** limits where a local adjustment works. Add a class next to the others in
  [mask_component.dart](../lib/core/document/mask_component.dart) and a `MaskComponentType` in
  [mask_component_types.dart](../lib/core/registry/mask_component_types.dart). Then add its formula to the mask fold:
  the packing in [mask_fold.dart](../lib/render/graph/v2/mask_fold.dart) and the shared shader block. See
  [masks-and-brushes.md](masks-and-brushes.md#combining-components).
- **A slider for local adjustments** is a `LocalParamDef` in [local_params.dart](../lib/core/registry/local_params.dart)
  and a uniform in `local_apply.frag`.
- **A tab in the panel** is a value of `DevelopTool`
  ([develop_tool_state.dart](../lib/state/tools/develop_tool_state.dart)) with an icon, a label, and a section in both
  panel layouts, vertical and horizontal.
- **A new use of the renderer** is a new `DocPurpose`. Add a line to the table in
  [doc_purposes.dart](../lib/render/graph/v2/doc_purposes.dart). Don't write a second render path.

An unknown tool or component in a file is kept as a placeholder, so older versions of the app don't lose it. See
[files.md](files.md#data-that-this-version-cant-read).

## Rules

- Don't store pixels in the document when numbers or strokes describe the same edit.
- Don't compute positions outside `lib/core/geometry`. Use `GeometryChain` and `ViewTransform`.
- Pass data to the renderer in the request, never through a global variable or a provider.
- Write every feature for Windows and Android. Neither platform can be an afterthought, because they differ in GPU,
  pointer, and file access.
- Don't add native GPU code. Shaders and canvases of Flutter are the only drawing interface.
