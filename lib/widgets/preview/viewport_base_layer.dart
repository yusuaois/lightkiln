import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// Base layer of the main preview: draws the whole image of [viewportRenderProvider]
/// (`ViewportRenderState.base`).
///
/// `ViewportRenderNotifier` renders base, tiles and prefetch; this widget only tells it whether the
/// main preview is on screen. Until the first image it stays empty, without an animation: that
/// would make the raster thread encode the whole UI every frame and delay the first render.
class ViewportBaseLayer extends ConsumerStatefulWidget {
  const ViewportBaseLayer({super.key});

  @override
  ConsumerState<ViewportBaseLayer> createState() => _ViewportBaseLayerState();

  /// For performance scripts: replaces the filter used to draw the base. The default is
  /// `FilterQuality.medium` of `RawImage`, which needs mipmaps when reduced. **Changes the
  /// picture**, so use it for measurements only.
  static FilterQuality? debugFilterQuality;
}

class _ViewportBaseLayerState extends ConsumerState<ViewportBaseLayer> {
  late final ViewportRenderNotifier _notifier = ref.read(viewportRenderProvider.notifier);

  /// Whether [ViewportRenderNotifier.attachBase] was called. Only then dispose detaches.
  bool _attached = false;

  @override
  void initState() {
    super.initState();
    final n = _notifier; // Fetched now, because ref.read is not allowed in the microtask or in dispose.
    // Providers must not change during build, so wait until after this frame. When unmounted before
    // that, do not attach; dispose must not detach either, or it would detach another
    // ViewportBaseLayer.
    Future.microtask(() {
      if (!mounted) return;
      n.attachBase();
      _attached = true;
    });
  }

  @override
  void dispose() {
    if (_attached) {
      final n = _notifier;
      Future.microtask(n.detachBase);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // During a stroke without tiles, show the live image.
    final base = ref.watch(viewportRenderProvider.select((s) => s.liveBase ?? s.base));
    if (base == null) return const SizedBox.expand();
    final out = ref.read(debouncedDocumentProvider)?.chain.outputSize;
    final pixels = ref.watch(pixelZoomProvider) && base.width == out?.width && base.height == out?.height;
    final q = ViewportBaseLayer.debugFilterQuality ?? (pixels ? FilterQuality.none : FilterQuality.medium);
    return SizedBox.expand(child: RawImage(image: base, fit: BoxFit.fill, filterQuality: q));
  }
}
