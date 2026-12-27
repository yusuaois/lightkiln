import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Builds ICC color profiles and small images that carry them.

typedef Curve = List<int>;

List<int> _u16(int v) => [v >> 8 & 0xFF, v & 0xFF];
List<int> _u32(int v) => [..._u16(v >> 16), ..._u16(v)];
List<int> _fixed(double v) => _u32((v * 65536).round());

/// Parametric curve, [kind] 0–4.
Curve para(int kind, List<double> p) => [...'para'.codeUnits, ..._u32(0), ..._u16(kind), 0, 0, ...p.expand(_fixed)];

/// Curve with a single gamma value.
Curve gamma(double g) => [...'curv'.codeUnits, ..._u32(0), ..._u32(1), ..._u16((g * 256).round()), 0, 0];

/// Table curve with [count] entries, where [f] maps 0–1 to 0–1.
Curve table(int count, double Function(double) f) => [
  ...'curv'.codeUnits, ..._u32(0), ..._u32(count), //
  for (var i = 0; i < count; i++) ..._u16((f(i / (count - 1)) * 65535).round()),
  if (count.isOdd) ...[0, 0],
];

final srgbCurve = para(3, [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045]);

const srgbPrimaries = [0.43607, 0.22249, 0.01392, 0.38515, 0.71687, 0.09708, 0.14307, 0.06061, 0.71410];
const p3Primaries = [0.51512, 0.24120, -0.00105, 0.29198, 0.69225, 0.04189, 0.15710, 0.06657, 0.78407];
const adobePrimaries = [0.60974, 0.31111, 0.01947, 0.20528, 0.62567, 0.06087, 0.14919, 0.06322, 0.74457];
const proPhotoPrimaries = [0.79767, 0.28804, 0.0, 0.13519, 0.71188, 0.0, 0.03134, 0.00009, 0.82491];

/// A profile. [primaries] are the XYZ values of red, green and blue (D50).
Uint8List icc(
  List<double> primaries,
  Curve curve, {
  String space = 'RGB ',
  String connection = 'XYZ ',
  Map<String, List<int>> more = const {},
}) {
  final tags = <String, List<int>>{
    if (space == 'RGB ')
      for (var c = 0; c < 3; c++) ...{
        '${'rgb'[c]}XYZ': [...'XYZ '.codeUnits, ..._u32(0), ...primaries.sublist(c * 3, c * 3 + 3).expand(_fixed)],
        '${'rgb'[c]}TRC': curve,
      },
    if (space == 'GRAY') 'kTRC': curve,
    ...more,
  };
  final table = <int>[], body = <int>[];
  for (final MapEntry(:key, :value) in tags.entries) {
    table.addAll([...key.codeUnits, ..._u32(132 + 12 * tags.length + body.length), ..._u32(value.length)]);
    body.addAll(value);
  }
  final size = 132 + table.length + body.length;
  return Uint8List.fromList([
    ..._u32(size), ..._u32(0), ..._u32(0x04200000), ...'mntr'.codeUnits, ...space.codeUnits, //
    ...connection.codeUnits, ...List.filled(12, 0), ...'acsp'.codeUnits, ...List.filled(28, 0),
    ..._fixed(0.9642), ..._fixed(1), ..._fixed(0.8249), ...List.filled(48, 0),
    ..._u32(tags.length), ...table, ...body,
  ]);
}

final p3 = icc(p3Primaries, srgbCurve);
final adobe = icc(adobePrimaries, gamma(2.19921875));
final proPhoto = icc(proPhotoPrimaries, gamma(1.8));
final srgb = icc(srgbPrimaries, srgbCurve);

/// One row of colors. Each entry of [colors] has 3 values, or 4 with alpha, and covers [width]×8
/// pixels.
img.Image swatches(List<List<int>> colors, {int width = 8}) {
  final image = img.Image(width: width * colors.length, height: 8, numChannels: colors.first.length);
  for (final p in image) {
    p.setAll(colors[p.x ~/ width]);
  }
  return image;
}

extension on img.Pixel {
  void setAll(List<int> v) => setRgba(v[0], v[1], v[2], v.length > 3 ? v[3] : 255);
}

Uint8List png(img.Image image, [Uint8List? icc]) => img.encodePng(_with(image, icc), filter: img.PngFilter.none);

/// JPEG without chroma subsampling. The profile goes into APP2, split into as many segments as
/// [order] has entries and written in that order (segment numbers start at 1).
Uint8List jpeg(img.Image image, [Uint8List? icc, List<int> order = const [1], int? count]) {
  final plain = img.encodeJpg(_with(image, null), quality: 100, chroma: img.JpegChroma.yuv444);
  return Uint8List.fromList([...plain.take(2), if (icc != null) ...app2(icc, order, count), ...plain.skip(2)]);
}

