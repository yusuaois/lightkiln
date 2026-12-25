import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img_pkg;

import '../../native/raw_bridge.dart';
import '../debug/debug_log_service.dart';

/// 图片加载：RAW LibRaw，标准图片 Flutter 原生解码
/// 产物为 8-bit sRGB ui.Image
class ImageLoader {
  ImageLoader._();

  /// 标准图片：空 metadata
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

  /// 全分辨率解码为 8-bit sRGB ui.Image
  /// 返回 (image, metadata)：JPG 读 EXIF，PNG / 失败用 emptyMetadata；metadata 的 S0 是解码出的
  /// 图像尺寸（标准图的规范空间就是 `ui.instantiateImageCodec` 的结果，见 [decodeBytes]）。
  /// EXIF 解析在 Isolate 中执行，避免主线程阻塞
  static Future<(ui.Image, RawMetadata)> decodeFull(String path) async {
    final bytes = await File(path).readAsBytes();
    final logPath = DebugLogService.instance.logFilePath;
    final metaFuture = Isolate.run(() {
      DebugLogService.setupIsolateLogging(logFilePath: logPath);
      return readExif(bytes);
    });
    final image = await decodeBytes(bytes);
    final meta = await metaFuture ?? emptyMetadata;
    return (image, meta.withS0(image.width, image.height));
  }

  /// 缩略图解码（按宽缩放到 [maxEdge]）
  static Future<ui.Image> decodeThumbnail(
    String path, {
    int maxEdge = 320,
  }) async {
    final bytes = await File(path).readAsBytes();
    return decodeBytes(bytes, targetWidth: maxEdge);
  }

  /// 标准图解码的唯一入口（全图、缩略图都走这里）。[targetWidth] 同
  /// `ui.instantiateImageCodec`：按宽缩小、保持比例，比它窄的不放大。
  ///
  /// TIFF：Flutter 在 Android 上没有 TIFF 解码器（S4：`Invalid image data`），在 Windows
  /// 上能解、不应用 EXIF 方向。Android 上 TIFF 直接用 package:image 解码；其他平台
  /// Flutter 解不了时也回退到它。package:image 解 TIFF 同样不应用方向，所以两条路径
  /// 得到同一个像素网格（S4 ①：标准图的规范空间是 Flutter 解出的网格，不按 EXIF 摆正）
  static Future<ui.Image> decodeBytes(
    Uint8List bytes, {
    int? targetWidth,
  }) async {
    final tiff = isTiff(bytes);
    if (tiff && defaultTargetPlatform == TargetPlatform.android) {
      return _decodeTiff(bytes, targetWidth: targetWidth);
    }
    try {
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: targetWidth,
        allowUpscaling: false,
      );
      final frame = await codec.getNextFrame();
      codec.dispose();
      return frame.image;
    } catch (e) {
      if (!tiff) rethrow;
      debugPrint('[ImageLoader] Flutter 解不了这个 TIFF，改用 package:image：$e');
      return _decodeTiff(bytes, targetWidth: targetWidth);
    }
  }

  /// 文件头是 TIFF（`II*\0` / `MM\0*`，BigTIFF 为 `II+\0` / `MM\0+`）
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

  /// 走 package:image 解 TIFF 的次数（测试用来确认走了哪条路径）
  @visibleForTesting
  static int debugTiffFallbackCount = 0;

  /// package:image 解 TIFF（后台 isolate）：只取第一页，转成 8 位 RGBA，不应用 EXIF 方向。
  /// 有 [targetWidth] 且比原图窄时按面积平均缩小（不放大）
  static Future<ui.Image> _decodeTiff(
    Uint8List bytes, {
    int? targetWidth,
  }) async {
    debugTiffFallbackCount++;
    final (rgba, w, h) = await Isolate.run(
      () => _tiffToRgba(bytes, targetWidth),
    );
    final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
    final descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: w,
      height: h,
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

  static (Uint8List, int, int) _tiffToRgba(Uint8List bytes, int? targetWidth) {
    final decoded = img_pkg.decodeTiff(bytes, frame: 0);
    if (decoded == null) {
      throw const FormatException('Invalid image data (TIFF)');
    }
    var image = decoded.convert(format: img_pkg.Format.uint8, numChannels: 4);
    if (targetWidth != null && targetWidth > 0 && targetWidth < image.width) {
      image = img_pkg.copyResize(
        image,
        width: targetWidth,
        interpolation: img_pkg.Interpolation.average,
      );
    }
    final rgba = image.getBytes(order: img_pkg.ChannelOrder.rgba);
    return (rgba, image.width, image.height);
  }

  /// 从 JPG 的 EXIF 读 metadata（失败/无 EXIF 返回 null）。
  ///
  /// 用 `decodeJpgExif` 只读 EXIF 段：`decodeJpg` 会完整解码一遍像素，并且把方向烘焙进像素、
  /// 清掉 `Orientation`，读出来永远是 1（spike S4 的 B2 / B3）
  static RawMetadata? readExif(Uint8List bytes) {
    try {
      final exif = img_pkg.decodeJpgExif(bytes);
      if (exif == null) return null;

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
        // 没有，或者 16 位写满了：真的数在 RecommendedExposureIndex、ISOSpeed、StandardOutputSensitivity 里的一格
        for (final tag in const [0x8832, 0x8833, 0x8831]) {
          final value = exifIfd[tag]?.toInt() ?? 0;
          if (value <= 0) continue;
          iso = value;
          break;
        }
      }
      final expVal = exifIfd[0x829A]; // ExposureTime
      if (expVal != null) shutter = expVal.toDouble();
      final fnumVal = exifIfd[0x829D]; // FNumber
      if (fnumVal != null) aperture = fnumVal.toDouble();
      final focalVal = exifIfd[0x920A]; // FocalLength
      if (focalVal != null) focal = focalVal.toDouble();
      lens = exifIfd[0xA434]?.toString().trim() ?? ''; // LensModel
      final dtVal = exifIfd[0x9003]?.toString(); // DateTimeOriginal
      if (dtVal != null) ts = _parseExifDate(dtVal);

      // 全部字段为空/0 → 视为无有效 EXIF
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
        cameraWhiteBalance: const [1, 1, 1, 1], // 标准图无 RAW 白平衡系数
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
