// EXIF orientation of standard photos. `decodeJpgExif` reads only the EXIF segment and returns the
// value in the file, whereas `decodeJpg` applies the orientation to the pixels and clears the tag.
// The value is only recorded. C of a standard photo stays the grid decoded by
// `ui.instantiateImageCodec`, which is already upright for a JPEG.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/geometry/source_info.dart';
import 'package:lightkiln/services/image/image_loader.dart';

import 'fixtures/orientation/orientation_fixtures.dart';
import 'helpers/damage.dart';

Uint8List _bytes(String name) => base64Decode(orientationFixtures[name]!);

/// A JPEG with only the file header and one EXIF segment. [tiff] starts at the TIFF header
/// (`II*\0`).
Uint8List _jpegWith(List<int> tiff, {List<int> before = const []}) => Uint8List.fromList([
  0xFF, 0xD8, ...before, 0xFF, 0xE1, (tiff.length + 8) >> 8, (tiff.length + 8) & 0xFF, //
  ...'Exif'.codeUnits, 0, 0, ...tiff, 0xFF, 0xD9,
]);

/// A little-endian TIFF. The first directory, at byte 8, has only Orientation. The second follows
/// it and is empty.
Uint8List _tiff({required int orientation, required int firstNext, required int secondNext}) {
  final out = ByteData(32);
  out.setUint32(0, 0x002A4949, Endian.little);
  out.setUint32(4, 8, Endian.little);
  out.setUint16(8, 1, Endian.little);
  for (final (i, v) in [0x0112, 3, 1, 0, orientation, 0].indexed) {
    out.setUint16(10 + i * 2, v, Endian.little);
  }
  out.setUint32(22, firstNext, Endian.little);
  out.setUint16(26, 0, Endian.little);
  out.setUint32(28, secondNext, Endian.little);
  return out.buffer.asUint8List();
}

void main() {
  test('JPEG: reads EXIF orientation 1–8 as stored', () {
    for (var o = 1; o <= 8; o++) {
      final meta = ImageLoader.readExif(_bytes('o$o.jpg'));
      expect(meta, isNotNull, reason: 'o$o');
      expect(meta!.exifOrientation, o, reason: 'o$o');
      expect(meta.librawFlip, isNull);
    }
  });

  test('a JPEG without EXIF, PNG (eXIf) and WebP are not read (null, and the caller uses empty metadata)', () {
    expect(ImageLoader.readExif(_bytes('onone.jpg')), isNull);
    expect(ImageLoader.readExif(_bytes('o6.png')), isNull);
    expect(ImageLoader.readExif(_bytes('o6.webp')), isNull);
  });

  test('a cycle of EXIF directories is not followed, and the first directory is read as usual', () async {
    for (final (firstNext, secondNext) in [(26, 8), (26, 26), (8, 0), (26, 0), (0, 0), (9999, 0)]) {
      final jpeg = _jpegWith(_tiff(orientation: 6, firstNext: firstNext, secondNext: secondNext));
      final meta = await inTime(const Duration(seconds: 5), () => ImageLoader.readExif(jpeg));
      expect(meta?.exifOrientation, 6, reason: '$firstNext → $secondNext');
    }
  });

  test('EXIF is found after other segments, extra 0xFF bytes and an XMP APP1', () {
    final tiff = _tiff(orientation: 3, firstNext: 0, secondNext: 0);
    for (final before in const [
      [0xFF, 0xE0, 0, 4, 1, 2],
      [0xFF, 0xFF, 0xFF, 0xFE, 0, 3, 65],
      [0xFF, 0xE1, 0, 8, 0x68, 0x74, 0x74, 0x70, 0x3A, 0x2F],
      [0, 0, 0xFF, 0, 0xFF, 0xE2, 0, 2],
    ]) {
      expect(ImageLoader.readExif(_jpegWith(tiff, before: before))?.exifOrientation, 3, reason: '$before');
    }
  });

  test('reading EXIF from a damaged JPEG does not throw and returns only finite numbers', () async {
    final seeds = [for (var o = 1; o <= 8; o++) _bytes('o$o.jpg')];
    await inTime(const Duration(seconds: 20), () {
      debugPrint = (_, {wrapWidth}) {};
      final random = math.Random(1);
      for (var i = 0; i < 20000; i++) {
        final meta = ImageLoader.readExif(damaged(random, seeds[i % seeds.length]));
        if (meta == null) continue;
        for (final v in [meta.shutter, meta.aperture, meta.focalLength]) {
          if (!v.isFinite || v < 0) throw StateError('$i: $v');
        }
      }
    });
  });

  test('decodeFull: S0 is the decoded grid (upright size for a JPEG), and the source description follows the flutter-codec convention', () async {
    final dir = await Directory.systemTemp.createTemp('lightkiln_exif_');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}${Platform.pathSeparator}o6.jpg';
    await File(path).writeAsBytes(_bytes('o6.jpg'));
    final (image, meta) = await ImageLoader.decodeFull(path);
    // Stored as 48×32 with orientation 6, decoded as 32×48.
    expect((image.width, image.height), (32, 48));
    expect((meta.s0Width, meta.s0Height), (32, 48));
    expect(meta.exifOrientation, 6);
    expect(
      meta.standardSourceInfo(),
      const SourceInfo(
        32,
        48,
        orientation: SourceOrientation.flutterCodec(exif: 6),
        decoder: SourceDecoder('flutter'),
      ),
    );
    expect(meta.rawSourceInfo(librawVersion: '0.22.0', demosaic: Demosaic.ahd), isNull);
    image.dispose();
  });
}
