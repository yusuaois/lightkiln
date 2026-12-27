// Format names for people: every importable format has one, all RAW formats are called RAW,
// spellings of one format share a name, and case does not matter. The list on the start page has
// every importable format, each only once.
import 'package:lightkiln/core/constants/raw_formats.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('RAW is the same for all brands', () {
    expect({for (final ext in RawFormats.extensions) RawFormats.nameOf('/a/b$ext')}, {'RAW'});
  });

  test('the others go by type', () {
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

  test('case does not matter, and only the last segment counts', () {
    expect(RawFormats.nameOf(r'C:\照片\DSC04512.ARW'), 'RAW');
    expect(RawFormats.nameOf('/a.arw/b.JPEG'), 'JPG');
    expect(RawFormats.nameOf('DSC04512.ARW.Tif'), 'TIFF');
    expect(RawFormats.nameOf('a.WEBP'), 'WebP');
  });

  test('list on the start page', () {
    final names = RawFormats.displayList.split('\u00A0· ');
    expect(names.toSet(), {
      for (final ext in RawFormats.extensions) ext.substring(1).toUpperCase(),
      ...{'JPG', 'PNG', 'WebP', 'BMP', 'TIFF'},
    });
    expect(names, hasLength(names.toSet().length));
  });
}
