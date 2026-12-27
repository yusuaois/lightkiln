import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Thrown when an image exceeds the maximum texture size.
///
/// The engine does not report this: `decodeImageFromPixels` shrinks the image, `Picture.toImage`
/// returns another size and `Picture.toImageSync` a black image. Check before allocating and let
/// the render or open fail instead of showing a wrong image.
class TextureTooLarge implements Exception {
  final int width;
  final int height;

  /// Probed maximum texture size, or null before the probe, when a returned size differed from the
  /// requested one.
  final int? maxSize;
  const TextureTooLarge(this.width, this.height, this.maxSize);

  @override
  String toString() =>
      'TextureTooLarge: $width×$height'
      '${maxSize == null ? '' : ', the maximum texture size of this device is $maxSize'}';
}

/// Maximum texture size of the GPU.
///
/// dart:ui has no query for it, so [probe] draws images one pixel high and reads back their last
/// pixel. The warmup calls it after the first frame.
abstract final class GpuLimits {
  /// Sizes to try, largest first. The first that reads back correctly wins.
  static const _candidates = [16384, 8192, 4096];

  /// Conservative value when none of them works.
  static const _floor = 2048;

  static int? _maxTextureSize;
  static Future<int>? _probing;

  /// Forces the maximum texture size in tests.
  @visibleForTesting
  static int? debugMaxTextureSize;

  /// Probed maximum texture size, or null before the probe.
  static int? get maxTextureSize => debugMaxTextureSize ?? _maxTextureSize;

  /// Probes once. Later calls return the same result.
  static Future<int> probe() => _probing ??= _probe().then((v) {
    debugPrint('[GpuLimits] largest texture: $v');
    return _maxTextureSize = v;
  });

  /// Throws [TextureTooLarge] when a [width]×[height] render target exceeds the limit.
  ///
  /// Before the probe, the limit is the largest of [_candidates].
  static void check(int width, int height) {
    if (!fits(width, height)) throw TextureTooLarge(width, height, maxTextureSize);
  }

  /// Whether [check] passes.
  static bool fits(int width, int height) => math.max(width, height) <= (maxTextureSize ?? _candidates.first);

  /// Returns [width]×[height] scaled down to fit in one texture, or unchanged when it fits.
  ///
  /// Use it when decoding photos: the Android engine would clamp each side separately and distort
  /// the photo.
  static Future<(int, int)> fitted(int width, int height) async {
    if (maxTextureSize == null && math.max(width, height) <= _candidates.last) return (width, height);
    return fit(width, height, maxTextureSize ?? await probe());
  }

  /// Returns [width]×[height] scaled down so that the long edge is at most [max].
  static (int, int) fit(int width, int height, int max) {
    final long = math.max(width, height);
    if (long <= max) return (width, height);
    int scaled(int v) => math.max(1, (v * max / long).round());
    return (scaled(width), scaled(height));
  }

  /// Probes if needed, then checks. Call it before allocating a render target above 4096.
  static Future<void> ensureFits(int width, int height) async {
    if (maxTextureSize == null && (width > _candidates.last || height > _candidates.last)) {
      await probe();
    }
    check(width, height);
  }

  static Future<int> _probe() async {
    for (final size in _candidates) {
      if (await _works(size)) return size;
    }
    return _floor;
  }

  /// Whether a [size]×1 image keeps its size and its last pixel can be read back.
  static Future<bool> _works(int size) async {
    try {
      final px = Uint8List(size * 4);
      for (var i = 3; i < px.length; i += 4) {
        px[i] = 255;
      }
      final last = (size - 1) * 4;
      px[last] = 201;
      px[last + 1] = 102;
      px[last + 2] = 51;
      final c = Completer<ui.Image>();
      ui.decodeImageFromPixels(px, size, 1, ui.PixelFormat.rgba8888, c.complete);
      final img = await c.future;
      try {
        if (img.width != size || img.height != 1) return false;
        final r = ui.PictureRecorder();
        ui.Canvas(r).drawImageRect(
          img,
          ui.Rect.fromLTWH(size - 1.0, 0, 1, 1),
          const ui.Rect.fromLTWH(0, 0, 1, 1),
          ui.Paint(),
        );
        final pic = r.endRecording();
        final ui.Image one;
        try {
          one = await pic.toImage(1, 1);
        } finally {
          pic.dispose();
        }
        try {
          final bd = await one.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (bd == null) return false;
          return bd.getUint8(0) == 201 && bd.getUint8(1) == 102 && bd.getUint8(2) == 51;
        } finally {
          one.dispose();
        }
      } finally {
        img.dispose();
      }
    } catch (_) {
      return false;
    }
  }
}

/// Returns [image], or disposes it and throws [TextureTooLarge] when the engine shrank it from the
/// requested [width]×[height].
ui.Image checkDecodedSize(ui.Image image, int width, int height) {
  if (image.width == width && image.height == height) return image;
  image.dispose();
  throw TextureTooLarge(width, height, GpuLimits.maxTextureSize);
}
