// Shutter time and ISO are the camera's own, both as displayed and after a round trip through JPEG.

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/render/export/exif_writer.dart';
import 'package:e4pix/services/image/image_loader.dart';

RawMetadata _shot({double shutter = 0, int iso = 0}) => RawMetadata(
  iso: iso,
  shutter: shutter,
  aperture: 0,
  focalLength: 0,
  cameraMake: '',
  cameraModel: '',
  lensModel: '',
  timestamp: null,
  cameraWhiteBalance: const [1, 1, 1, 1],
);

/// Writes [metadata] into a small JPEG. [edit] changes the EXIF data before encoding.
Uint8List _jpeg(RawMetadata metadata, {void Function(img.IfdDirectory exif)? edit}) {
  final image = img.Image(width: 8, height: 8, numChannels: 3);
  writeExifToImage(image, metadata);
  edit?.call(image.exif.exifIfd);
  return img.encodeJpg(image);
}

int? _raw(Uint8List jpeg, int tag) => img.decodeJpgExif(jpeg)!.exifIfd[tag]?.toInt();

void main() {
  test('快门：一秒以上、和整的几分之一差得远的写成小数的秒，其余几分之一', () {
    for (final (seconds, text) in [
      (30.0, '30.0s'),
      (2.5, '2.5s'),
      (1.0, '1.0s'),
      (0.97, '1.0s'),
      (0.8, '0.8s'),
      (0.6, '0.6s'),
      (0.5, '1/2'),
      (0.4, '0.4s'),
      (1 / 3, '1/3'),
      (0.3, '0.3s'),
      (0.27, '0.3s'),
      (0.25, '1/4'),
      (0.22, '1/5'),
      (0.0787, '1/13'),
      (1 / 250, '1/250'),
      (1 / 8000, '1/8000'),
      (0.0, '—'),
    ]) {
      expect(_shot(shutter: seconds).shutterDisplay, text, reason: '$seconds');
    }
  });

  test('快门写进 JPEG 再读回来', () {
    for (final seconds in [0.4, 0.8, 1 / 3, 1 / 250, 2.5]) {
      final read = ImageLoader.readExif(_jpeg(_shot(shutter: seconds)))!;
      expect(read.shutter, closeTo(seconds, seconds * 1e-3));
      expect(read.shutterDisplay, _shot(shutter: seconds).shutterDisplay);
    }
  });

  group('ISO', () {
    test('写得下的：和以前一样', () {
      for (final iso in [800, 65535]) {
        final jpeg = _jpeg(_shot(iso: iso));
        expect(_raw(jpeg, 0x8827), iso);
        expect(_raw(jpeg, 0x8830), isNull);
        expect(_raw(jpeg, 0x8832), isNull);
        expect(ImageLoader.readExif(jpeg)!.iso, iso);
      }
    });

    test('超过 65535：那一格写满，真的数写在旁边', () {
      for (final iso in [65536, 102400, 204800]) {
        final jpeg = _jpeg(_shot(iso: iso));
        expect(_raw(jpeg, 0x8827), 65535);
        expect(_raw(jpeg, 0x8830), 2);
        expect(_raw(jpeg, 0x8832), iso);
        expect(ImageLoader.readExif(jpeg)!.iso, iso);
      }
    });

    test('别的相机、软件写的：那一格没有或者写满了，看旁边几格', () {
      int? read(void Function(img.IfdDirectory exif) edit) =>
          ImageLoader.readExif(_jpeg(_shot(shutter: 1), edit: edit))!.iso;
      expect(
        read((exif) {
          exif[0x8827] = img.IfdValueShort(65535);
          exif[0x8833] = img.IfdValueLong(204800);
        }),
        204800,
      );
      expect(read((exif) => exif[0x8831] = img.IfdValueLong(102400)), 102400);
      expect(
        read((exif) {
          exif[0x8832] = img.IfdValueLong(0);
          exif[0x8833] = img.IfdValueLong(409600);
        }),
        409600,
      );
      // 65535 is the real value when no other tag is set.
      expect(read((exif) => exif[0x8827] = img.IfdValueShort(65535)), 65535);
      // The ISO tag is valid, so the others are ignored.
      expect(
        read((exif) {
          exif[0x8827] = img.IfdValueShort(400);
          exif[0x8832] = img.IfdValueLong(500);
        }),
        400,
      );
      expect(read((_) {}), 0);
    });
  });

  test('快门、光圈、焦距是 NaN、无穷、负数：当作没有写，照样能显示、能导出', () {
    for (final value in [double.nan, double.infinity, double.negativeInfinity, -1.0]) {
      final read = ImageLoader.readExif(
        _jpeg(
          _shot(iso: 200),
          edit: (exif) {
            for (final tag in [0x829A, 0x829D, 0x920A]) {
              exif[tag] = img.IfdValueDouble(value);
            }
          },
        ),
      )!;
      expect((read.shutter, read.aperture, read.focalLength), (0, 0, 0), reason: '$value');
      expect(read.summary, 'ISO 200', reason: '$value');
      expect(ImageLoader.readExif(_jpeg(read))!.iso, 200, reason: '$value');
    }
  });

  test('写明是 sRGB', () => expect(_raw(_jpeg(_shot(iso: 100)), 0xA001), 1));
}
