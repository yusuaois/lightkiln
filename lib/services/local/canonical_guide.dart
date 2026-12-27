import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/geometry/raster_frame.dart';
import '../../core/geometry/vec.dart';
import '../../persistence/asset_store.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../state/providers.dart';

/// Guide for the subject mask (SAM) and smart select: the `retouched` tap of the render graph,
/// after the retouch layer and before develop, in canonical space, read back once.
///
/// A resulting raster has the frame of the guide, without any crop arithmetic.
class CanonicalGuide {
  final Uint8List rgba;
  final RasterFrame frame;

  /// Identity of the content: fingerprint of the nodes before the tap (source, denoise, retouch
  /// segments) and of the source.
  ///
  /// Geometry, develop and local adjustments do not change it, so the SAM embedding stays valid.
  final int signature;

  const CanonicalGuide(this.rgba, this.frame, this.signature);

  int get width => frame.width;
  int get height => frame.height;

  /// Screen point (output space, 0–1) → guide pixels (continuous). Null outside the domain of the
  /// geometry.
  static Vec2? seedToGuide(EditDocument doc, RasterFrame frame, ui.Offset outNorm) {
    final chain = doc.chain;
    final out = chain.outputSize;
    final c = chain.toCanonical(
      Vec2(outNorm.dx * out.width, outNorm.dy * out.height),
    );
    if (c == null) return null;
    return frame.toPixel(c);
  }

  /// Guide pixels → canonical space, for the seeds recorded in the provenance.
  Vec2 toCanonical(Vec2 px) => Vec2(
    frame.extent.left + px.x * frame.extent.width / frame.width,
    frame.extent.top + px.y * frame.extent.height / frame.height,
  );

  /// The guide of the current document and photo. Null without photo, document or shaders.
  static Future<CanonicalGuide?> render(
    WidgetRef ref,
    EditDocument doc,
    DocPurpose purpose,
  ) async {
    final shaders = ref.read(shaderRegistryProvider).value;
    final image = ref.read(imageNotifierProvider).value;
    if (shaders == null || image == null) return null;
    // When switching photos the document changes first and the image follows: a mismatch counts as
    // no image yet.
    if (image.path != ref.read(documentProvider).path) return null;
    final result = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: purpose,
        source: CanonicalSource(image.uiImage, doc.source),
      ),
    );
    try {
      final bd = await result.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (bd == null) return null;
      return CanonicalGuide(
        bd.buffer.asUint8List(),
        result.canonicalFrame!,
        Object.hash(
          Object.hashAll(result.manifest.nodes),
          result.manifest.sourceIdentity,
        ),
      );
    } finally {
      result.dispose();
    }
  }

  /// Soft mask (0–1) → raster component. The asset is addressed by content.
  RasterComponent toRaster(
    Float32List mask, {
    required RasterProvenance provenance,
  }) {
    final w = frame.width, h = frame.height;
    final px = Uint8List(w * h);
    for (var i = 0; i < w * h; i++) {
      final v = (mask[i] * 255.0).round();
      px[i] = v < 0 ? 0 : (v > 255 ? 255 : v);
    }
    final asset = MaskAsset(px, w, h);
    return RasterComponent(
      id: NodeId.generate(NodeId.component),
      asset: AssetRef(asset.id, w, h, px),
      frame: frame,
      provenance: provenance,
    );
  }
}
