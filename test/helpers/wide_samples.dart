import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';

/// Largest value a wide-range image can store (TOP in `core/wide.frag`).
final double kWideTop = 1.055 * math.pow(16, 1 / 2.4) - 0.055;

SourceInfo wideSourceOf(int w, int h) =>
    SourceInfo(w, h, orientation: const SourceOrientation.libraw(0), decoder: const SourceDecoder.wide('0.22.0'));

/// Bytes of a wide-range image. [at] gives the three encoded values of pixel (x, y), where 1 is
/// white.
Uint8List wideBytes(int w, int h, (double, double, double) Function(int x, int y) at) {
  final out = Uint8List(w * h * 8)..fillRange(0, w * h * 8, 255);
  for (var y = 0, o = 0; y < h; y++) {
    for (var x = 0; x < w; x++, o += 8) {
      final (r, g, b) = at(x, y);
      for (final (i, v) in [r, g, b].indexed) {
        final q = (v.clamp(0.0, kWideTop) * 65535 / kWideTop).round();
        out[o + i] = q >> 8;
        out[o + 4 + i] = q & 255;
      }
    }
  }
  return out;
}

/// Converts the 8-bit [rgba] to a wide-range image, multiplying every encoded value by [gain].
Uint8List widened(Uint8List rgba, int w, int h, {double gain = 1}) => wideBytes(w, h, (x, y) {
  final i = (y * w + x) * 4;
  return (rgba[i] / 255 * gain, rgba[i + 1] / 255 * gain, rgba[i + 2] / 255 * gain);
});

/// Reads the encoded value of channel c of pixel (x, y) from the bytes of a wide-range image.
double Function(int x, int y, int c) wideReader(Uint8List bytes, int w) => (x, y, c) {
  final o = (y * w + x) * 8 + c;
  return (bytes[o] * 256 + bytes[o + 4]) * kWideTop / 65535;
};

Future<Uint8List> bytesOf(ui.Image image) async =>
    (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

CanonicalSource wideSource(Uint8List bytes, int w, int h) =>
    CanonicalSource.fromPixels(SourcePixels.copyOf(bytes, w, h, wide: true), wideSourceOf(w, h));

/// Mimics an open wide-range photo: the 8-bit image shown in the UI, with the full-size pixels and
/// the wide pyramid level [level] attached.
Future<ui.Image> wideShown(ShaderRegistry shaders, Uint8List bytes, int w, int h, {int level = 0}) async {
  final pixels = SourcePixels.copyOf(bytes, w, h, wide: true);
  final image = await narrowImage(shaders, pixels.level = await pyramidLevelFromPixels(shaders, pixels, level));
  SourcePixels.attach(image, pixels);
  return image;
}

/// Returns [doc] on a wide-range photo.
EditDocument onWide(EditDocument doc) => doc.copyWith(source: wideSourceOf(doc.source.width, doc.source.height));
