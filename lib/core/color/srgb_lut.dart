import 'dart:math' as math;
import 'dart:typed_data';

/// Lookup table from 16-bit linear light to 8-bit sRGB.
final Uint8List srgbLut16To8 = _build();

/// Encodes linear light as sRGB, both 0–1.
double srgbEncode(double l) => l <= 0.0031308 ? l * 12.92 : 1.055 * math.pow(l, 1.0 / 2.4) - 0.055;

Uint8List _build() {
  final lut = Uint8List(65536);
  for (int i = 0; i < 65536; i++) {
    lut[i] = (srgbEncode(i / 65535.0).clamp(0.0, 1.0) * 255.0).round();
  }
  return lut;
}
