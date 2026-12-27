// Device tests of the render pipeline, all in one build:
//
//   fvm flutter run test/device/render_v2_device_suite.dart -d <device>
//   fvm flutter run test/device/render_v2_device_suite.dart -d <device>
//   --dart-define=SUITE=sampler,raster
//
// Every change to rendering has to pass this suite on a real Android phone. flutter_tester renders
// with Skia, and a consistency test only compares two renders on one device, so an error both share
// stays hidden there.
//
// The file name does not end in _test.dart on purpose: `flutter test` already runs these files one
// by one. A device cannot read the environment variables of the host, so the alignment matrix runs
// its everyday 96 cases (LIGHTKILN_FULL_MATRIX works on the host only).
//
// SUITE is a comma-separated list. Without it everything runs.
//   sampler      Which image and texel each sampler reads, on coordinate images.
//   raster       The stroke rasterizer against its Dart reference: tip profile, accumulation,
//                stroke compositing, sparse points, thin strokes, pressure, color gate. Redrawing
//                only the dirty rectangle ≡ drawing from scratch.
//   retouch      Retouch layers: clone chains, segments, history brush, layer opacity, heal
//                membrane and color model, spot heal search and write-back.
//   consistency  Structure, same LOD and across LODs.
//   alignment    The alignment matrix, and the sampling in geometry_warp against its Dart
//                reference.
//   crop         The crop contract: pixel brushes, SAM seeds and rasters, combined effects, half
//                pixels.
//   cache        Random edits: cached render ≡ cold render after every step. What each edit
//                recomputes, budget and eviction.
//   develop      Absolute semantics of develop, sharpening, denoise and grain, each pass against
//                its Dart reference.
//   rasterApi    toImageSync ≡ toImage, no shaders left behind, failure above the texture size
//                limit, probing that limit.
//   seam         Tiled ≡ whole-layer render, bit for bit. FlutterFragCoord is not exactly a pixel
//                center on Impeller, so only a real device can check this.
//   mask         Mask view and mask hint, the mask fold, edge refinement, history restore,
//                luminance and color ranges.
//   export       Export in blocks ≡ whole image ≡ preview at the same LOD. Release after cancel or
//                failure, output above the texture size limit, watermark and frame in blocks.
//   sched        GPU pacing, scheduling of the preview area, prefetch. Random edits, zoom and pan:
//                once idle, the picture ≡ cold render and nothing leaks.
//   dither       8-bit dither: untouched pixels stay, rounding ratio and mean, no steps in smooth
//                gradients, tile ≡ whole image ≡ export block.
//   live         Live sessions: every frame ≡ cold render of the document plus the stroke so far,
//                last frame ≡ committed render. Promotion, giving up, undo, viewport changes while
//                painting.
//   sr           Run state of super-resolution (cancel, failure, queue) with real isolates and a
//                fake model, the memory guard, and reading the free memory of the device.
import 'package:flutter_test/flutter_test.dart';

