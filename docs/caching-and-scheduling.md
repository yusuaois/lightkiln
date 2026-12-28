# Caching and scheduling

An edit usually changes a small part of the work behind a picture. The render cache keeps the rest, so that a slider or
a brush stroke recomputes only what it affects. The scheduler decides what runs first, and the GPU pacer keeps long work
from blocking the frames of the interface.

## Render cache

Each open photo has one `TileCache` ([tile_cache.dart](../lib/render/tiles/tile_cache.dart)). The preview, the mask
display, the histogram, the color picker, and the history thumbnails share it through `renderCacheProvider`. Export
doesn't use it, except for a small cache of its own that holds retouch patches while it runs. The cache is emptied when
you open another photo.

### What is cached

`CacheKind` lists the entries, from the result back to the source:

| Kind | Content |
|---|---|
| `finalTile` | a finished tile, or a finished whole layer |
| `snapshot` | the picture that a history restore brings back |
| `warped` | the canonical picture after the geometry warp, for one output rectangle |
| `mask` | the coverage of one brush or raster component in output space, or a finished mask hint |
| `coverage` | brush coverage of one component in canonical space |
| `retouched`, `patch`, `membrane` | results of the retouch strokes |
| `denoised` | regions of the denoised photo |
| `sourceLevel` | levels and regions of the source |

A grading change reuses `warped` and `mask`. A new brush stroke reuses everything except the coverage where it lands and
the tiles that read that coverage. The picture after the global adjustments isn't kept.

### Content keys

Every entry is stored under a 64-bit key that `TileKeyer` ([tile_key.dart](../lib/render/tiles/tile_key.dart)) computes
from the content: the parameters of the node plus the keys of everything that it reads, back to the identity of the
source.

**Equal keys mean equal pixels.** That is the whole contract, and it removes the need to invalidate anything. An edit
produces new keys for the affected entries, and the old entries stay valid for undo.

- Parameters enter a key in their encoded form, from the same encoder that writes the edit file. A field that you add to
  the encoder is in the key without further work.
- Strokes enter a key only when they touch the region that the entry reads. One stroke changes a few tiles, not all of
  them.
- Input from outside the document is added by hand: the source identity (`CanonicalSource.identity`, which includes the
  decoder), the level, the rectangle, the load number of a LUT file, and flags of the request that change pixels, such
  as `transient`.
- Keys use a 64-bit FNV-1a hash (`contentKey`). `Object.hash` has too few bits: a collision would show a wrong picture
  without any error.

### Brush coverage

Brush coverage is found by content instead of by an exact key. A stored region is usable when the strokes in it are the
first strokes of the current component. The missing strokes are drawn on top. This works because strokes are composited
in document order, so continuing from a stored state gives the same bytes as starting over.

When a stroke in the middle changes, the stored strokes are no longer the first ones. If only a few strokes differ,
`DocRenderExecutor` copies the stored region and redraws the rectangle that these strokes reach. While you drag the size
of a stroke, it also stores the strokes below for that rectangle (`CoverageRegion.under`), so each update draws the
stroke and the later ones that touch it.

### Budget and eviction

The cache has a budget in bytes. On phones and tablets, `TileCache.mobileBudgetFor` picks it from the memory and the
screen of the device. When an entry doesn't fit, others are evicted in this order:

1. By `CachePriority`: `transient` (made during a slider drag), `bulk` (coverage of components that you aren't painting,
   older source regions), `prefetch` (nobody has seen it yet), `normal`, and `pinned` (coverage of the component that
   you are painting).
1. Warp results and masks outside the visible area, farthest first.
1. The least recently used.

Details that matter when you change this code:

- A prefetched or transient entry becomes `normal` when a regular render uses it.
- A hit on a tile also refreshes the entries that the tile was made from (`TileCache.link`). Otherwise the inputs of a
  visible tile would look unused.
- Prefetch and transient work have a limited share each, so they can't push out what you are looking at.
- `get` returns a clone of the image. A render takes everything that it needs at the start, and an eviction during the
  render does no harm.
- On Android the cache stops growing when the available memory of the system gets low, and is cleared when it gets lower
  still. On iOS the same happens near the limit that the system sets for the app. Both systems kill an app without
  warning in that state, so waiting for a memory callback isn't enough.

### Other caches

- `DecodedImageCache` keeps the reduced picture of the last few opened files, so going back to one is quick. The
  full-size pixels aren't kept. They are decoded again in the background.
