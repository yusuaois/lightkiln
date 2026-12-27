import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/preview_zoom.dart';
import '../document/document_state.dart';
import '../interaction_state.dart';

/// Logical size of the picture in the preview after BoxFit.contain.
///
/// Written by `preview_area` during layout, in a microtask because providers must not change during
/// build. `ViewportRenderNotifier` picks the level from it (`ViewTransform.displayLod`).
class HiResDisplaySizeNotifier extends Notifier<Size?> {
  @override
  Size? build() => null;
  void set(Size? v) => state = v;
}

final hiResDisplaySizeProvider =
    NotifierProvider<HiResDisplaySizeNotifier, Size?>(
      HiResDisplaySizeNotifier.new,
    );

/// Logical size of the preview viewport (InteractiveViewer), written by `preview_area` together
/// with [hiResDisplaySizeProvider].
///
/// `ViewportRenderNotifier` uses it with `viewportTransformProvider` to find the visible tiles.
/// While null, the whole image counts as visible.
class HiResViewportSizeNotifier extends Notifier<Size?> {
  @override
  Size? build() => null;
  void set(Size? v) => state = v;
}

final hiResViewportSizeProvider =
    NotifierProvider<HiResViewportSizeNotifier, Size?>(
      HiResViewportSizeNotifier.new,
    );

/// Whether the zoom shows single pixels of the photo ([isPixelZoom]).
///
/// Images with one pixel per output pixel (tiles, mask tiles and whole images at L0) are then drawn
/// nearest-neighbor; coarser ones stay smooth. Changes only at the threshold, so the display layer
/// does not rebuild while zooming. Always false at fit, where a small crop can already be above the
/// threshold.
final pixelZoomProvider = Provider<bool>((ref) {
  final display = ref.watch(hiResDisplaySizeProvider);
  final output = ref.watch(debouncedDocumentProvider.select((d) => d?.chain.sizeOf(GeoSpace.output)));
  final zoom = ref.watch(zoomScaleProvider);
  if (display == null || output == null || zoom <= kFitZoomTolerance) return false;
  final ratio = PreviewFrame(
    viewport: display,
    display: display,
    output: output,
    dpr: ui.PlatformDispatcher.instance.views.first.devicePixelRatio,
  ).ratioOf(zoom);
  return ratio != null && isPixelZoom(ratio);
});