import '../render/export/export_blocks_test.dart' as export_blocks;
import '../render/export/watermark_tiles_test.dart' as watermark_tiles;
import '../render/tile_cache_test.dart' as tile_cache;
import '../render/v2/alignment_matrix_test.dart' as alignment;
import '../render/v2/auto_mask_doc_test.dart' as auto_mask_doc;
import '../render/v2/auto_mask_gate_test.dart' as auto_mask_gate;
import '../render/v2/color_range_fold_test.dart' as color_range_fold;
import '../render/v2/consistency_test.dart' as consistency;
import '../render/v2/coverage_cache_test.dart' as coverage_cache;
import '../render/v2/crop_contract_v2_test.dart' as crop;
import '../render/v2/developed_sample_test.dart' as developed_sample;
import '../render/v2/denoise_from_full_test.dart' as denoise_from_full;
import '../render/v2/denoise_reference_test.dart' as denoise_reference;
import '../render/v2/denoise_test.dart' as denoise;
import '../render/v2/dither_test.dart' as dither;
import '../render/v2/gpu_pacer_test.dart' as gpu_pacer;
import '../render/v2/pressure_mapping_test.dart' as pressure_mapping;
import '../render/v2/pyramid_down_test.dart' as downsample;
import '../render/v2/source_level_yield_test.dart' as source_yield;
import '../render/v2/grain_reference_test.dart' as grain_reference;
import '../render/v2/heal_color_test.dart' as heal_color;
import '../render/v2/heal_membrane_test.dart' as heal_membrane;
import '../render/v2/heal_reference_test.dart' as heal_reference;
import '../render/v2/history_apply_reference_test.dart' as history_apply_reference;
import '../render/v2/history_restore_render_test.dart' as history_restore;
import '../render/v2/history_restore_cache_test.dart' as history_restore_cache;
import '../render/v2/hsl_saturation_weight_test.dart' as hsl;
import '../render/v2/live_accum_capability_test.dart' as live_accum;
import '../render/v2/live_cancel_test.dart' as live_cancel;
import '../render/v2/live_mask_session_test.dart' as live_mask_session;
import '../render/v2/live_session_test.dart' as live_session;
import '../render/v2/edge_refine_test.dart' as edge_refine;
import '../render/v2/mask_fold_test.dart' as mask_fold;
import '../render/v2/mask_hint_tiles_test.dart' as mask_hint_tiles;
import '../render/v2/mask_view_matches_effect_test.dart' as mask_effect;
import '../render/v2/mask_view_tint_test.dart' as mask_tint;
import '../render/v2/raster_api_equivalence_test.dart' as raster_api;
import '../render/v2/render_cache_random_test.dart' as cache_random;
import '../render/v2/retouch_region_test.dart' as retouch_region;
import '../render/v2/retouch_semantics_test.dart' as retouch;
import '../render/v2/sampler_binding_test.dart' as sampler;
import '../render/v2/scale_level_test.dart' as scale_level;
import '../render/v2/schedule_random_test.dart' as schedule_random;
import '../render/v2/sharpen_reference_test.dart' as sharpen_reference;
import '../render/v2/sharpen_test.dart' as sharpen;
import '../render/v2/small_radius_stroke_test.dart' as small_radius;
import '../render/v2/source_tiling_test.dart' as source_tiling;
import '../render/v2/sparse_stroke_continuity_test.dart' as sparse_stroke;
import '../render/v2/stroke_rasterizer_test.dart' as raster;
import '../render/v2/tile_invalidation_test.dart' as tile_invalidation;
import '../render/v2/tile_seam_test.dart' as seam;
import '../render/v2/tone_render_test.dart' as tone;
import '../render/v2/vignette_linear_test.dart' as vignette;
import '../render/v2/warp_reference_test.dart' as warp_reference;
import '../render/v2/wide_source_test.dart' as wide_source;
import '../retouch/spot_heal_search_test.dart' as spot_search;
import '../render/v2/spot_heal_region_search_test.dart' as spot_region;
import '../spot_heal_resolve_test.dart' as spot_resolve;
import '../spot_heal_snapshot_test.dart' as spot_snapshot;
import '../retouch/spot_heal_parallel_test.dart' as spot_parallel;
import '../retouch/spot_heal_worker_failure_test.dart' as spot_worker_failure;
import '../render/v2/spot_heal_layer_reuse_test.dart' as spot_layer;
import '../render/v2/spot_heal_whole_search_test.dart' as spot_whole;
import '../sr_service_test.dart' as sr_service;
import '../utils/system_memory_test.dart' as system_memory;
import '../viewport_live_stroke_test.dart' as viewport_live;
import '../viewport_render_state_test.dart' as viewport_tiles;
import '../viewport_sample_test.dart' as viewport_sample;
import '../viewport_scheduling_test.dart' as viewport_scheduling;

const _suite = String.fromEnvironment('SUITE');

