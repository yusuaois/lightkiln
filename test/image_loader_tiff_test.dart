// TIFF falls back to package:image on Android, where Flutter cannot decode it (`Invalid image
// data`). Flutter on Windows decodes TIFF without applying the EXIF orientation.
// debugDefaultTargetPlatformOverride sends flutter_tester down the Android path. The orientation
// fixtures (stored as 48×32: top left red, top right green, bottom left blue, bottom right white,
// orientation 1–8) must come out unrotated and, on Windows, byte-identical to Flutter's own result.
//
// On a device: flutter run test/image_loader_tiff_test.dart -d <device>. No override is needed
// there, it takes the real Android path.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:lightkiln/services/image/image_loader.dart';

import 'fixtures/orientation/orientation_fixtures.dart';
import 'helpers/damage.dart';

const _w = 48, _h = 32;

Uint8List _bytes(String name) => base64Decode(orientationFixtures[name]!);

Future<Uint8List> _rgba(ui.Image image) async => (await image.toByteData(
  format: ui.ImageByteFormat.rawRgba,
))!.buffer.asUint8List();

/// Returns "width x height:colors at the centers of the four quadrants".
Future<String> _layout(ui.Image image) async {
  final px = await _rgba(image);
  final w = image.width, h = image.height;
  const palette = {
    'R': [255, 0, 0],
    'G': [0, 255, 0],
    'B': [0, 0, 255],
    'W': [255, 255, 255],
  };
  String at(int fx, int fy) {
    final i = ((h * fy ~/ 4) * w + w * fx ~/ 4) * 4;
    for (final e in palette.entries) {
      if ((px[i] - e.value[0]).abs() < 40 &&
          (px[i + 1] - e.value[1]).abs() < 40 &&
          (px[i + 2] - e.value[2]).abs() < 40) {
        return e.key;
      }
    }
    return '?';
  }

  return '${w}x$h:${at(1, 1)}${at(3, 1)}${at(1, 3)}${at(3, 3)}';
}

/// A little-endian TIFF: one directory followed by its only strip [strip]. [tags] are (tag, value)
/// pairs, and [next] is the offset of the next directory.
Uint8List _tiff(List<(int, int)> tags, Uint8List strip, {int next = 0}) {
  final all = [...tags, (273, 0), (279, strip.length)]..sort((a, b) => a.$1.compareTo(b.$1));
  final head = 8 + 2 + 12 * all.length + 4;
  final out = ByteData(head);
  out.setUint32(0, 0x002A4949, Endian.little);
  out.setUint32(4, 8, Endian.little);
  out.setUint16(8, all.length, Endian.little);
  for (final (i, (tag, value)) in all.indexed) {
    out.setUint16(10 + i * 12, tag, Endian.little);
    out.setUint16(12 + i * 12, 4, Endian.little);
    out.setUint32(14 + i * 12, 1, Endian.little);
    out.setUint32(18 + i * 12, tag == 273 ? head : value, Endian.little);
  }
  out.setUint32(head - 4, next, Endian.little);
  return Uint8List.fromList([...out.buffer.asUint8List(), ...strip]);
}

/// 8-bit RGB.
List<(int, int)> _rgb(int width, int height, {int compression = 1, int samples = 3, int? rows}) => [
  (256, width), (257, height), (258, 8), (259, compression), (262, 2), (277, samples), //
  (278, rows ?? height),
];

/// Decodes on "Android": the platform override lasts only for this call. [fallbacks] is how often
/// package:image should be used, because on Windows both paths give the same pixels and the result
/// does not tell which one ran.
Future<T> _onAndroid<T>(Future<T> Function() body, {int fallbacks = 1}) async {
  final before = ImageLoader.debugTiffFallbackCount;
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  try {
    return await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
    expect(ImageLoader.debugTiffFallbackCount - before, fallbacks);
  }
}

