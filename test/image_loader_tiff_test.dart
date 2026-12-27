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

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:e4pix/services/image/image_loader.dart';

import 'fixtures/orientation/orientation_fixtures.dart';
import 'helpers/damage.dart';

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

/// 小端的 TIFF：一张目录，后面跟着唯一一条数据 [strip]。[tags] 是（标签，值），[next] 是目录末尾指向的下一张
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

/// 8 位 RGB
List<(int, int)> _rgb(int width, int height, {int compression = 1, int samples = 3, int? rows}) => [
  (256, width), (257, height), (258, 8), (259, compression), (262, 2), (277, samples), //
  (278, rows ?? height),
];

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

  group('Android：写坏的 TIFF', () {
    final strip = Uint8List.fromList([for (var i = 0; i < 4 * 2 * 3; i++) i * 10]);
    Future<ui.Image> decode(Uint8List bytes) =>
        _onAndroid(() => ImageLoader.decodeBytes(bytes)).timeout(const Duration(seconds: 5));

    test('目录连成圈、指到外面：照常读第一页', () async {
      for (final next in [0, 8, 10, 99999]) {
        final image = await decode(_tiff(_rgb(4, 2), strip, next: next));
        expect((image.width, image.height), (4, 2), reason: '$next');
        expect((await _rgba(image)).sublist(0, 8), [0, 10, 20, 255, 30, 40, 50, 255], reason: '$next');
        image.dispose();
      }
    });

    test('一条的行数写得比图高：当作整张图是一条', () async {
      for (final rows in [2, 3, 65535, 0xFFFFFFF0, 0xFFFFFFFF]) {
        final image = await decode(_tiff(_rgb(4, 2, rows: rows), strip));
        expect((await _rgba(image)).sublist(0, 4), [0, 10, 20, 255], reason: '$rows');
        image.dispose();
      }
    });

    test('尺寸、通道数大得离谱：说打不开，不照它分配', () async {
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

    test('一片纯色压得很小的大图：照样打得开', () async {
      final blank = Uint8List.fromList(zlib.encode(Uint8List(3000 * 2000 * 3)..fillRange(0, 3, 200)));
      final bytes = _tiff(_rgb(3000, 2000, compression: 8), blank);
      expect(bytes.length, lessThan(3000 * 2000 * 3 ~/ 900));
      final image = await decode(bytes);
      expect((image.width, image.height), (3000, 2000));
      expect((await _rgba(image)).sublist(0, 8), [200, 200, 200, 255, 0, 0, 0, 255]);
      image.dispose();
    });

    test('随便改坏的：几秒之内要么解得出来，要么抛异常', () async {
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
