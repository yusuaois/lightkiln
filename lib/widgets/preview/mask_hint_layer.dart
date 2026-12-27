import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/vec.dart';
import '../../render/hi_res/hi_res_tiles.dart';
import '../../render/tiles/tile_id.dart';
import '../../state/providers.dart';
import '../develop/sections/local/mask_tint.dart';

/// Draws the mask hint of [viewportRenderProvider] in translucent red ([kMaskTintFilter]), above
/// the tiles and below the traces.
///
/// The whole image (`maskBase`, `liveMask` during a stroke) fills the picture, with tiles on top
/// (`maskTiles`, replaced by `liveMaskTiles` where the stroke changed them).
///
/// Every pixel comes from **a single image**, because translucent overlaps would be darker: fine
/// tiles are drawn first, and coarser ones and the whole image are clipped to the rest. Two levels
/// can be present while the level changes. Clips and images are not antialiased, or boundaries
/// between pixels would show as light seams.
///
/// Owns no images: `ViewportRenderNotifier` disposes them after the frame.
class MaskHintLayer extends ConsumerWidget {
  final Size displaySize;
  const MaskHintLayer({super.key, required this.displaySize});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(
      viewportRenderProvider.select((s) => (s.maskLocal, s.maskBase, s.maskTiles, s.liveMask, s.liveMaskTiles)),
    );
    final (local, base, tiles, liveBase, liveTiles) = s;
    if (local == null || (base == null && tiles.isEmpty && liveBase == null && liveTiles.isEmpty)) {
      return const SizedBox.shrink();
    }
    final doc = ref.read(debouncedDocumentProvider);
    if (doc == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: SizedBox.expand(
        child: CustomPaint(
          painter: MaskHintPainter(
            base: liveBase ?? base,
            tiles: {...tiles, ...liveTiles},
            outputSize: doc.chain.outputSize,
            displaySize: displaySize,
            pixels: ref.watch(pixelZoomProvider),
          ),
        ),
      ),
    );
  }
}

/// Painter of [MaskHintLayer]. Public for tests.
class MaskHintPainter extends CustomPainter {
  final ui.Image? base;
  final Map<TileId, ui.Image> tiles;
  final Size2i outputSize;
  final Size displaySize;

  /// See [pixelZoomProvider].
  final bool pixels;

  const MaskHintPainter({
    required this.base,
    required this.tiles,
    required this.outputSize,
    required this.displaySize,
    this.pixels = false,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final full = Size(outputSize.width.toDouble(), outputSize.height.toDouble());
    Paint tint(FilterQuality q) => Paint()
      ..filterQuality = q
      ..colorFilter = kMaskTintFilter
      ..isAntiAlias = false;
    final smooth = tint(FilterQuality.low), nearest = tint(FilterQuality.none);
    // Fine levels (small LOD) first: coarser ones and the whole image are clipped to the rest.
    final ids = tiles.keys.toList()..sort((a, b) => a.lod.compareTo(b.lod));
    final layers = <int, TileLayer>{};
    final drawn = <Rect>[];
    canvas.save();
    canvas.clipRect(Offset.zero & displaySize, doAntiAlias: false);
    void outsideDrawn() {
      for (final r in drawn) {
        canvas.clipRect(r, clipOp: ui.ClipOp.difference, doAntiAlias: false);
      }
    }

    for (final id in ids) {
      final img = tiles[id]!;
      final layer = layers[id.lod] ??= TileLayer.output(outputSize, id.lod);
      final dst = tileDisplayRect(layer: layer, id: id, fullOutSize: full, displaySize: displaySize);
      canvas.save();
      outsideDrawn();
      canvas.drawImageRect(img, Offset.zero & Size(img.width.toDouble(), img.height.toDouble()), dst, pixels && id.lod == 0 ? nearest : smooth);
      canvas.restore();
      drawn.add(dst);
    }
    final b = base;
    if (b != null) {
      canvas.save();
      outsideDrawn();
      final l0 = b.width == outputSize.width && b.height == outputSize.height;
      canvas.drawImageRect(
        b,
        Offset.zero & Size(b.width.toDouble(), b.height.toDouble()),
        Offset.zero & displaySize,
        pixels && l0 ? nearest : smooth,
      );
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant MaskHintPainter old) =>
      !identical(old.base, base) ||
      !_sameTiles(old.tiles, tiles) ||
      old.outputSize != outputSize ||
      old.displaySize != displaySize ||
      old.pixels != pixels;

  static bool _sameTiles(Map<TileId, ui.Image> a, Map<TileId, ui.Image> b) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (!identical(b[e.key], e.value)) return false;
    }
    return true;
  }
}
