import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img_pkg;

import '../../native/raw_bridge.dart';
import '../../render/gpu_limits.dart';
import '../../render/graph/intermediate_format.dart';
import '../debug/debug_log_service.dart';
import '../debug/file_facts.dart';
import 'icc_to_srgb.dart';

/// Decodes photos to 8-bit sRGB [ui.Image]: RAW with LibRaw, standard images with the Flutter
/// codecs.
class ImageLoader {
  ImageLoader._();

  /// Empty metadata for standard images.
  static const emptyMetadata = RawMetadata(
    iso: 0,
    shutter: 0,
    aperture: 0,
    focalLength: 0,
    cameraMake: '',
    cameraModel: '',
    lensModel: '',
    timestamp: null,
    cameraWhiteBalance: [1, 1, 1, 1],
  );

  /// Decodes at full size. Returns the image and its metadata, [emptyMetadata] without EXIF.
  ///
  /// The canonical size in the metadata is that of the decoded image. EXIF is parsed in an isolate.
  /// For [onShrunk] see [decodeBytes].
  static Future<(ui.Image, RawMetadata)> decodeFull(
    String path, {
    void Function(int width, int height)? onShrunk,
  }) async {
    final bytes = await File(path).readAsBytes();
    final watch = Stopwatch()..start();
    try {
      final logPath = DebugLogService.instance.logFilePath;
      final metaFuture = Isolate.run(() {
        DebugLogService.setupIsolateLogging(logFilePath: logPath);
        return readExif(bytes);
      });
      final image = await decodeBytes(bytes, onShrunk: onShrunk);
      final meta = await metaFuture ?? emptyMetadata;
      final camera = '${meta.cameraMake} ${meta.cameraModel}'.trim();
      debugPrint(
        '[ImageLoader] decoded ${logName(path)}, ${watch.elapsedMilliseconds} ms: '
        '${camera.isEmpty ? 'no camera name' : camera}, ${image.width}x${image.height}, '
        'EXIF orientation ${meta.exifOrientation ?? 'missing'}, ${IccToSrgb.describe(bytes)}',
      );
      return (image, meta.withS0(image.width, image.height));
    } catch (e) {
      debugPrint('[ImageLoader] cannot decode ${logName(path)}, ${watch.elapsedMilliseconds} ms: $e, ${brokenBytes(bytes)}');
      rethrow;
    }
  }

  /// Decodes a thumbnail that is [maxEdge] wide.
  static Future<ui.Image> decodeThumbnail(
    String path, {
    int maxEdge = 320,
  }) async {
    final bytes = await File(path).readAsBytes();
    return decodeBytes(bytes, targetWidth: maxEdge);
  }

  /// The only entry point for decoding standard images, thumbnails included.
  ///
  /// [targetWidth] scales down to that width as in `ui.instantiateImageCodec`, never up. Without
  /// it, a photo larger than the largest texture is reduced in proportion ([GpuLimits.fitted]), and
  /// [onShrunk] gets its original size.
  ///
  /// Flutter cannot decode TIFF on Android, so package:image is used there, and elsewhere when
  /// Flutter fails. Neither applies the EXIF orientation, so both give the same grid.
  ///
  /// A photo with a color profile other than sRGB, or tagged Adobe RGB in EXIF only, is converted
  /// ([IccToSrgb]), unless the engine did that already.
  static Future<ui.Image> decodeBytes(
    Uint8List bytes, {
    int? targetWidth,
    void Function(int width, int height)? onShrunk,
  }) async {
    final tiff = isTiff(bytes);
    final toSrgb = IccToSrgb.of(bytes);
    if (tiff && defaultTargetPlatform == TargetPlatform.android) {
      return _decodeTiff(bytes, toSrgb, targetWidth: targetWidth, onShrunk: onShrunk);
    }
    final ui.Image image;
    try {
      image = await _decodeWithEngine(bytes, targetWidth: targetWidth, onShrunk: onShrunk);
    } catch (e) {
      if (!tiff) rethrow;
      debugPrint('[ImageLoader] Flutter cannot decode this TIFF, using package:image: $e');
      return _decodeTiff(bytes, toSrgb, targetWidth: targetWidth, onShrunk: onShrunk);
    }
    if (toSrgb == null) return image;
    final width = image.width, height = image.height;
    final Uint8List rgba;
    try {
      if (toSrgb.embedded && await _engineConverts(tiff: tiff)) return image.clone();
      rgba = Uint8List(width * height * 4);
      // Read back and convert in strips: the only extra memory is the result.
      final rows = math.max(1, _stripPixels ~/ width);
      for (var top = 0; top < height; top += rows) {
        final strip = await _pixelsAsDrawn(image, top, math.min(rows, height - top));
        rgba.setAll(top * width * 4, await _convert(strip, toSrgb));
      }
    } finally {
      image.dispose();
    }
    return _imageOf(rgba, width, height);
  }

