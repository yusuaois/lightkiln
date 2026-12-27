// Photos with a color profile opened through ImageLoader: JPEG, PNG, WebP and TIFF are converted to
// sRGB, the same at full size and in thumbnails. Photos without a profile or already in sRGB stay
// byte-identical, and what the engine has converted is not converted again.
//
// On a device: flutter run test/image_loader_icc_test.dart -d <device>

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:lightkiln/services/image/icc_to_srgb.dart';
import 'package:lightkiln/services/image/image_loader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'helpers/icc_samples.dart';

const _green = [90, 160, 110], _orange = [200, 120, 60];

final _image = swatches([_green, _orange], width: 24);

Future<Uint8List> _rgba(ui.Image image) async => (await image.toByteData())!.buffer.asUint8List();

/// Checks the pixel in the middle of both color patches, within [within] levels.
Future<void> _expectColors(ui.Image image, List<List<int>> colors, {String? reason, int within = 1}) async {
  final px = await _rgba(image);
  for (final (i, color) in colors.indexed) {
    final at = (image.height ~/ 2 * image.width + image.width * (2 * i + 1) ~/ (2 * colors.length)) * 4;
    for (var c = 0; c < color.length; c++) {
      expect(px[at + c], closeTo(color[c], within), reason: '$reason: ${px.sublist(at, at + 4)}, expected $color');
    }
  }
  image.dispose();
}