/// Builds an EXIF segment (APP1) with only [colorSpace] and the interoperability index [interop],
/// leaving out what is null.
List<int> exifColor({int? colorSpace, String? interop, Endian endian = Endian.little}) {
  final entries = (colorSpace == null ? 0 : 1) + (interop == null ? 0 : 1);
  const exifAt = 26;
  final interopAt = exifAt + 2 + 12 * entries + 4;
  final out = ByteData(interopAt + 18);
  var at = 0;
  void entry(int tag, int type, int count) {
    out.setUint16(at, tag, endian);
    out.setUint16(at + 2, type, endian);
    out.setUint32(at + 4, count, endian);
    at += 12;
  }

  out.setUint16(0, endian == Endian.little ? 0x4949 : 0x4D4D);
  out.setUint16(2, 42, endian);
  out.setUint32(4, 8, endian);
  out.setUint16(8, 1, endian);
  at = 10;
  entry(0x8769, 4, 1);
  out.setUint32(at - 4, exifAt, endian);
  out.setUint16(exifAt, entries, endian);
  at = exifAt + 2;
  if (colorSpace != null) {
    entry(0xA001, 3, 1);
    out.setUint16(at - 4, colorSpace, endian);
  }
  if (interop != null) {
    entry(0xA005, 4, 1);
    out.setUint32(at - 4, interopAt, endian);
    out.setUint16(interopAt, 1, endian);
    at = interopAt + 2;
    entry(1, 2, 4);
    out.buffer.asUint8List().setAll(at - 4, interop.codeUnits.take(3));
  }
  final block = out.buffer.asUint8List();
  return [0xFF, 0xE1, ..._u16(8 + block.length), ...'Exif'.codeUnits, 0, 0, ...block];
}

/// Inserts [segments] at the start of the JPEG [file].
Uint8List withSegments(Uint8List file, List<int> segments) =>
    Uint8List.fromList([...file.take(2), ...segments, ...file.skip(2)]);

List<int> app2(Uint8List icc, [List<int> order = const [1], int? count]) {
  final parts = count ?? order.length;
  final step = (icc.length / parts).ceil();
  return [
    for (final n in order) ...[
      0xFF, 0xE2, ..._u16(16 + icc.skip((n - 1) * step).take(step).length), //
      ...'ICC_PROFILE'.codeUnits, 0, n, parts, ...icc.skip((n - 1) * step).take(step),
    ],
  ];
}

/// Uncompressed 8-bit TIFF.
Uint8List tiff(img.Image image, [Uint8List? icc, Endian endian = Endian.little]) {
  final n = image.numChannels;
  final pixels = image.getBytes();
  final tags = [
    (256, 4, 1, image.width), (257, 4, 1, image.height), (258, 3, n, -1), (259, 3, 1, 1), //
    (262, 3, 1, n == 1 ? 1 : 2), (273, 4, 1, -2), (277, 3, 1, n), (278, 4, 1, image.height),
    (279, 4, 1, pixels.length), if (icc != null) (34675, 7, icc.length, -3),
  ];
  final end = 8 + 2 + 12 * tags.length + 4;
  final iccAt = end + 8, pixelsAt = iccAt + (icc?.length ?? 0);
  final out = ByteData(pixelsAt + pixels.length);
  out.setUint16(0, endian == Endian.little ? 0x4949 : 0x4D4D);
  out.setUint16(2, 42, endian);
  out.setUint32(4, 8, endian);
  out.setUint16(8, tags.length, endian);
  for (final (i, (tag, type, count, value)) in tags.indexed) {
    final at = 10 + i * 12;
    out.setUint16(at, tag, endian);
    out.setUint16(at + 2, type, endian);
    out.setUint32(at + 4, count, endian);
    final v = switch (value) {
      -1 => count == 1 ? 8 : end,
      -2 => pixelsAt,
      -3 => iccAt,
      _ => value,
    };
    type == 3 && count == 1 ? out.setUint16(at + 8, v, endian) : out.setUint32(at + 8, v, endian);
  }
  for (var i = 0; i < 4; i++) {
    out.setUint16(end + i * 2, 8, endian);
  }
  return out.buffer.asUint8List()
    ..setAll(iccAt, icc ?? const [])
    ..setAll(pixelsAt, pixels);
}

/// Lossless WebP.
Uint8List webp(img.Image image, [Uint8List? icc]) {
  final plain = img.encodeWebP(_with(image, null));
  if (icc == null) return plain;
  List<int> le(int v, int bytes) => [for (var i = 0; i < bytes; i++) v >> (8 * i) & 0xFF];
  final chunks = [
    ...'VP8X'.codeUnits, ...le(10, 4), 0x20, 0, 0, 0, ...le(image.width - 1, 3), ...le(image.height - 1, 3), //
    ...'ICCP'.codeUnits, ...le(icc.length, 4), ...icc, if (icc.length.isOdd) 0,
    ...plain.skip(12),
  ];
  return Uint8List.fromList([...'RIFF'.codeUnits, ...le(chunks.length + 4, 4), ...'WEBP'.codeUnits, ...chunks]);
}

img.Image _with(img.Image image, Uint8List? icc) =>
    image.clone()..iccProfile = icc == null ? null : img.IccProfile('icc', img.IccProfileCompression.none, icc);
