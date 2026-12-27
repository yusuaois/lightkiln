# Live painting

While you paint, the screen shows the real result, computed by the same nodes as the final picture. There is no separate
preview effect that changes when you lift the pen. This page follows a stroke from the pointer to the finished picture.

```mermaid
sequenceDiagram
  participant P as Pointer
  participant I as StrokeInputRegion
  participant V as ViewportRenderNotifier
  participant S as LiveSession
  participant D as Document and cache
  Note over V,S: tool in hand, checkpoints prepared
  P->>I: down
  I->>V: liveStart
  loop each frame
    P->>I: move
    I->>V: liveUpdate (all points so far)
    V->>S: update
    S-->>V: new pixels of the changed area
  end
  P->>I: up
  I->>D: commit the stroke
  V->>S: commit
  S->>D: store results under the keys of the new document
  D-->>V: regular render finds everything in the cache
```

## Who gets the gesture

`StrokeInputRegion` ([stroke_gestures.dart](../lib/input/stroke_gestures.dart)) covers the picture while a brush tool is
active. It reads raw pointer events. The drag callbacks of Flutter start only after a minimum distance, drop the first
points, and carry no pressure.

Two gesture recognizers decide only who owns the pointer:

- A **pen** owns the stroke from the first event.
- A **finger or mouse** is confirmed when its path is longer than the usual drag distance, or when it goes up before
  that (a dot). Until then, a second finger turns the gesture into zooming, and the short stroke is removed.
- After the confirmation, more fingers are ignored and the stroke goes on.
- In stylus mode, fingers don't paint. They move the picture. The mode turns on when the app sees a pen for the first
  time.

A pointer event of type *cancel* holds the stroke for a moment. If you leave the app in that time, the stroke is kept
with the points that it has. Otherwise it is given up. Space, the middle button, and the right button move the picture
instead of painting. A press is assigned to one of them when it starts, and keeps that role.

## Sampling

`StrokeInputSampler` ([stroke_input_sampler.dart](../lib/input/stroke_input_sampler.dart)) turns events into the points
of a stroke. Each event adds one point:

- The position is mapped to canonical space. A position without a preimage, outside the photo, adds no point.
- The time since the last point comes from the timestamp of the event.
- Pressure is stored for pens only. On Windows, the first event of a pen stroke carries an unusable pressure value, so
  the first point waits for the second event.