Future<Uint8List> _byEngine(Uint8List bytes, {int? width}) async {
  final codec = await ui.instantiateImageCodec(bytes, targetWidth: width);
  return _rgba((await codec.getNextFrame()).image);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => ImageLoader.debugEngineConverts = null);

  // Expected values computed with lcms2.
  final cases = {
    'Display P3': (
      p3,
      const [
        [61, 162, 105],
        [213, 115, 42],
      ],
    ),
    'Adobe RGB': (
      adobe,
      const [
        [0, 161, 108],
        [224, 121, 53],
      ],
    ),
    'ProPhoto RGB': (
      proPhoto,
      const [
        [0, 187, 120],
        [255, 114, 57],
      ],
    ),
  };
  final writers = <String, Uint8List Function(img.Image, [Uint8List?])>{
    'JPEG': jpeg,
    'PNG': png,
    'TIFF': tiff,
    'WebP': webp,
  };

  for (final MapEntry(key: name, value: (profile, colors)) in cases.entries) {
    test('$name: full size and thumbnail in four formats', () async {
      final dir = await Directory.systemTemp.createTemp('lightkiln_icc_');
      addTearDown(() => dir.delete(recursive: true));
      for (final MapEntry(key: format, value: write) in writers.entries) {
        final path = '${dir.path}${Platform.pathSeparator}photo.$format';
        await File(path).writeAsBytes(write(_image, profile));
        // JPEG compression may be off by 1 level before the conversion.
        final within = format == 'JPEG' ? 3 : 1;

        final (full, meta) = await ImageLoader.decodeFull(path);
        expect((full.width, full.height, meta.s0Width, meta.s0Height), (48, 8, 48, 8));
        await _expectColors(full, colors, reason: format, within: within);

        final small = await ImageLoader.decodeThumbnail(path, maxEdge: 24);
        expect((small.width, small.height), (24, 4));
        await _expectColors(small, colors, reason: '$format thumbnail', within: within);
      }
    });
  }

  test('TIFF on Android', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      final image = await ImageLoader.decodeBytes(tiff(_image, adobe));
      await _expectColors(image, cases['Adobe RGB']!.$2);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('no profile, an sRGB profile or a damaged one: byte-identical to what the engine decodes', () async {
    final broken = Uint8List.fromList(p3)..fillRange(36, 40, 0);
    for (final write in [jpeg, png, webp]) {
      for (final profile in [null, srgb, broken]) {
        final bytes = write(_image, profile);
        for (final width in [null, 24]) {
          final image = await ImageLoader.decodeBytes(bytes, targetWidth: width);
          expect(await _rgba(image), await _byEngine(write(_image), width: width));
          image.dispose();
        }
      }
    }
    for (final profile in [srgb, broken]) {
      final image = await ImageLoader.decodeBytes(tiff(_image, profile));
      expect(await _rgba(image), _image.convert(numChannels: 4).getBytes());
      image.dispose();
    }
  });

  test('what the engine has converted is not converted again', () async {
    ImageLoader.debugEngineConverts = true;
    final image = await ImageLoader.decodeBytes(png(_image, p3));
    expect(await _rgba(image), await _byEngine(png(_image, p3)));
    image.dispose();
  });

  test('JPEG tagged Adobe RGB in EXIF only: full size and thumbnail match one with an Adobe RGB profile', () async {
    final tagged = withSegments(jpeg(_image), exifColor(colorSpace: 0xFFFF, interop: 'R03'));
    for (final width in [null, 24]) {
      final image = await ImageLoader.decodeBytes(tagged, targetWidth: width);
      final profiled = await ImageLoader.decodeBytes(jpeg(_image, adobe), targetWidth: width);
      final px = await _rgba(image), expected = await _rgba(profiled);
      expect(px.length, expected.length);
      for (var i = 0; i < px.length; i++) {
        expect(px[i], closeTo(expected[i], 1), reason: 'value $i at width $width');
      }
      await _expectColors(image, cases['Adobe RGB']!.$2, reason: 'width $width', within: 3);
      profiled.dispose();
    }
  });

  test('JPEG tagged Adobe RGB in EXIF only: converted here also where the engine converts profiles', () async {
    ImageLoader.debugEngineConverts = true;
    final tagged = withSegments(jpeg(_image), exifColor(colorSpace: 0xFFFF, interop: 'R03'));
    await _expectColors(await ImageLoader.decodeBytes(tagged), cases['Adobe RGB']!.$2, within: 3);
  });

  test('the log names the profile and says what became of it', () {
    List<int> u32(int v) => [v >> 24 & 0xFF, v >> 16 & 0xFF, v >> 8 & 0xFF, v & 0xFF];
    const name = 'Display P3';
    final v2 = [...'desc'.codeUnits, ...u32(0), ...u32(name.length + 1), ...name.codeUnits, 0, 0];
    final v4 = [
      ...'mluc'.codeUnits, ...u32(0), ...u32(1), ...u32(12), ...'enUS'.codeUnits, ...u32(name.length * 2), ...u32(28), //
      for (final unit in name.codeUnits) ...[0, unit],
    ];
    String describe(Uint8List? profile) => IccToSrgb.describe(jpeg(_image, profile));
    for (final description in [v2, v4]) {
      expect(describe(icc(p3Primaries, srgbCurve, more: {'desc': description})), 'RGB color profile "Display P3", converted');
    }
    expect(describe(null), 'no color profile');
    expect(describe(adobe), 'RGB color profile, converted');
    expect(describe(srgb), 'RGB color profile, taken as sRGB');
    expect(describe(icc(p3Primaries, srgbCurve, space: 'CMYK')), 'CMYK color profile, taken as sRGB');
    expect(describe(Uint8List.sublistView(p3, 0, 14)), 'damaged color profile, taken as sRGB');
    expect(
      IccToSrgb.describe(withSegments(jpeg(_image), exifColor(colorSpace: 0xFFFF, interop: 'R03'))),
      'Adobe RGB by EXIF, converted',
    );
  });

  test('JPEG tagged sRGB in EXIF: byte-identical to what the engine decodes', () async {
    final tagged = withSegments(jpeg(_image), exifColor(colorSpace: 1, interop: 'R98'));
    final image = await ImageLoader.decodeBytes(tagged);
    expect(await _rgba(image), await _byEngine(jpeg(_image)));
    image.dispose();
  });

  test('PNG with transparency: colors are converted unpremultiplied and alpha stays', () async {
    final bytes = png(
      swatches([
        [..._green, 255],
        [..._green, 153],
        [..._green, 0],
      ]),
      p3,
    );
    final image = await ImageLoader.decodeBytes(bytes);
    final px = (await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba))!.buffer.asUint8List();
    image.dispose();
    for (final (x, alpha) in [(4, 255), (12, 153), (20, 0)]) {
      final p = px.sublist(x * 4, x * 4 + 4);
      expect(p[3], alpha);
      if (alpha == 0) continue;
      for (var c = 0; c < 3; c++) {
        // Premultiplying and dividing back enlarges the error as alpha decreases.
        expect(p[c], closeTo(const [61, 162, 105][c], alpha == 255 ? 1 : 2), reason: '$p');
      }
    }
  });

  test('gray TIFF with a gamma 1.75 profile', () async {
    final gray = img.Image(width: 16, height: 8, numChannels: 1)..clear(img.ColorUint8(1)..r = 90);
    final image = await ImageLoader.decodeBytes(tiff(gray, icc(const [], gamma(1.75), space: 'GRAY')));
    await _expectColors(image, const [
      [112, 112, 112],
    ]);
  });

  test('a large photo is converted in strips, and every row stays in place', () async {
    const w = 2048, h = 2200;
    final rgb = Uint8List(w * h * 3);
    for (var y = 0, i = 0; y < h; y++) {
      for (var x = 0; x < w; x++, i += 3) {
        rgb
          ..[i] = x
          ..[i + 1] = y
          ..[i + 2] = (x + y) >> 4;
      }
    }
    final photo = img.Image.fromBytes(width: w, height: h, bytes: rgb.buffer);
    final image = await ImageLoader.decodeBytes(png(photo, p3));
    expect((image.width, image.height), (w, h));
    final actual = await _rgba(image);
    image.dispose();

    final expected = photo.convert(numChannels: 4).getBytes();
    IccToSrgb.of(jpeg(_image, p3))!.apply(expected);
    var worst = 0;
    for (var i = 0; i < expected.length; i++) {
      worst = math.max(worst, (actual[i] - expected[i]).abs());
    }
    expect(worst, lessThanOrEqualTo(1));
  });

  test('any photo converts to within 1 level of itself as PNG (decoded by the engine) and as TIFF', () async {
    final random = math.Random(3);
    final photo = img.Image(width: 61, height: 47);
    for (final p in photo) {
      p.setRgb(random.nextInt(256), random.nextInt(256), random.nextInt(256));
    }
    final fromPng = await ImageLoader.decodeBytes(png(photo, adobe));
    final fromTiff = await ImageLoader.decodeBytes(tiff(photo, adobe));
    final a = await _rgba(fromPng), b = await _rgba(fromTiff);
    for (var i = 0; i < a.length; i++) {
      expect(a[i], closeTo(b[i], 1), reason: '$i');
    }
    fromPng.dispose();
    fromTiff.dispose();
  });
}