const _groups = <String, void Function()>{
  'sampler': sampler.main,
  'raster': _raster,
  'retouch': _retouch,
  'consistency': _consistency,
  'alignment': _alignment,
  'crop': crop.main,
  'cache': _cache,
  'mask': _mask,
  'develop': _develop,
  'rasterApi': raster_api.main,
  'seam': _seam,
  'export': _export,
  'sched': _sched,
  'dither': dither.main,
  'live': _live,
  'sr': _sr,
  // Wide-range photos: canvas stretched twofold horizontally, texels joined from two halves, all
  // retouch tools and live sessions.
  'wide': wide_source.main,
};

void _live() {
  group('session', live_session.main);
  // Mask hint sessions work per tile, also for a local adjustment created by the stroke.
  group('maskSession', live_mask_session.main);
  // Giving up at any time: while preparing, during promotion, while update waits for a copy. That
  // wait is real only on Skia's GPU backend, so this must pass with `-d windows`.
  group('cancel', live_cancel.main);
  // In the preview scheduler: early preparation, every frame, promotion into the picture, cancel,
  // undo, document or viewport changes meanwhile, two strokes in a row, mask hint.
  group('viewport', viewport_live.main);
}

void _sched() {
  group('pacer', gpu_pacer.main);
  group('tiles', viewport_tiles.main);
  group('scheduling', viewport_scheduling.main);
  // Sampling reads the layer on screen. A photo change or a closed preview meanwhile causes no
  // error.
  group('sample', viewport_sample.main);
  group('random', schedule_random.main);
}

void _sr() {
  group('service', sr_service.main);
  group('systemMemory', system_memory.main);
}

void _export() {
  group('blocks', export_blocks.main);
  group('watermark', watermark_tiles.main);
}

void _consistency() {
  consistency.main();
  // History restore ≡ picture of the snapshot. Geometry, tiles with a zero mask, nesting, the other
  // entry points of the executor.
  group('historyRestore', history_restore.main);
}

void _alignment() {
  group('matrix', alignment.main);
  // The sampling loop (1 or 2 samples per axis) and the bilinear interpolation, pixel by pixel
  // against the Dart reference: checks the GPU compiler of the phone.
  group('warpReference', warp_reference.main);
}

void _develop() {
  group('hsl', hsl.main);
  group('vignette', vignette.main);
  group('tone', tone.main);
  group('sharpen', sharpen.main);
  // Both passes step by step against the Dart reference, and the 3×3 loop against integer maxima
  // and minima: checks the GPU compiler of the phone.
  group('sharpenReference', sharpen_reference.main);
  group('denoise', denoise.main);
  // The three passes step by step against the Dart reference (f = 4, 2, 1). They have the largest
  // loops in the app, which some phone GPU compilers get wrong.
  group('denoiseReference', denoise_reference.main);
  // The n×n loop of the grain: LOD 1 and 2 ≡ average of L0 over the footprint on the same device.
  // Grain is noise and differs between devices.
  group('grainReference', grain_reference.main);
}

void _retouch() {
  group('semantics', retouch.main);
  group('healMembrane', heal_membrane.main);
  group('healColor', heal_color.main);
  // The 2×2 loop of the push step of the membrane (mode 3) against the Dart reference.
  group('healReference', heal_reference.main);
  group('spotSearch', spot_search.main);
  // The search renders only the surroundings of the stroke: the block read back ≡ the same block of
  // a whole-layer render, with the same source. Search and write-back.
  group('spotRegion', spot_region.main);
  group('spotResolve', spot_resolve.main);
  // Spot heals in history snapshots that have no source yet: one stroke has one result everywhere,
  // whether written back, undone or left only in a snapshot. Export ≡ preview.
  group('spotSnapshot', spot_snapshot.main);
  // Scoring split among several real isolates on native memory gives bit-identical scores. The
  // group that needs photo files is skipped on devices.
  group('spotParallel', spot_parallel.main);
  // When a scoring worker fails and exits, the search ends with the error instead of hanging.
  group('spotWorkerFailure', spot_worker_failure.main);
  // After a source is written back, whole retouched layer = cached layer + patch of this stroke (≡
  // cold render). Otherwise it is rendered as usual.
  group('spotLayer', spot_layer.main);
  // When a search block would recompute most units by region, it renders the whole layer instead.
  // The bytes read back are the same with layer opacity, two layers, membrane, history brush and
  // denoise.
  group('spotWhole', spot_whole.main);
}

