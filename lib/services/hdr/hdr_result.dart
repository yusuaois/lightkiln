import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img_pkg;
import 'package:path/path.dart' as p;

import '../../core/constants/raw_formats.dart';
import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../persistence/new_file.dart';
import '../../render/export/png_encoder.dart';

/// Saves merged pixels (opaque RGBA) next to the first photo as `<name>_HDR.jpg`, or as PNG when
/// the source is lossless. Returns the file used. Throws when encoding or writing fails, without
/// leaving a file.
///
/// A name also counts as taken when an edit file for it exists: those are the edits of an earlier
/// result and must not apply to the new photo.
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
