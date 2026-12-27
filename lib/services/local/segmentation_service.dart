import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../state/providers.dart';
import '../debug/task_log.dart';
import 'canonical_guide.dart';
import 'sam_session.dart';

/// Result of [SegmentationService.compute].
enum SegmentationResult {
  ok,

  /// The model is not loaded: file or runtime missing.
  modelUnavailable,

  /// The point is outside the domain of the geometry: folded barrel distortion, or beyond the
  /// horizon of the perspective.
  seedOutside,

  /// The photo changed during the computation, and the result was not written.
  photoChanged,

  /// Any other failure in rendering or inference. The log has the reason.
  failed,
}

class SegmentationService {
  /// Seeds of this round of SAM clicks (canonical coordinates, 1 = positive, −1 = negative),
  /// written to the provenance of the raster component.
  ///
  /// In step with the points in [SamSession]: starts over when the session has only one.
  static final _seeds = <(double, double, int)>[];

  /// Segments the subject with SAM and writes the result as raster component of local adjustment
  /// [localId].
  ///
  /// The guide is [DocPurpose.samGuide] (`retouched`, canonical space, long edge ≤ 1024). [seed] is
  /// in normalized output space. Writes only to the photo that was current at the start: synced
  /// photos have local adjustments with the same ids.
  static Future<SegmentationResult> compute(
    WidgetRef ref, {
    required NodeId localId,
    required ui.Offset seed,
    bool invert = false,
    bool negative = false,
  }) async {
    final DocumentState(:path, :doc) = ref.read(documentProvider);
    if (doc == null) return SegmentationResult.failed;
    final log = TaskLog('[Segmentation]', 'point ${SamSession.instance.pointCount + 1}${negative ? ', negative' : ''}')
      ..stage('load');
    if (!await SamSession.instance.ensureLoaded()) {
      log.failed('the model is not available');
      return SegmentationResult.modelUnavailable;
    }
    try {
      if (ref.read(documentProvider).path != path) {
        log.cancelled();
        return SegmentationResult.photoChanged;
      }
      log.stage('render');
      final guide = await CanonicalGuide.render(ref, doc, DocPurpose.samGuide);
      if (guide == null) {
        log.failed('there is no picture yet');
        return SegmentationResult.failed;
      }
      final px = CanonicalGuide.seedToGuide(doc, guide.frame, seed);
      if (px == null) {
        log.failed('the point is outside of the photo');
        return SegmentationResult.seedOutside;
      }

      log.stage('encode');
      await SamSession.instance.ensureEmbedding(
        guide: guide.rgba,
        gw: guide.width,
        gh: guide.height,
        signature: Object.hash(guide.signature, guide.width, guide.height),
      );
      log.stage('decode');
      final mask = await SamSession.instance.decode(
        ui.Offset(px.x / guide.width, px.y / guide.height),
        negative: negative,
      );
      if (mask == null) {
        log.failed('no result');
        return SegmentationResult.failed;
      }

      if (SamSession.instance.pointCount <= 1) _seeds.clear();
      final c = guide.toCanonical(px);
      _seeds.add((c.x, c.y, negative ? -1 : 1));

      _featherBox(
        mask,
        guide.width,
        guide.height,
        (guide.width * 0.0015).round().clamp(1, 3),
      );
      if (invert) {
        for (var i = 0; i < mask.length; i++) {
          mask[i] = 1.0 - mask[i];
        }
      }
      final raster = guide.toRaster(
        mask,
        provenance: RasterProvenance(
          producer: 'sam',
          model: 'edge_sam_3x',
          seeds: List.of(_seeds),
          guideTap: 'retouched',
          guideMaxEdge: 1024,
        ),
      );
      final result = write(ref, path, localId, raster);
      if (result == SegmentationResult.ok) {
        log.detail = '${guide.width}x${guide.height}';
        log.done();
      } else {
        log.cancelled();
      }
      return result;
    } catch (e, st) {
      log.failed(e, st);
      return SegmentationResult.failed;
    }
  }

  /// Writes to [path], but only while it is the current photo.
  @visibleForTesting
  static SegmentationResult write(WidgetRef ref, String? path, NodeId localId, RasterComponent raster) {
    if (ref.read(documentProvider).path != path) return SegmentationResult.photoChanged;
    LocalAdjustmentActions(ref).setRaster(localId, raster);
    return SegmentationResult.ok;
  }

  static void _featherBox(Float32List m, int w, int h, int r) {
    if (r < 1) return;
    final win = 2 * r + 1;
    final tmp = Float32List(w * h);
    for (int y = 0; y < h; y++) {
      final base = y * w;
      double sum = 0;
      for (int k = -r; k <= r; k++) {
        sum += m[base + (k < 0 ? 0 : (k >= w ? w - 1 : k))];
      }
      for (int x = 0; x < w; x++) {
        tmp[base + x] = sum / win;
        final ai = x + r + 1 >= w ? w - 1 : x + r + 1;
        final ri = x - r < 0 ? 0 : x - r;
        sum += m[base + ai] - m[base + ri];
      }
    }
    for (int x = 0; x < w; x++) {
      double sum = 0;
      for (int k = -r; k <= r; k++) {
        sum += tmp[(k < 0 ? 0 : (k >= h ? h - 1 : k)) * w + x];
      }
      for (int y = 0; y < h; y++) {
        m[y * w + x] = sum / win;
        final ai = y + r + 1 >= h ? h - 1 : y + r + 1;
        final ri = y - r < 0 ? 0 : y - r;
        sum += tmp[ai * w + x] - tmp[ri * w + x];
      }
    }
  }
}
