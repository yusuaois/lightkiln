// 能力回归测试（spike S4）：标准图解码时 EXIF 方向是否被应用
//
// 规范空间 C 对标准图的定义是「Flutter 解码得到的像素网格」（§3.1.2），所以 C 取决于
// ui.instantiateImageCodec 怎样处理 EXIF Orientation。实测（flutter_tester、Windows 桌面、
// Android 真机 PLK110 / Impeller）：
// - JPEG、WebP：应用全部 8 种方向；targetWidth 指的是摆正之后的宽
// - PNG（eXIf 块）：不应用
// - TIFF：Windows 能解码，不应用方向；Android 解码失败（Invalid image data）
// - ui.ImageDescriptor.encoded 的宽高与解码结果一致（已经应用方向）
// - package:image 的 decodeJpg 会把方向烘焙进像素并清掉 Orientation 标签，
//   decodeJpgExif 才读得到原值
//
// 设备上运行：flutter run test/image_orientation_capability_test.dart -d <设备>

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'fixtures/orientation/orientation_fixtures.dart';

const _w = 48, _h = 32;

/// 存储像素的象限颜色：左上 R、右上 G、左下 B、右下 W
String _stored(int x, int y) =>
    (y < _h ~/ 2) ? (x < _w ~/ 2 ? 'R' : 'G') : (x < _w ~/ 2 ? 'B' : 'W');

/// EXIF Orientation [o] 下，显示坐标 → 存储坐标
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

/// 方向 [o] 被应用之后应有的「宽x高:四个象限中心的颜色」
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
    group('$ext：应用 EXIF 方向', () {
      test('没有 EXIF：原样', () async {
        expect(await _decode(_bytes('onone.$ext')), unrotated);
      });
      for (var o = 1; o <= 8; o++) {
        test('Orientation $o', () async {
          expect(await _decode(_bytes('o$o.$ext')), _applied(o));
        });
      }
      test('targetWidth 是摆正之后的宽', () async {
        expect(await _decode(_bytes('o6.$ext'), targetWidth: 24), '24x36:BRWG');
        expect(await _decode(_bytes('o8.$ext'), targetWidth: 24), '24x36:GWRB');
      });
    });
  }

  group('png：不应用 eXIf 里的方向', () {
    for (var o = 1; o <= 8; o++) {
      test('Orientation $o', () async {
        expect(await _decode(_bytes('o$o.png')), unrotated);
      });
    }
  });

  group('tif', () {
    if (Platform.isAndroid) {
      test('Android 上解码失败', () async {
        await expectLater(_decode(_bytes('onone.tif')), throwsA(isA<Exception>()));
        await expectLater(_decode(_bytes('o6.tif')), throwsA(isA<Exception>()));
      });
    } else if (Platform.isWindows) {
      for (var o = 1; o <= 8; o++) {
        test('Windows 上能解码，不应用方向（Orientation $o）', () async {
          expect(await _decode(_bytes('o$o.tif')), unrotated);
        });
      }
    }
  });

  test('ImageDescriptor 的宽高与解码结果一致（不解码全图就能拿到 S0 尺寸）', () async {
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

  test('bmp：原样', () async {
    expect(await _decode(_bytes('onone.bmp')), unrotated);
  });

  group('package:image', () {
    test('decodeJpg 烘焙方向并清掉标签；decodeJpgExif 读得到原值', () {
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
    // 设备上（flutter run）跑完就退出
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      Future.delayed(const Duration(seconds: 2), () => exit(0));
    }
  });
}
