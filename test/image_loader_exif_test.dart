// 标准图的 EXIF 方向元数据（spike S4 的 B2）：以前 `_tryReadExif` 先用 `decodeJpg` 完整解码，
// package:image 把方向烘焙进像素并清掉 Orientation，所以 `RawMetadata.orientation` 永远是 1。
// 现在用 `decodeJpgExif` 只读 EXIF 段，读到文件里的原值；只记录，不改变规范空间的定义
// （标准图的 C 就是 `ui.instantiateImageCodec` 解出的网格，JPEG 已经按方向摆正）。

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/source_info.dart';
import 'package:e4pix/services/image/image_loader.dart';

import 'fixtures/orientation/orientation_fixtures.dart';

Uint8List _bytes(String name) => base64Decode(orientationFixtures[name]!);

void main() {
  test('JPEG：读到 EXIF Orientation 原值 1–8', () {
    for (var o = 1; o <= 8; o++) {
      final meta = ImageLoader.readExif(_bytes('o$o.jpg'));
      expect(meta, isNotNull, reason: 'o$o');
      expect(meta!.exifOrientation, o, reason: 'o$o');
      expect(meta.librawFlip, isNull);
    }
  });

  test('没有 EXIF 的 JPEG、PNG（eXIf）、WebP：不读（返回 null，调用方用空元数据）', () {
    expect(ImageLoader.readExif(_bytes('onone.jpg')), isNull);
    expect(ImageLoader.readExif(_bytes('o6.png')), isNull);
    expect(ImageLoader.readExif(_bytes('o6.webp')), isNull);
  });

  test('decodeFull：S0 = 解出的网格（JPEG 按方向摆正后的宽高），源图描述按 flutter-codec 约定', () async {
    final dir = await Directory.systemTemp.createTemp('e4pix_exif_');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}${Platform.pathSeparator}o6.jpg';
    await File(path).writeAsBytes(_bytes('o6.jpg'));
    final (image, meta) = await ImageLoader.decodeFull(path);
    // 存储像素 48×32，Orientation 6：解码后 32×48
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
