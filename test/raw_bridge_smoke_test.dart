// Reads a real RAW file with the real native library. Skipped unless this is set:
//   LIGHTKILN_RAW_SAMPLE  path of a RAW file
//
// RawBridge finds the library by its platform name. Build the app first, then add the folder of the
// lightkiln_raw library to PATH (LD_LIBRARY_PATH on Linux).

import 'dart:io';

import 'package:lightkiln/native/raw_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final path = Platform.environment['LIGHTKILN_RAW_SAMPLE'] ?? '';
  final skip = File(path).existsSync() ? null : 'runs only with LIGHTKILN_RAW_SAMPLE set to the path of a RAW file (the lightkiln_raw library must be found too)';

  test('LibRaw version is reachable', () {
    final v = RawBridge.libRawVersion();
    expect(v, isNotEmpty);
  }, skip: skip);

  test('Read metadata of a sample RAW', () async {
    final meta = await RawBridge.readMetadata(path);
    expect(meta.cameraModel, isNotEmpty);
  }, skip: skip);

  test('Decode preview returns 16-bit pixels', () async {
    final img = await RawBridge.decodePreview(path);
    expect(img.bitsPerChannel, 16);
    expect(img.channels, 3);
    expect(img.pixelCount, greaterThan(1000));
    expect(img.pixels.runtimeType.toString(), contains('Uint16'));
  }, skip: skip);
}
