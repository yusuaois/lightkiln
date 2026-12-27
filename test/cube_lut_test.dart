// Reads .cube and .vlt files, including those written by other programs and damaged ones.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/lut/cube_lut.dart';

import 'helpers/damage.dart';
import 'helpers/temp_dir.dart';

void main() {
  late File file;
  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final dir = await Directory.systemTemp.createTemp('lightkiln_cube_');
    addTearDown(() => deleteTempDir(dir));
    file = File('${dir.path}/a.cube');
  });

  Future<CubeLut> read(List<int> bytes) async {
    await file.writeAsBytes(bytes);
    return CubeLut.fromFile(file.path);
  }

  String cube(int size, {String title = 'x'}) => [
    'TITLE "$title"',
    'LUT_3D_SIZE $size',
    for (var i = 0; i < size * size * size; i++)
      '${i % size / (size - 1)} ${i ~/ size % size / (size - 1)} ${i ~/ (size * size) / (size - 1)}',
  ].join('\n');

  test('a title or comments in another encoding do not matter', () async {
    // A GBK title and a Latin-1 copyright sign.
    final bytes = [...latin1.encode('# \xA9\nTITLE "\xBD\xBA\xC6\xAC"\r\n'), ...utf8.encode(cube(3))];
    final lut = await read(bytes);
    expect(lut.size, 3);
    expect(lut.rgbTriplets.sublist(0, 6), [0, 0, 0, 0.5, 0, 0]);
  });

  test('sizes outside 2–256 are refused', () async {
    // 4194304³ × 3 wraps to 0 in 64-bit integers, which would match a file without any values.
    for (final size in [-1, 0, 1, 257, 4194304]) {
      final text = 'LUT_3D_SIZE $size\n${size == 1 ? '0 0 0' : ''}';
      await expectLater(read(utf8.encode(text)), throwsFormatException, reason: '$size');
    }
  });

  test('a randomly damaged file is either refused or gives a usable texture', () async {
    final random = math.Random(4), text = cube(2);
    var accepted = 0;
    for (var i = 0; i < 1500; i++) {
      final bytes = Uint8List.fromList(damagedText(random, text).codeUnits);
      final CubeLut lut;
      try {
        lut = await read(bytes);
      } on FormatException {
        continue;
      }
      accepted++;
      (await lut.toHaldStrip()).dispose();
    }
    expect(accepted, greaterThan(100));
  });
}