void _raster() {
  group('rasterizer', raster.main);
  group('sparse', sparse_stroke.main);
  group('liveAccum', live_accum.main);
  // Strokes from a fraction of a layer pixel to a few pixels wide: area and continuity. The
  // precision of the clamped inner edge of the tip profile needs a real device.
  group('smallRadius', small_radius.main);
  // Pressure mapping: radius and flow per point through accumulation, and the three equivalences
  // for strokes with pressure.
  group('pressureMapping', pressure_mapping.main);
  // Rasterizing with the color gate: values written and relay intermediates against the Dart
  // reference, a gate of 1 ≡ no gate, and the equivalence of tiles, chunks and relays.
  group('autoMaskGate', auto_mask_gate.main);
}

void _cache() {
  group('random', cache_random.main);
  group('invalidation', tile_invalidation.main);
  group('coverage', coverage_cache.main);
  group('tileCache', tile_cache.main);
  // History restore in the cache: intermediates of the snapshot's subgraph, the entry, origin and
  // position of its picture, prefetch, preparation one level coarser.
  group('historyRestore', history_restore_cache.main);
}

void _seam() {
  group('tiles', seam.main);
  group('retouchRegion', retouch_region.main);
  // Source pyramid: 2×2 reduction level by level, source tiles, denoise reduced from the full-size
  // result.
  group('downsample', downsample.main);
  // The final scale when the canonical layer is not a pyramid level: by region ≡ whole layer, at
  // most 1 level from the Dart reference.
  group('scaleLevel', scale_level.main);
  // The source layer: yielding between tiles ≡ not yielding, and uploading in tiles at m = 0 ≡ one
  // upload. Impeller uploads in tiles by default.
  group('sourceYield', source_yield.main);
  group('sourceTiling', source_tiling.main);
  group('denoiseFromFull', denoise_from_full.main);
}

void _mask() {
  group('tint', mask_tint.main);
  group('effect', mask_effect.main);
  // The mask fold in local_apply: fold ≡ definition, grouping, tiles with a zero mask are skipped.
  group('fold', mask_fold.main);
  group('hintTiles', mask_hint_tiles.main);
  // Edge refinement: the three passes step by step against the Dart reference, tile ≡ whole layer.
  group('edgeRefine', edge_refine.main);
  group('autoMaskDoc', auto_mask_doc.main);
  // The history restore pass: fold, mix and quantization, pixel by pixel against the Dart
  // reference.
  group('historyApply', history_apply_reference.main);
  // The picture that sampling reads: the average of a small block ≡ the average of those pixels in
  // the whole layer, and a sample right after a render uses the cache.
  group('developedSample', developed_sample.main);
  // Color range: the mask pixel by pixel against a Dart reference written from the definition,
  // combined with other components, with an effect, per tile, and without a picked color.
  group('colorRange', color_range_fold.main);
}

void main() {
  final wanted = _suite.isEmpty ? _groups.keys.toSet() : _suite.split(',').map((s) => s.trim()).toSet();
  final unknown = wanted.difference(_groups.keys.toSet());
  if (unknown.isNotEmpty) {
    throw ArgumentError('unknown groups in SUITE: ${unknown.join(', ')} (available: ${_groups.keys.join(', ')})');
  }
  for (final e in _groups.entries) {
    if (wanted.contains(e.key)) group(e.key, e.value);
  }
}
