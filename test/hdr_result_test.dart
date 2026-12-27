// An HDR result is saved next to the first source photo. It neither replaces an existing photo nor
// picks up the edits of an earlier one.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:lightkiln/services/hdr/hdr_result.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('lightkiln_hdr_result_'));
  tearDown(() => dir.deleteSync(recursive: true));

  const w = 32, h = 16;
  final rgba = Uint8List.fromList([for (var i = 0; i < w * h; i++) ...[200, 100, 50, 255]]);

  Future<File> save(String source, {Uint8List? pixels}) => saveHdrResult(
    firstSource: p.join(dir.path, source),
    rgba: pixels ?? rgba,
    width: w,
    height: h,
  );
  File at(String name) => File(p.join(dir.path, name));
  List<String> names() => [for (final e in dir.listSync()) p.basename(e.path)]..sort();

  test('saved as <name>_HDR.jpg, numbered when that exists, and the existing file stays', () async {
    final first = await save('X.jpg');
    expect(p.basename(first.path), 'X_HDR.jpg');
    final image = img.decodeJpg(first.readAsBytesSync())!;
    expect((image.width, image.height), (w, h));
    final pixel = image.getPixel(5, 5);
    expect((pixel.r - 200).abs() + (pixel.g - 100).abs() + (pixel.b - 50).abs(), lessThan(8));

    at('X_HDR.jpg').writeAsStringSync('old');
    expect(p.basename((await save('X.jpg')).path), 'X_HDR_1.jpg');
    expect(at('X_HDR.jpg').readAsStringSync(), 'old');
  });

  for (final ending in ['.lightkiln.json', '.e4pix.json']) {
    test('numbered too when the photo is gone but its edit file is still there ($ending)', () async {
      at('X_HDR.jpg$ending').writeAsStringSync('{}');
      expect(p.basename((await save('X.jpg')).path), 'X_HDR_1.jpg');
      expect(at('X_HDR.jpg').existsSync(), isFalse);
    });
  }

  test('lossless source: saved as PNG with the same pixels', () async {
    final file = await save('X.png');
    expect(p.basename(file.path), 'X_HDR.png');
    expect(img.decodePng(file.readAsBytesSync())!.getBytes(order: img.ChannelOrder.rgba), rgba);
  });

  for (final source in ['X.jpg', 'X.png']) {
    test('a failed encoding throws and leaves no file ($source)', () async {
      await expectLater(save(source, pixels: Uint8List(16)), throwsA(anything));
      expect(names(), isEmpty);
    });
  }
}
