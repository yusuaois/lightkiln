// Embedded color profiles: read from four file formats, converted to sRGB values, and treated as
// absent when unknown or damaged.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:e4pix/services/image/icc_to_srgb.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/icc_samples.dart';

const _colors = [
  [90, 160, 110], [200, 120, 60], [255, 0, 0], [0, 255, 0], [30, 40, 200], [128, 128, 128], [12, 8, 20], //
  [250, 240, 235],
];

/// A JPEG with nothing but the profile.
Uint8List _file(Uint8List icc) => Uint8List.fromList([0xFF, 0xD8, ...app2(icc), 0xFF, 0xDA, 0, 2]);

List<List<int>> _convert(Uint8List icc, List<List<int>> colors) {
  final rgba = Uint8List.fromList([
    for (final c in colors) ...c.length == 4 ? c : [...c, 255],
  ]);
  IccToSrgb.of(_file(icc))!.apply(rgba);
  return [for (var i = 0; i < rgba.length; i += 4) rgba.sublist(i, i + colors.first.length)];
}

void _near(List<List<int>> actual, List<List<int>> expected) {
  for (var i = 0; i < expected.length; i++) {
    for (var c = 0; c < expected[i].length; c++) {
      expect(actual[i][c], closeTo(expected[i][c], 1), reason: '$i：$actual，应当是 $expected');
    }
  }
}