void main() {
  const unrotated = '${_w}x$_h:RGBW';
  final tiffs = ['onone.tif', for (var o = 1; o <= 8; o++) 'o$o.tif'];

  test('recognizes the TIFF header', () {
    for (final name in tiffs) {
      expect(ImageLoader.isTiff(_bytes(name)), isTrue, reason: name);
    }
    for (final name in ['o1.jpg', 'o1.png', 'o1.webp', 'onone.bmp']) {
      expect(ImageLoader.isTiff(_bytes(name)), isFalse, reason: name);
    }
  });

  for (final name in tiffs) {
    test('Android: $name is decoded by package:image without applying the orientation', () async {
      final image = await _onAndroid(
        () => ImageLoader.decodeBytes(_bytes(name)),
      );
      expect(await _layout(image), unrotated);

      // flutter_tester on Windows can decode TIFF itself. Both paths must be byte-identical.
      if (Platform.isWindows) {
        final codec = await ui.instantiateImageCodec(_bytes(name));
        final flutter = (await codec.getNextFrame()).image;
        expect((image.width, image.height), (flutter.width, flutter.height));
        expect(await _rgba(image), await _rgba(flutter));
        flutter.dispose();
      }
      image.dispose();
    });
  }

  test('Android: reading a file at full size and as a thumbnail also uses package:image', () async {
    final dir = await Directory.systemTemp.createTemp('lightkiln_tiff_');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}${Platform.pathSeparator}o6.tif';
    await File(path).writeAsBytes(_bytes('o6.tif'));

    final (full, meta) = await _onAndroid(() => ImageLoader.decodeFull(path));
    expect(await _layout(full), unrotated);
    // The orientation of a TIFF is not read from EXIF. S0 is the decoded grid, not turned upright.
    expect(meta.exifOrientation, isNull);
    expect((meta.s0Width, meta.s0Height), (full.width, full.height));
    full.dispose();

    final thumb = await _onAndroid(
      () => ImageLoader.decodeThumbnail(path, maxEdge: 24),
    );
    expect(await _layout(thumb), '24x16:RGBW');
    thumb.dispose();
  });

  test('Android: a 16-bit TIFF becomes 8-bit', () async {
    final src = img.Image(
      width: 4,
      height: 2,
      format: img.Format.uint16,
      numChannels: 3,
    );
    for (var x = 0; x < 4; x++) {
      src.setPixelRgb(x, 0, 65535, 32768, 0);
      src.setPixelRgb(x, 1, 0, 4096, 65535);
    }
    final bytes = img.encodeTiff(src);
    final image = await _onAndroid(() => ImageLoader.decodeBytes(bytes));
    expect((image.width, image.height), (4, 2));
    final px = await _rgba(image);
    expect(px.sublist(0, 4), [255, 128, 0, 255]);
    expect(px.sublist(16, 20), [0, 16, 255, 255]);
    image.dispose();
  });

  group('Android: damaged TIFF', () {
    final strip = Uint8List.fromList([for (var i = 0; i < 4 * 2 * 3; i++) i * 10]);
    Future<ui.Image> decode(Uint8List bytes) =>
        _onAndroid(() => ImageLoader.decodeBytes(bytes)).timeout(const Duration(seconds: 5));

    test('directories in a cycle or outside the file: the first page is read as usual', () async {
      for (final next in [0, 8, 10, 99999]) {
        final image = await decode(_tiff(_rgb(4, 2), strip, next: next));
        expect((image.width, image.height), (4, 2), reason: '$next');
        expect((await _rgba(image)).sublist(0, 8), [0, 10, 20, 255, 30, 40, 50, 255], reason: '$next');
        image.dispose();
      }
    });

    test('more rows per strip than the image has: read as one strip', () async {
      for (final rows in [2, 3, 65535, 0xFFFFFFF0, 0xFFFFFFFF]) {
        final image = await decode(_tiff(_rgb(4, 2, rows: rows), strip));
        expect((await _rgba(image)).sublist(0, 4), [0, 10, 20, 255], reason: '$rows');
        image.dispose();
      }
    });

    test('absurd size or channel count: reported as unreadable, without allocating for it', () async {
      for (final tags in [
        _rgb(100000, 100000),
        _rgb(0xFFFFFFFF, 0xFFFFFFFF),
        _rgb(0x7FFFFFFF, 1),
        _rgb(4, 0x40000000),
        _rgb(4, 2, samples: 0x7FFFFFFF),
        _rgb(0, 2),
      ]) {
        await expectLater(decode(_tiff(tags, strip)), throwsFormatException, reason: '$tags');
      }
    });

    test('a large image of one color that compresses to very little still opens', () async {
      final blank = Uint8List.fromList(zlib.encode(Uint8List(3000 * 2000 * 3)..fillRange(0, 3, 200)));
      final bytes = _tiff(_rgb(3000, 2000, compression: 8), blank);
      expect(bytes.length, lessThan(3000 * 2000 * 3 ~/ 900));
      final image = await decode(bytes);
      expect((image.width, image.height), (3000, 2000));
      expect((await _rgba(image)).sublist(0, 8), [200, 200, 200, 255, 0, 0, 0, 255]);
      image.dispose();
    });

    test('a randomly damaged file either decodes or throws within seconds', () async {
      final seeds = [
        for (final name in tiffs) _bytes(name),
        _tiff(_rgb(4, 2), strip),
        _tiff(_rgb(64, 64, compression: 8), Uint8List.fromList(zlib.encode(Uint8List(64 * 64 * 3)))),
      ];
      final random = math.Random(2);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        for (var i = 0; i < 1500; i++) {
          final bytes = damaged(random, seeds[i % seeds.length]);
          if (!ImageLoader.isTiff(bytes)) continue;
          try {
            (await ImageLoader.decodeBytes(bytes).timeout(const Duration(seconds: 5))).dispose();
          } on TimeoutException {
            fail('$i');
          } catch (_) {}
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  test('Android: other formats are decoded by Flutter as usual (JPEG applies the EXIF orientation)', () async {
    final image = await _onAndroid(
      () => ImageLoader.decodeBytes(_bytes('o6.jpg')),
      fallbacks: 0,
    );
    expect((image.width, image.height), (_h, _w));
    image.dispose();
  });

  tearDownAll(() {
    // Exit when done on a device (flutter run).
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      Future.delayed(const Duration(seconds: 2), () => exit(0));
    }
  });
}
