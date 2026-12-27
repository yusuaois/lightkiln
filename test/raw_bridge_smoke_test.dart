// 用真的原生库读一张真的 RAW。需要的东西不在就跳过：
//   E4PIX_RAW_SAMPLE  一张 RAW 的路径
// RawBridge 按平台的名字找库：先编译应用，再把 e4pix_raw 动态库所在的文件夹加进 PATH（Linux 是 LD_LIBRARY_PATH）

import 'dart:io';

import 'package:e4pix/native/raw_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final path = Platform.environment['E4PIX_RAW_SAMPLE'] ?? '';
  final skip = File(path).existsSync() ? null : '把 E4PIX_RAW_SAMPLE 设成一张 RAW 的路径才运行（还要能找到 e4pix_raw 动态库）';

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
