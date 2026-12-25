// 给人看的格式名：能导入的每一种都有；RAW 一律叫 RAW，写法不同的同一种格式名字一样，大小写不管
import 'package:e4pix/core/constants/raw_formats.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('RAW 不分厂商', () {
    expect({for (final ext in RawFormats.extensions) RawFormats.nameOf('/a/b$ext')}, {'RAW'});
  });

  test('别的按类型', () {
    expect({for (final ext in RawFormats.standardExtensions) ext: RawFormats.nameOf('/a/b$ext')}, {
      '.jpg': 'JPG',
      '.jpeg': 'JPG',
      '.png': 'PNG',
      '.webp': 'WebP',
      '.bmp': 'BMP',
      '.tiff': 'TIFF',
      '.tif': 'TIFF',
    });
  });

  test('大小写不管，只看最后一段', () {
    expect(RawFormats.nameOf(r'C:\照片\DSC04512.ARW'), 'RAW');
    expect(RawFormats.nameOf('/a.arw/b.JPEG'), 'JPG');
    expect(RawFormats.nameOf('DSC04512.ARW.Tif'), 'TIFF');
    expect(RawFormats.nameOf('a.WEBP'), 'WebP');
  });
}