  static const _stripPixels = 4 << 20;

  /// Converts in an isolate. A function of its own, so that the closure captures only these two
  /// values.
  static Future<Uint8List> _convert(Uint8List rgba, IccToSrgb toSrgb) => Isolate.run(() {
    toSrgb.apply(rgba);
    return rgba;
  });

  /// Premultiplied RGBA of [rows] rows of [image] from [top], as drawn into a render target.
  ///
  /// Do not read [image] itself: on Skia it carries the color space of the photo, which reading
  /// back applies but drawing does not.
  static Future<Uint8List> _pixelsAsDrawn(ui.Image image, int top, int rows) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImage(image, ui.Offset(0, -1.0 * top), ui.Paint()..blendMode = ui.BlendMode.src);
    final picture = recorder.endRecording();
    final ui.Image drawn;
    try {
      // Wait until it is drawn, even when it is small.
      drawn = await rasterizePass(picture, image.width, rows, heavy: true);
    } finally {
      picture.dispose();
    }
    try {
      return (await drawn.toByteData())!.buffer.asUint8List();
    } finally {
      drawn.dispose();
    }
  }

  /// Whether the engine applies color profiles when decoding, measured once per run with a 1×1
  /// Display P3 image.
  ///
  /// JPEG, PNG and WebP take the same path in the engine, with or without scaling. TIFF is decoded
  /// by the system and measured separately.
  static Future<bool> _engineConverts({required bool tiff}) async {
    if (debugEngineConverts case final forced?) return forced;
    if (_engineConvertsMeasured[tiff] case final known?) return known;
    final image = await _decodeWithEngine(base64Decode(tiff ? _p3Tiff : _p3Png));
    try {
      return _engineConvertsMeasured[tiff] = (await _pixelsAsDrawn(image, 0, 1))[0] < 75;
    } finally {
      image.dispose();
    }
  }

  static final _engineConvertsMeasured = <bool, bool>{};

  /// Test hook: pretend that the engine converts (true) or not (false). Null measures it.
  @visibleForTesting
  static bool? debugEngineConverts;

  /// 1×1 pixel, Display P3 (90, 160, 110), which is (61, 162, 105) when converted.
  static const _p3Png =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAA3WlDQ1BQMwAAeNpjYGBcwgAELAoMDLl5JUVB7k4KEZFRCuyvGBiBEAwSk4sLGPCC'
      'b9cgai/rMpAOOFNSi5OB9AcgVkguKCphYGAUALJVyksKQGwTIFukCOgoINsDxE6HsGNA7CQIuwCsJiTIGchuAZmTjsROQmLn5pQmQ+0FuZgnNS80'
      'GOR9IJZhCGAwxiHPBpZ3BkIDBgZQ+KD7GyHWfJ+BwXb/////dyPEvPYzMGw0Z2Dg2okQ07BgYBDkZmA4sbMgsSgRLMQMxExpaQwMn5YzMPBGMjAI'
      'XwDqiQYAj8E8UwEgzU8AAAAMSURBVHjaY4hakAcAAsABaUKvo+IAAAAASUVORK5CYII=';

  /// The same image as TIFF.
  static const _p3Tiff =
      'SUkqAAgAAAAKAAABAwABAAAAAQAAAAEBAwABAAAAAQAAAAIBAwADAAAAhgAAAAMBAwABAAAAAQAAAAYBAwABAAAAAgAAABEBBAABAAAAMgIAABUB'
      'AwABAAAAAwAAABYBAwABAAAAAQAAABcBBAABAAAAAwAAAHOHBwCkAQAAjgAAAAAAAAAIAAgACAAAAAAAAaQAAAAABCAAAG1udHJSR0IgWFlaIAfq'
      'AAEAAQAAAAAAAGFjc3AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD21gABAAAAANMtAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
      'AAAAAAAAAAAAAAAAAAAAAAAAAAAACWRlc2MAAADwAAAAIGNwcnQAAAEQAAAAJHd0cHQAAAE0AAAAFHJYWVoAAAFIAAAAFGdYWVoAAAFcAAAAFGJY'
      'WVoAAAFwAAAAFHJUUkMAAAGEAAAAIGdUUkMAAAGEAAAAIGJUUkMAAAGEAAAAIG1sdWMAAAAAAAAAAQAAAAxlblVTAAAABAAAABwAUAAzbWx1YwAA'
      'AAAAAAABAAAADGVuVVMAAAAGAAAAHABDAEMAMAAAWFlaIAAAAAAAAPbWAAEAAAAA0y1YWVogAAAAAAAAg98AAD2/////u1hZWiAAAAAAAABKvwAA'
      'sTcAAAq5WFlaIAAAAAAAACg4AAARCwAAyLlwYXJhAAAAAAADAAAAAmZmAADypwAADVkAABPQAAAKW1qgbg==';

  static Future<ui.Image> _decodeWithEngine(
    Uint8List bytes, {
    int? targetWidth,
    void Function(int width, int height)? onShrunk,
  }) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    try {
      final d = descriptor = await ui.ImageDescriptor.encoded(buffer);
      final pixels = d.width * d.height;
      if (pixels > _anyRatio && pixels > bytes.length * _maxPixelsPerByte) {
        throw FormatException('Invalid image data (${d.width} × ${d.height}, ${bytes.length} B)');
      }
      final ui.Codec codec;
      if (targetWidth != null) {
        codec = await d.instantiateCodec(targetWidth: math.min(targetWidth, d.width));
      } else {
        final (w, h) = await GpuLimits.fitted(d.width, d.height);
        if (w != d.width || h != d.height) onShrunk?.call(d.width, d.height);
        codec = await d.instantiateCodec(targetWidth: w, targetHeight: h);
      }
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  /// The engine allocates by the size stated in the file. More pixels per byte on average mean a
  /// damaged size: JPEG has at most 512, 8-bit PNG 1032.
  static const _maxPixelsPerByte = 1100;

  /// Up to 100 million pixels anything is allowed: that needs little memory, and small flat images
  /// compress better.
  static const _anyRatio = 100000000;

  /// Whether the header is that of a TIFF (`II*\0` / `MM\0*`, or `II+\0` / `MM\0+` for BigTIFF).
  static bool isTiff(Uint8List b) =>
      b.length >= 4 &&
      ((b[0] == 0x49 &&
              b[1] == 0x49 &&
              (b[2] == 0x2A || b[2] == 0x2B) &&
              b[3] == 0) ||
          (b[0] == 0x4D &&
              b[1] == 0x4D &&
              b[2] == 0 &&
              (b[3] == 0x2A || b[3] == 0x2B)));

  /// Number of TIFF files decoded by package:image, so that tests can tell the path.
  @visibleForTesting
  static int debugTiffFallbackCount = 0;

  /// Decodes the first page of a TIFF with package:image in an isolate, to 8-bit RGBA without EXIF
  /// orientation.
  ///
  /// With [targetWidth] it reduces by area averaging, never enlarges. Without it, only photos
  /// larger than the largest texture are reduced.
  static Future<ui.Image> _decodeTiff(
    Uint8List bytes,
    IccToSrgb? toSrgb, {
    int? targetWidth,
    void Function(int width, int height)? onShrunk,
  }) async {
    debugTiffFallbackCount++;
    final maxEdge = targetWidth != null ? null : GpuLimits.maxTextureSize ?? await GpuLimits.probe();
    final (rgba, w, h, shrunkFrom) = await Isolate.run(
      () => _tiffToRgba(bytes, toSrgb, targetWidth, maxEdge),
    );
    if (shrunkFrom case (final width, final height)?) onShrunk?.call(width, height);
    return _imageOf(rgba, w, h);
  }

  static Future<ui.Image> _imageOf(Uint8List rgba, int width, int height) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
    final descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: width,
      height: height,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    try {
      final codec = await descriptor.instantiateCodec();
      final frame = await codec.getNextFrame();
      codec.dispose();
      return frame.image;
    } finally {
      descriptor.dispose();
      buffer.dispose();
    }
  }

  /// The fourth value is the original size when the long edge was above [maxEdge] and the image was
  /// reduced.
  static (Uint8List, int, int, (int, int)?) _tiffToRgba(
    Uint8List bytes,
    IccToSrgb? toSrgb,
    int? targetWidth,
    int? maxEdge,
  ) {
    var image = _decodeFirstPage(bytes).convert(format: img_pkg.Format.uint8, numChannels: 4);
    (int, int)? shrunkFrom;
    if (maxEdge != null && math.max(image.width, image.height) > maxEdge) {
      final (w, h) = GpuLimits.fit(image.width, image.height, maxEdge);
      shrunkFrom = (image.width, image.height);
      image = img_pkg.copyResize(image, width: w, height: h, interpolation: img_pkg.Interpolation.average);
    }
    if (targetWidth != null && targetWidth > 0 && targetWidth < image.width) {
      image = img_pkg.copyResize(
        image,
        width: targetWidth,
        interpolation: img_pkg.Interpolation.average,
      );
    }
    final rgba = image.getBytes(order: img_pkg.ChannelOrder.rgba);
    toSrgb?.apply(rgba);
    return (rgba, image.width, image.height, shrunkFrom);
  }

  /// Reads only the first directory. In a damaged file the directories can form a loop, which
  /// `decodeTiff` would follow forever.
  static img_pkg.Image _decodeFirstPage(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    final endian = bytes[0] == 0x4D ? Endian.big : Endian.little;
    if (data.getUint16(2, endian) != 42) throw const FormatException('Invalid image data (TIFF)');
    final input = img_pkg.InputBuffer(bytes, bigEndian: endian == Endian.big);
    final page = img_pkg.TiffImage(img_pkg.InputBuffer.from(input)..offset = data.getUint32(4, endian));
    // The rows per strip may exceed the height (the whole image as one strip), and decoding
    // allocates and loops by that value.
    if (!page.tiled) page.tileHeight = math.min(page.tileHeight, page.height);
    final pixels = math.max(1.0 * page.width * page.height, 1.0 * page.tileWidth * page.tileHeight);
    final size = pixels * page.samplesPerPixel * page.bitsPerSample / 8;
    if (page.width < 1 ||
        page.height < 1 ||
        pixels > _maxTiffPixels ||
        page.bitsPerSample > 1 && size > bytes.length * _maxTiffRatio) {
      throw FormatException('Invalid image data (TIFF ${page.width} × ${page.height}, ${bytes.length} B)');
    }
    return page.decode(input);
  }

  /// 2 GB of RGBA, the limit of Skia for one image. The largest real photos (pixel shift) have
  /// about 400 million pixels.
  static const _maxTiffPixels = 1 << 29;

  /// More pixels per byte than this mean a damaged size: a flat color compresses at most 1340:1
  /// with LZW and 1032:1 with deflate.
  ///
  /// Does not apply to 1-bit images: fax compression stores a white row in one bit.
  static const _maxTiffRatio = 2000;

  /// A copy of the EXIF segment of a JPEG, from the TIFF header on. Null when there is none before
  /// the image data.
  static Uint8List? _exifBlock(Uint8List jpeg) {
    if (jpeg.length < 2 || jpeg[0] != 0xFF || jpeg[1] != 0xD8) return null;
    var at = 2;
    while (true) {
      // A marker is 0xFF, possibly repeated, followed by a byte other than 0.
      while (at < jpeg.length && jpeg[at] != 0xFF) {
        at++;
      }
      while (at < jpeg.length && jpeg[at] == 0xFF) {
        at++;
      }
      if (at + 2 >= jpeg.length) return null;
      final marker = jpeg[at++];
      if (marker == 0) continue;
      if (marker == 0xD9 || marker == 0xDA) return null;
      final length = math.max(2, jpeg[at] << 8 | jpeg[at + 1]);
      final end = math.min(at + length, jpeg.length);
      if (marker == 0xE1 && end > at + 8 && String.fromCharCodes(jpeg, at + 2, at + 8) == 'Exif\u0000\u0000') {
        return jpeg.sublist(at + 8, end);
      }
      at = end;
    }
  }

  /// Reads metadata from the EXIF of a JPEG. Null without EXIF or on failure.
  ///
  /// Reads the EXIF segment only: `decodeJpg` would decode all pixels, apply the orientation to
  /// them and clear `Orientation`, which would then always read as 1.
  static RawMetadata? readExif(Uint8List bytes) {
    try {
      final block = _exifBlock(bytes);
      if (block == null) return null;
      // As in [_decodeFirstPage]: clear the offset to the next directory at the end of the first
      // one.
      final data = ByteData.sublistView(block);
      final endian = block[0] == 0x4D ? Endian.big : Endian.little;
      final first = data.getUint32(4, endian);
      final next = first + 2 + 12 * data.getUint16(first, endian);
      if (next + 4 <= block.length) data.setUint32(next, 0, endian);
      final exif = img_pkg.ExifData.fromInputBuffer(img_pkg.InputBuffer(block));

      final ifd0 = exif.imageIfd;
      final exifIfd = exif.exifIfd;

      final make = ifd0['Make']?.toString().trim() ?? '';
      final model = ifd0['Model']?.toString().trim() ?? '';
      final orientationVal = ifd0['Orientation']?.toInt();
      final orientation =
          orientationVal != null && orientationVal >= 1 && orientationVal <= 8
          ? orientationVal
          : null;

      int iso = 0;
      double shutter = 0, aperture = 0, focal = 0;
      String lens = '';
      DateTime? ts;

      iso = exifIfd[0x8827]?.toInt() ?? 0; // PhotographicSensitivity
      if (iso == 0 || iso == 0xFFFF) {
        // Missing, or at the 16-bit limit: the real value is in RecommendedExposureIndex, ISOSpeed
        // or StandardOutputSensitivity.
        for (final tag in const [0x8832, 0x8833, 0x8831]) {
          final value = exifIfd[tag]?.toInt() ?? 0;
          if (value <= 0) continue;
          iso = value;
          break;
        }
      }
      shutter = RawMetadata.known(exifIfd[0x829A]?.toDouble()); // ExposureTime
      aperture = RawMetadata.known(exifIfd[0x829D]?.toDouble()); // FNumber
      focal = RawMetadata.known(exifIfd[0x920A]?.toDouble()); // FocalLength
      lens = exifIfd[0xA434]?.toString().trim() ?? ''; // LensModel
      final dtVal = exifIfd[0x9003]?.toString(); // DateTimeOriginal
      if (dtVal != null) ts = _parseExifDate(dtVal);

      // Every field empty or 0: no usable EXIF.
      if (make.isEmpty &&
          model.isEmpty &&
          orientation == null &&
          iso == 0 &&
          shutter == 0 &&
          aperture == 0 &&
          focal == 0 &&
          ts == null) {
        return null;
      }

      return RawMetadata(
        exifOrientation: orientation,
        iso: iso,
        shutter: shutter,
        aperture: aperture,
        focalLength: focal,
        cameraMake: make,
        cameraModel: model,
        lensModel: lens,
        timestamp: ts,
        cameraWhiteBalance: const [1, 1, 1, 1], // standard images have no RAW white balance
      );
    } catch (e) {
      debugPrint('[ImageLoader] EXIF parse failed: $e');
      return null;
    }
  }

  /// "YYYY:MM:DD HH:MM:SS" → DateTime
  static DateTime? _parseExifDate(String s) {
    try {
      final parts = s.trim().split(' ');
      if (parts.length != 2) return null;
      final d = parts[0].split(':');
      final t = parts[1].split(':');
      if (d.length != 3 || t.length != 3) return null;
      return DateTime(
        int.parse(d[0]),
        int.parse(d[1]),
        int.parse(d[2]),
        int.parse(t[0]),
        int.parse(t[1]),
        int.parse(t[2]),
      );
    } catch (_) {
      return null;
    }
  }
}
