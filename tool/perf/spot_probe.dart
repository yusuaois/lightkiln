// Access to the time of each part of a spot heal search. The perf scripts (`s7SpotStroke` in
// `s7_brush_scenarios.dart`) read it only through this file, so they also compile for versions that
// do not record it, where a stub that returns an empty list replaces this file.
//
// This version reads `DocRenderExecutor.debugSpotSearches`, with one entry per finished search, in
// the order of finishing. Keys:
//   `t0Us` / `t1Us`      start / end (`Timeline.now` of `dart:developer`, microseconds)
//   `frameW` / `frameH`  frame of the search (pixels)
//   `radius`             radius of the stroke (C pixels)
//   `strokesBelow`       retouch strokes below this one
//   `renderMs`           rendering the image for the search, including the wait for the GPU; on
//                        Skia also the readback that detaches it
//   `readbackMs`         readback (`toByteData`) of the area that the search needs, `windowW` ×
//                        `windowH`
//   `scoreMs`            scoring (`searchSpotHealOffset`) in an isolate, including the transfer of
//                        pixels
//   `activeAtStart`      searches already running at the start (concurrent requests search
//                        separately)
//   `found`              whether a source was found
// Other keys go into the result unchanged.
import 'package:lightkiln/render/graph/v2/doc_executor.dart';

List<Map<String, Object?>> spotSearchProbe() =>
    // ignore: invalid_use_of_visible_for_testing_member
    List.of(DocRenderExecutor.debugSpotSearches);

/// Whether the retouched whole layer after the source is written back is a cached layer + the patch
/// of this stroke (`DocRenderExecutor.debugSpotLayerReuses`).
///
/// `direct` tells whether the patch is drawn directly on that layer or computed by region; further
/// keys are `ms`, `patchesComputed` and `layer`. For versions without it, use a stub that returns
/// an empty list.
List<Map<String, Object?>> spotLayerProbe() =>
    // ignore: invalid_use_of_visible_for_testing_member
    List.of(DocRenderExecutor.debugSpotLayerReuses);

/// Sets the number of workers for spot heal scoring (`"spotWorkers"`).
void setSpotWorkers(int n) => DocRenderExecutor.spotScoreWorkers = n;

/// Forces the search of spot heal to run by region (`"spotWholeLayer": false`) or by whole layer
/// (true), or leaves it to the rule with null (`DocRenderExecutor.debugSpotWholeLayer`).
void setSpotWholeLayer(bool? whole) =>
    // ignore: invalid_use_of_visible_for_testing_member
    DocRenderExecutor.debugSpotWholeLayer = whole;
