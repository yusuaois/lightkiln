// TIFF 在 Android 上用 package:image 回退解码（S4「顺带发现」B1）
//
// Flutter 在 Android 上解不了 TIFF（`Invalid image data`），在 Windows 上能解、不应用 EXIF
// 方向（S4 ①）。ImageLoader 在 Android 上改用 package:image。这里用
// debugDefaultTargetPlatformOverride 让 flutter_tester 走 Android 的分支：S4 的方向夹具
// （存储 48×32，左上红、右上绿、左下蓝、右下白；Orientation 1–8）都应当原样、不旋转，
// 并且在 Windows 上与 Flutter 自己解出的像素逐字节相同。
//
// 设备上运行：flutter run test/image_loader_tiff_test.dart -d <设备>（不用覆盖平台，
// 走的就是真实的 Android 分支）

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:e4pix/services/image/image_loader.dart';

import 'fixtures/orientation/orientation_fixtures.dart';

const _w = 48, _h = 32;

Uint8List _bytes(String name) => base64Decode(orientationFixtures[name]!);

Future<Uint8List> _rgba(ui.Image image) async => (await image.toByteData(
  format: ui.ImageByteFormat.rawRgba,
))!.buffer.asUint8List();

/// 「宽x高:四个象限中心的颜色」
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

/// 在「Android」上解码（平台覆盖只在这次调用期间生效）。[fallbacks] 是这期间应当走
/// package:image 的次数：Windows 上两条路径解出的像素相同，只看结果分不出走了哪条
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

  test('识别 TIFF 文件头', () {
    for (final name in tiffs) {
      expect(ImageLoader.isTiff(_bytes(name)), isTrue, reason: name);
    }
    for (final name in ['o1.jpg', 'o1.png', 'o1.webp', 'onone.bmp']) {
      expect(ImageLoader.isTiff(_bytes(name)), isFalse, reason: name);
    }
  });

  for (final name in tiffs) {
    test('Android：$name 用 package:image 解码，不应用方向', () async {
      final image = await _onAndroid(
        () => ImageLoader.decodeBytes(_bytes(name)),
      );
      expect(await _layout(image), unrotated);

      // flutter_tester 在 Windows 上能用 Flutter 自己解 TIFF：两条路径逐字节相同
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

  test('Android：读文件的全图、缩略图入口也走 package:image', () async {
    final dir = await Directory.systemTemp.createTemp('e4pix_tiff_');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}${Platform.pathSeparator}o6.tif';
    await File(path).writeAsBytes(_bytes('o6.tif'));

    final (full, meta) = await _onAndroid(() => ImageLoader.decodeFull(path));
    expect(await _layout(full), unrotated);
    // TIFF 没有经 EXIF 读到方向；S0 是解出的网格（不按 EXIF 摆正）
    expect(meta.exifOrientation, isNull);
    expect((meta.s0Width, meta.s0Height), (full.width, full.height));
    full.dispose();

    final thumb = await _onAndroid(
      () => ImageLoader.decodeThumbnail(path, maxEdge: 24),
    );
    expect(await _layout(thumb), '24x16:RGBW');
    thumb.dispose();
  });

  test('Android：16 位 TIFF 转成 8 位', () async {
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

  test('Android：不是 TIFF 的照常由 Flutter 解码（JPEG 应用 EXIF 方向）', () async {
    final image = await _onAndroid(
      () => ImageLoader.decodeBytes(_bytes('o6.jpg')),
      fallbacks: 0,
    );
    expect((image.width, image.height), (_h, _w));
    image.dispose();
  });

  tearDownAll(() {
    // 设备上（flutter run）跑完就退出
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      Future.delayed(const Duration(seconds: 2), () => exit(0));
    }
  });
}
