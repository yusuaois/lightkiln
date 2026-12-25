import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import '../../core/constants/raw_formats.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../persistence/new_file.dart';
import '../../render/export/png_encoder.dart';

/// 合成好的像素（RGBA，不透明）存到第一张源图旁边：`<名字>_HDR.jpg`，源图是无损格式（RAW、PNG、TIFF……）时存 PNG。
/// 回真正存下来的文件；编码或者写失败时抛错，不留文件。
///
/// 旁边已经有这个名字的编辑文件也算占了：那是以前一张合成结果的编辑，不能套到新图上
Future<File> saveHdrResult({
  required String firstSource,
  required Uint8List rgba,
  required int width,
  required int height,
}) async {
  final png = RawFormats.isLossless(firstSource);
  final bytes = await _encode(rgba, width, height, png);
  return NewFile.create(
    dir: p.dirname(firstSource),
    base: '${p.basenameWithoutExtension(firstSource)}_HDR',
    extension: png ? 'png' : 'jpg',
    isTaken: (path) => File(SidecarV2Io.sidecarPath(path)).exists(),
    write: (file) => file.writeAsBytes(bytes),
  );
}

Future<Uint8List> _encode(Uint8List rgba, int width, int height, bool png) => Isolate.run(() {
  if (png) return encodePng(rgba, width, height);
  final image = img_pkg.Image.fromBytes(
    width: width,
    height: height,
    bytes: rgba.buffer,
    bytesOffset: rgba.offsetInBytes,
    numChannels: 4,
  );
  return img_pkg.encodeJpg(image, quality: 95);
});