- Smoothing, if it is on, is applied here ([masks-and-brushes.md](masks-and-brushes.md#smoothing)).

Points that have been handed out never change. The rest of the pipeline relies on this to reuse earlier work.

Everything that a stroke depends on is fixed at pointer down: the brush settings, the size on the photo, erase mode, and
the place in the document where the stroke will be stored (`BrushStrokePlacement`).

## The live session

`LiveSession` ([live_session.dart](../lib/render/graph/v2/live_session.dart)) renders the picture for "document plus the
stroke so far". There is one session for the picture and one for the mask hint (the red tint that **Show Mask Overlay**
turns on), if that is on. Its targets are the images on screen: the visible tiles, or the whole layer when the picture
is fitted to the window.

For each frame:

1. `LiveStrokeTracker` finds the area that the new points can change.
1. The area is mapped to the output, with a margin that covers the sampling of the warp.
1. The nodes from there on run for that rectangle only: coverage, warp, the local adjustments, and sharpening.
1. The patch is merged into the target, and the image goes to the screen in the same frame.

**Every frame equals a cold render of the document with this part of the stroke.** The session calls the same functions
as the regular renderer. A debug check compares the area with the one that the renderer would read.

### Checkpoints

A frame has little time, so everything that doesn't change during the stroke must be ready before pointer down. The
session holds these checkpoints:

- the warped picture under each target
- the output coverage of the other mask components
- the coverage of the strokes that the component already has
- for retouch tools: the canonical picture before the stroke, around the target and around the source
- for a history restore: the picture of the snapshot

`liveArm` prepares them when you pick up the tool, select a local adjustment, move the picture, or finish a stroke. This
work runs on the `preview` lane and gives way to visible tiles. `LiveSession.readyToStart` tells whether the first frame
can be real.

### Long strokes

Each frame draws the whole stroke in the changed area. To keep the cost from growing with the length, `StrokeFold`
([stroke_fold.dart](../lib/render/raster/stroke_fold.dart)) keeps the combined coverage of the part that can't change
any more, and each frame continues from there. The bytes are the same with and without it.

### Retouch tools

Clone and history brush strokes use the same session. They draw the stroke on the canonical picture for the changed
area, and run the nodes from the geometry warp on. Nothing is accumulated in canonical space.

#### Strokes that lag

A healing stroke depends on its whole outline ([retouching.md](retouching.md#computing-the-membrane)), so each update
computes the complete stroke. An update takes longer than a frame. The next one starts when the previous one is
finished, with the newest points. The screen shows the last result plus the trace of the points that came after it.

## The trace

The *trace* is the outline of the stroke, drawn directly on the canvas of the preview in screen coordinates
(`LiveTraceLayer` in [live_trace_layer.dart](../lib/widgets/preview/live_trace_layer.dart)). It appears at once, because
it needs no rendering pass. The trace is shown when a real result isn't available in time:

- The checkpoints aren't ready, for example when you paint immediately after moving the picture.
- The pen leaves the prepared area. The result stays, the next area is prepared, and only the points after the last
  result are drawn as a trace.
- The stroke is a spot heal. Its source is searched after pointer up.
- The first clone stroke after you choose a source point. The offset is known only at pointer down.
- A pass failed.

The trace disappears in the same frame in which the real result appears. Once a stroke has shown its real result, the
whole stroke doesn't return to a trace, unless you zoom or move the picture.

A few strokes in the neighborhood of Auto Mask also fall back to the trace: a retouch stroke changes the colors that the
gate of a nearby Auto Mask stroke compares, so that stroke would have to be computed again.

## After pointer up

The stroke is added to the document in one transaction. Then the session *promotes* its images: it computes the cache
keys of the new document and stores the images under them. The render that follows the commit finds every node in the
cache and runs none. What you saw last while painting stays on screen without a flicker.

A promotion requires that the session and the new render agree on everything that affects pixels: the source, the level,
the noise reduction mode, and the LUT files. If they differ, nothing is promoted. The last frame stays until the regular
render replaces it.

For the next stroke, the session also stores the coverage or the canonical picture that includes the new stroke. This
runs in the background.

`cancel` can be called at any time, for example when you open another photo. It is synchronous and sets a flag. Running
work ends at its next checkpoint and releases its images.

## Order of work

A live stroke has its own lane at the top of the scheduler
([caching-and-scheduling.md](caching-and-scheduling.md#scheduling)). Other renders wait at their checkpoints, and
prefetch is cancelled. A stroke that gets no new points for `liveIdleYield` gives up the lane until the pointer moves
again.

The mask hint updates in every second frame while the picture itself shows real results. If the adjustment has no effect
yet, the mask hint is the only feedback. It is then shown while you paint, even if it is switched off, and updates in
every frame.

The passes of a live frame are *deferred*: they are submitted without waiting for each one. Only a session does this,
because its images are used once and go straight to the screen.

## Rules

- Reuse the node functions of the regular renderer. A shortcut for live frames would make the picture jump at pointer
  up.
- Fix everything that a stroke depends on at pointer down. A setting that changes during the stroke applies to the next
  one.
- Don't smooth or correct points that were already drawn.
- Don't change the widget tree around `StrokeInputRegion` during a stroke. The recognizers would lose the pointer.
- Keep the live tests passing when you touch the executor: `live_session_test.dart`, `live_cancel_test.dart`, and
  `viewport_live_stroke_test.dart`.