- [lut_texture_cache.dart](../lib/render/cache/lut_texture_cache.dart) keeps LUT textures.
- Coverage of a live stroke and its checkpoints belong to the live session, not to this cache
  ([live-painting.md](live-painting.md)).

## The preview

`ViewportRenderNotifier` ([viewport_render_state.dart](../lib/state/render/viewport_render_state.dart)) decides what the
preview area shows. It has two layers:

- The **base** is the whole picture. Its level follows the preview quality setting and the size on screen.
- **Tiles** cover the visible part when the zoom needs a finer level than the base.

A changed document doesn't remove tiles. The old ones stay on screen until the whole new batch is ready, and then all of
them switch in one frame. After one batch was interrupted by an edit, the next one is allowed to finish, so fast edits
can't keep the picture from updating. While you pan, tiles that are in the cache appear at once, and the missing ones
start after `kViewSettle`. When tiles cover the base completely, the base waits.

On phones and tablets, tiles use one level coarser during a slider drag (`dragCoarserTiles`), and return to the finer
level when you let go.

## Scheduling

`RenderScheduler` ([render_scheduler.dart](../lib/state/render/render_scheduler.dart)) doesn't start renders. Each
render loop asks it for a `RenderTicket` on a lane:

| `RenderLane` | Work |
|---|---|
| `live` | the stroke that you are painting |
| `visible` | tiles that you can see |
| `preview` | the base, the crop editor, the before/after comparison |
| `background` | histogram, history thumbnails, mask hint tiles |
| `prefetch` | work for later |

The executor calls `ticket.pause` at its checkpoints: between nodes, tiles, and pieces of a large pass (`_Run.step`).
When a higher lane is active, the render waits there and keeps what it has. After a lane finishes, the lower ones stay
on hold for `kPresentGrace`, so that the frame with the new result is built first.

Cancellation uses the same checkpoints. A render whose document or view is out of date throws `DocRenderCancelled`. Its
finished parts stay in the cache, because their keys are still correct. Parts that aren't finished are never stored.

### Prefetch

When the visible tiles are sharp and nothing has happened for `kIdleBeforePrefetch`, the preview prepares for the next
action. It uploads the source around the visible area, and renders the ring of tiles outside it, starting in the
direction of the last pan. Prefetch measures its own cost. Above `prefetchMaxTileMs` per tile it skips the ring, and
tries again after `ringProbeInterval`. Any interaction cancels it.

The brush coverage of the selected local adjustment isn't prefetch. It is prepared as soon as you select the adjustment,
because the next stroke needs it.

### Time

Throttling, timeouts, and idle times use `monotonicNow()` ([monotonic.dart](../lib/utils/monotonic.dart)).
`DateTime.now()` can jump when the system clock is set, and a wait could then last for hours. The architecture test
lists every use of `DateTime.now()`. They are all timestamps.

## GPU pacing

On Android, the interface and the renderer share one GPU queue. A render that submits everything at once delays the next
frame of the interface until the GPU has worked through it. `GpuPacer`
([gpu_pacer.dart](../lib/render/graph/gpu_pacer.dart)) limits how much submitted work may be waiting:

- Each pass, stroke draw, and upload has an estimated cost.
- From time to time, the pacer reads back one pixel of a recent pass. When the pixel arrives, everything before it is
  finished.
- `rasterizePass` calls `throttle` before it submits. It waits only while the estimated backlog is above the limit. The
  limit is lower while you paint (`kInteractiveBacklogMs`).
- A stroke canvas that is too expensive for one piece is split into cells or flushed in between. The result has the same
  bytes.

The pacer is off on desktop, where Skia has a separate path and passes stay on the GPU without an explicit wait.

## Rules

- Put every property that changes pixels into the document or into `TileKeyer`. If a sub-render inherits one from its
  request, pass it on. `tile_key_test.dart` checks document fields, but it can't know about others.
- Don't invalidate entries by hand. If a stale picture appears, a key is missing an input.
- Don't let a task that holds a ticket wait for a task that may be on a lower lane. Both would wait forever.
- Register new render loops with the scheduler, and call `_Run.step` between the units of a new loop in the executor. A
  loop without checkpoints can't be paused or cancelled.
- Send every render target through `rasterizePass`. That is where the pacing happens.
- Don't wait for the GPU after every piece. Recording and execution would stop overlapping.
- Release images from late results. A result for an old document, view, or photo is disposed, never shown.
