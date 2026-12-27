import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../core/models/rgb_curves.dart';

/// Bakes [curves] into a 256×5 RGBA texture, or returns null for the identity.
///
/// Rows: 0 master, 1 red, 2 green, 3 blue, 4 lightness.
Future<ui.Image?> bakeCurveTexture(RgbCurves curves) async {
  if (curves.isIdentity) return null;

  final master = curves.master.toLut(count: 256);
  final r = curves.red.toLut(count: 256);
  final g = curves.green.toLut(count: 256);
  final b = curves.blue.toLut(count: 256);
  final lum = curves.luminance.toLut(count: 256);

  final pixels = Uint8List(256 * 5 * 4); // w * h * rgba
  void writeRow(int row, Float32List lut) {
    for (int x = 0; x < 256; x++) {
      final idx = (row * 256 + x) * 4;
      final v = (lut[x] * 255).round().clamp(0, 255);
      pixels[idx] = v;
      pixels[idx + 1] = v;
      pixels[idx + 2] = v;
      pixels[idx + 3] = 255;
    }
  }

  writeRow(0, master);
  writeRow(1, r);
  writeRow(2, g);
  writeRow(3, b);
  writeRow(4, lum);

  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(pixels, 256, 5, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}