void main() {
  // Expected values computed with lcms2 (relative colorimetric, no black point compensation).
  test('Display P3、Adobe RGB、ProPhoto RGB 换算成 sRGB', () {
    _near(_convert(p3, _colors), const [
      [61, 162, 105], [213, 115, 42], [255, 0, 0], [0, 255, 0], [27, 40, 208], [128, 128, 128], [13, 8, 21], //
      [252, 240, 234],
    ]);
    _near(_convert(adobe, _colors), const [
      [0, 161, 108], [224, 121, 53], [255, 0, 0], [0, 255, 0], [18, 35, 205], [129, 129, 129], [5, 2, 12], //
      [254, 240, 235],
    ]);
    _near(_convert(proPhoto, _colors), const [
      [0, 187, 120], [255, 114, 57], [255, 0, 0], [0, 255, 0], [0, 54, 224], [146, 146, 146], [12, 5, 28], //
      [255, 241, 238],
    ]);
  });

  test('灰度的配置（伽马 1.75）', () {
    const levels = [0, 10, 40, 90, 128, 180, 230, 255];
    _near(
      _convert(icc(const [], gamma(1.75), space: 'GRAY'), [
        for (final v in levels) [v, v, v],
      ]),
      [
        for (final v in const [0, 11, 56, 112, 149, 195, 236, 255]) [v, v, v],
      ],
    );
  });

  test('灰的换算之后三个通道仍然相等，黑是黑、白是白', () {
    final grays = [
      for (var v = 0; v < 256; v++) [v, v, v],
    ];
    for (final profile in [p3, adobe, proPhoto]) {
      final out = _convert(profile, grays);
      for (final p in out) {
        expect((p[1], p[2]), (p[0], p[0]));
      }
      expect((out.first[0], out.last[0]), (0, 255));
    }
  });

  test('同一条曲线的几种写法，换算出来一样', () {
    double decode(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    final expected = _convert(p3, _colors);
    _near(_convert(icc(p3Primaries, table(1024, decode)), _colors), expected);
    _near(
      _convert(icc(p3Primaries, para(4, [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045, 0, 0])), _colors),
      expected,
    );

    final plain = _convert(icc(p3Primaries, gamma(2)), _colors);
    for (final curve in [
      para(0, [2]),
      para(1, [2, 1, 0]),
      para(2, [2, 1, 0, 0]),
      table(4096, (v) => v * v),
    ]) {
      _near(_convert(icc(p3Primaries, curve), _colors), plain);
    }

    // Without a curve the values are linear light.
    final linear = [...'curv'.codeUnits, ...List.filled(8, 0)];
    expect(
      _convert(icc(srgbPrimaries, linear), [
        [128, 128, 128],
      ]),
      [
        [188, 188, 188],
      ],
    );
  });

  test('para 的偏移：低处是一条直线或者一个常数', () {
    // x² + 0.25 from 0.5 on, 0.25 below.
    final out = _convert(icc(srgbPrimaries, para(2, [2, 1, -0.5, 0.25])), [
      [0, 0, 0],
      [127, 127, 127],
      [255, 255, 255],
    ]);
    expect(out, [
      [137, 137, 137],
      [137, 137, 137],
      [188, 188, 188],
    ]);
  });

  test('透明的按没有预乘的颜色换算', () {
    final opaque = _convert(p3, [
      [90, 160, 110],
    ]).single;
    // (90, 160, 110) with alpha 153 / 255: premultiplied, that is × 0.6.
    final half = _convert(p3, [
      [54, 96, 66, 153],
    ]).single;
    _near(
      [half],
      [
        [for (final v in opaque) (v * 0.6).round(), 153],
      ],
    );
    expect(
      _convert(p3, [
        [0, 0, 0, 0],
      ]),
      [
        [0, 0, 0, 0],
      ],
    );
  });

  group('不用换算的', () {
    test('没有配置、带的就是 sRGB', () {
      double decode(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
      expect(IccToSrgb.of(jpeg(swatches(_colors))), isNull);
      for (final curve in [srgbCurve, table(1024, decode)]) {
        expect(IccToSrgb.of(_file(icc(srgbPrimaries, curve))), isNull);
      }
      expect(IccToSrgb.of(_file(icc(const [], srgbCurve, space: 'GRAY'))), isNull);
      // A slightly different curve or primary does need a conversion.
      expect(IccToSrgb.of(_file(icc(srgbPrimaries, gamma(2.2)))), isNotNull);
      const mix = [0, 0, 0, 0.005, 0.005, 0.005, -0.005, -0.005, -0.005];
      final shifted = [for (var i = 0; i < 9; i++) srgbPrimaries[i] + mix[i] * srgbPrimaries[i % 3]];
      expect(IccToSrgb.of(_file(icc(shifted, srgbCurve))), isNotNull);
    });

    test('查表的、CMYK 的、经过 Lab 的，缺了东西的', () {
      for (final profile in [
        icc(p3Primaries, srgbCurve, more: {'A2B0': List.filled(32, 0)}),
        icc(p3Primaries, srgbCurve, space: 'CMYK'),
        icc(p3Primaries, srgbCurve, connection: 'Lab '),
        icc(p3Primaries, para(5, [1])),
        icc(p3Primaries, para(3, [2.4])),
        icc(p3Primaries, para(0, [-1])),
        icc(p3Primaries, [...'curv'.codeUnits, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF]),
        icc(List.filled(9, 0), srgbCurve),
        Uint8List(400),
        Uint8List(3),
      ]) {
        expect(IccToSrgb.of(_file(profile)), isNull);
      }
    });
  });

  group('从文件里读', () {
    final image = swatches(_colors);

    test('JPEG、PNG、TIFF（两种字节序）、WebP：原样取出来', () {
      for (final file in [
        jpeg(image, p3),
        png(image, p3),
        tiff(image, p3),
        tiff(image, p3, Endian.big),
        webp(image, p3),
      ]) {
        expect(embeddedIcc(file), p3);
      }
      for (final file in [jpeg(image), png(image), tiff(image), webp(image)]) {
        expect(embeddedIcc(file), isNull);
      }
    });

    test('JPEG 分成几段：次序乱的照段号拼，缺一段的当没有', () {
      expect(embeddedIcc(jpeg(image, p3, [1, 2, 3])), p3);
      expect(embeddedIcc(jpeg(image, p3, [3, 1, 2])), p3);
      expect(embeddedIcc(jpeg(image, p3, [1, 3], 3)), isNull);
      expect(embeddedIcc(jpeg(image, p3, [1, 2], 3)), isNull);
    });

    test('JPEG 里别的 APP2 不算', () {
      final file = jpeg(image, p3);
      final other = [0xFF, 0xE2, 0, 20, ...'MPF'.codeUnits, ...List.filled(15, 0)];
      expect(embeddedIcc(Uint8List.fromList([...file.take(2), ...other, ...file.skip(2)])), p3);
    });

    test('WebP 里前面有一块长度是奇数的', () {
      final file = webp(image, p3);
      final odd = [...'XMP '.codeUnits, 3, 0, 0, 0, 1, 2, 3, 0];
      expect(embeddedIcc(Uint8List.fromList([...file.take(30), ...odd, ...file.skip(30)])), p3);
    });

    test('PNG 里压着几十 MB 的「配置」：不解开它', () {
      final file = png(image, p3);
      final bomb = zlib.encode(Uint8List(64 << 20));
      final chunk = [...ascii.encode('iCCP'), ...ascii.encode('x'), 0, 0, ...bomb];
      final length = Uint8List(4)..buffer.asByteData().setUint32(0, chunk.length - 4);
      expect(embeddedIcc(Uint8List.fromList([...file.take(33), ...length, ...chunk, 0, 0, 0, 0])), isNull);
    });

    test('截断的、随便改坏的：不抛', () {
      final files = [
        jpeg(image, p3, [2, 1]),
        png(image, p3),
        tiff(image, p3),
        webp(image, p3),
      ];
      for (final file in files) {
        for (var n = 0; n < math.min(file.length, 1200); n++) {
          IccToSrgb.of(Uint8List.sublistView(file, 0, n));
        }
      }
      final random = math.Random(1);
      final pixels = Uint8List.fromList(List.generate(400, (i) => i));
      for (var i = 0; i < 20000; i++) {
        final file = Uint8List.fromList(files[i % files.length]);
        for (var k = 1 + random.nextInt(4); k > 0; k--) {
          file[random.nextInt(math.min(file.length, 700))] = random.nextInt(256);
        }
        IccToSrgb.of(file)?.apply(pixels);
      }
    });
  });

  group('没有带配置、只在 EXIF 里标着 Adobe RGB 的 JPEG', () {
    Uint8List tagged({
      int? colorSpace = 0xFFFF,
      String? interop = 'R03',
      Endian endian = Endian.little,
      Uint8List? icc,
    }) => Uint8List.fromList([
      0xFF, 0xD8, ...exifColor(colorSpace: colorSpace, interop: interop, endian: endian), //
      if (icc != null) ...app2(icc),
      0xFF, 0xDA, 0, 2,
    ]);
    final grid = [
      ..._colors,
      for (var r = 0; r < 256; r += 51)
        for (var g = 0; g < 256; g += 51)
          for (var b = 0; b < 256; b += 51) [r, g, b],
    ];
    List<List<int>> converted(Uint8List file) {
      final rgba = Uint8List.fromList([
        for (final c in grid) ...[...c, 255],
      ]);
      IccToSrgb.of(file)!.apply(rgba);
      return [for (var i = 0; i < rgba.length; i += 4) rgba.sublist(i, i + 3)];
    }

    test('和带 Adobe RGB 配置的一样，两种字节序', () {
      for (final endian in [Endian.little, Endian.big]) {
        _near(converted(tagged(endian: endian)), _convert(adobe, grid));
      }
    });

    test('前面还有别的段', () {
      final xmp = [0xFF, 0xE1, 0, 8, ...'http:/'.codeUnits];
      final file = tagged();
      _near(converted(withSegments(file, [0xFF, 0xE0, 0, 4, 1, 2, ...xmp])), _convert(adobe, grid));
    });

    test('ColorSpace 是 1 或者没有写、互通标记不是 R03 或者没有写：不换算', () {
      expect(IccToSrgb.of(tagged(colorSpace: 1)), isNull);
      expect(IccToSrgb.of(tagged(colorSpace: null)), isNull);
      expect(IccToSrgb.of(tagged(interop: 'R98')), isNull);
      expect(IccToSrgb.of(tagged(interop: null)), isNull);
    });

    test('带着配置的以配置为准：认得的照它换算，是 sRGB 的、不认得的不换算', () {
      _near(converted(tagged(icc: p3)), _convert(p3, grid));
      expect(IccToSrgb.of(tagged(icc: srgb)), isNull);
      expect(IccToSrgb.of(tagged(icc: Uint8List.fromList(p3)..fillRange(36, 40, 0))), isNull);
    });

    test('截断的、随便改坏的：不抛', () {
      final file = tagged();
      for (var n = 0; n < file.length; n++) {
        IccToSrgb.of(Uint8List.sublistView(file, 0, n));
      }
      final random = math.Random(2);
      for (var i = 0; i < 20000; i++) {
        final broken = Uint8List.fromList(file);
        for (var k = 1 + random.nextInt(4); k > 0; k--) {
          broken[random.nextInt(broken.length)] = random.nextInt(256);
        }
        IccToSrgb.of(broken);
      }
    });
  });
}
