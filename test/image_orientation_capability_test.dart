// Whether decoding a standard photo applies the EXIF orientation. C of a standard photo is the
// pixel grid Flutter decodes, so it depends on how ui.instantiateImageCodec treats the tag:
//
// - JPEG, WebP: all 8 orientations are applied, and targetWidth is the width of the upright image.
// - PNG (eXIf chunk): not applied.
// - TIFF: decoded on Windows without applying it, fails on Android (Invalid image data).
// - ui.ImageDescriptor.encoded reports the size of the decoded image, orientation applied.
// - decodeJpg of package:image applies the orientation to the pixels and clears the tag. Only
//   decodeJpgExif returns the stored value.
//
// On a device: flutter run test/image_orientation_capability_test.dart -d <device>

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'fixtures/orientation/orientation_fixtures.dart';

const _w = 48, _h = 32;

/// Color of a stored pixel by quadrant: top left R, top right G, bottom left B, bottom right W.
String _stored(int x, int y) =>
    (y < _h ~/ 2) ? (x < _w ~/ 2 ? 'R' : 'G') : (x < _w ~/ 2 ? 'B' : 'W');

/// Maps display to stored coordinates for EXIF orientation [o].
(int, int) _toStored(int o, int dx, int dy) => switch (o) {
  2 => (_w - 1 - dx, dy),
  3 => (_w - 1 - dx, _h - 1 - dy),
  4 => (dx, _h - 1 - dy),
  5 => (dy, dx),
  6 => (dy, _h - 1 - dx),
  7 => (_w - 1 - dy, _h - 1 - dx),
  8 => (_w - 1 - dy, dx),
  _ => (dx, dy),
};

/// Expected "width x height:colors at the centers of the four quadrants" once orientation [o] is
/// applied.
String _applied(int o) {
  final dw = o >= 5 ? _h : _w, dh = o >= 5 ? _w : _h;
  final probe = [
    for (final (fx, fy) in [(1, 1), (3, 1), (1, 3), (3, 3)])
      _toStored(o, dw * fx ~/ 4, dh * fy ~/ 4),
  ];
  return '${dw}x$dh:${probe.map((p) => _stored(p.$1, p.$2)).join()}';
}

const _palette = {
  'R': [255, 0, 0],
  'G': [0, 255, 0],
  'B': [0, 0, 255],
  'W': [255, 255, 255],
};

Future<String> _decode(Uint8List bytes, {int? targetWidth}) async {
  final codec = await ui.instantiateImageCodec(bytes, targetWidth: targetWidth);
  final image = (await codec.getNextFrame()).image;
  final w = image.width, h = image.height;
  final px = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!
      .buffer
      .asUint8List();
  image.dispose();
  final colors = [
    for (final (fx, fy) in [(1, 1), (3, 1), (1, 3), (3, 3)])
      () {
        final i = ((h * fy ~/ 4) * w + w * fx ~/ 4) * 4;
        for (final e in _palette.entries) {
          if ((px[i] - e.value[0]).abs() < 40 &&
              (px[i + 1] - e.value[1]).abs() < 40 &&
              (px[i + 2] - e.value[2]).abs() < 40) {
            return e.key;
          }
        }
        return '?';
      }(),
  ];
  return '${w}x$h:${colors.join()}';
}

Uint8List _bytes(String name) => base64Decode(orientationFixtures[name]!);

void main() {
  final unrotated = _applied(1);

  for (final ext in ['jpg', 'webp']) {
    group('$ext: applies the EXIF orientation', () {
      test('no EXIF: unchanged', () async {
        expect(await _decode(_bytes('onone.$ext')), unrotated);
      });
      for (var o = 1; o <= 8; o++) {
        test('Orientation $o', () async {
          expect(await _decode(_bytes('o$o.$ext')), _applied(o));
        });
      }
      test('targetWidth is the width of the upright image', () async {
        expect(await _decode(_bytes('o6.$ext'), targetWidth: 24), '24x36:BRWG');
        expect(await _decode(_bytes('o8.$ext'), targetWidth: 24), '24x36:GWRB');
      });
    });
  }

  group('png: the orientation in eXIf is not applied', () {
    for (var o = 1; o <= 8; o++) {
      test('Orientation $o', () async {
        expect(await _decode(_bytes('o$o.png')), unrotated);
      });
    }
  });

  group('tif', () {
    if (Platform.isAndroid) {
      test('decoding fails on Android', () async {
        await expectLater(_decode(_bytes('onone.tif')), throwsA(isA<Exception>()));
        await expectLater(_decode(_bytes('o6.tif')), throwsA(isA<Exception>()));
      });
    } else if (Platform.isWindows) {
      for (var o = 1; o <= 8; o++) {
        test('decodes on Windows without applying the orientation ($o)', () async {
          expect(await _decode(_bytes('o$o.tif')), unrotated);
        });
      }
    }
  });

  test('ImageDescriptor reports the decoded size, so S0 is known without decoding the whole image', () async {
    for (final name in ['o1.jpg', 'o6.jpg', 'o8.jpg', 'o5.webp', 'o7.webp', 'o6.png']) {
      final bytes = _bytes(name);
      final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
      final d = await ui.ImageDescriptor.encoded(buf);
      final size = '${d.width}x${d.height}';
      d.dispose();
      buf.dispose();
      expect(size, (await _decode(bytes)).split(':').first, reason: name);
    }
  });

  test('bmp: unchanged', () async {
    expect(await _decode(_bytes('onone.bmp')), unrotated);
  });

  group('package:image', () {
    test('decodeJpg applies the orientation and clears the tag; decodeJpgExif returns the stored value', () {
      for (final o in [1, 3, 6, 8]) {
        final bytes = _bytes('o$o.jpg');
        final decoded = img.decodeJpg(bytes)!;
        expect((decoded.width, decoded.height), o >= 5 ? (_h, _w) : (_w, _h));
        expect(decoded.exif.imageIfd.hasOrientation, isFalse);
        expect(img.decodeJpgExif(bytes)!.imageIfd.orientation, o);
      }
    });
  });

  tearDownAll(() {
    // Exit when done on a device (flutter run).
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      Future.delayed(const Duration(seconds: 2), () => exit(0));
    }
  });
}
