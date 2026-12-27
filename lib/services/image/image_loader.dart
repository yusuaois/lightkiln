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
import 'icc_to_srgb.dart';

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
  /// EXIF 解析在 Isolate 中执行，避免主线程阻塞。[onShrunk] 见 [decodeBytes]
  static Future<(ui.Image, RawMetadata)> decodeFull(
    String path, {
    void Function(int width, int height)? onShrunk,
  }) async {
    final bytes = await File(path).readAsBytes();
    final logPath = DebugLogService.instance.logFilePath;
    final metaFuture = Isolate.run(() {
      DebugLogService.setupIsolateLogging(logFilePath: logPath);
      return readExif(bytes);
    });
    final image = await decodeBytes(bytes, onShrunk: onShrunk);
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
  /// 得到同一个像素网格（S4 ①：标准图的规范空间是 Flutter 解出的网格，不按 EXIF 摆正）。
  ///
  /// 没有给 [targetWidth]、照片又比一张纹理放得下的还大时，按比例缩小（[GpuLimits.fitted]），
  /// 并用原来的宽高调一次 [onShrunk]。
  ///
  /// 照片带着不是 sRGB 的颜色配置、或者只在 EXIF 里标着 Adobe RGB 时换算成 sRGB（[IccToSrgb]）：
  /// 引擎解码时照配置换算过的不再换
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
      debugPrint('[ImageLoader] Flutter 解不了这个 TIFF，改用 package:image：$e');
      return _decodeTiff(bytes, toSrgb, targetWidth: targetWidth, onShrunk: onShrunk);
    }
    if (toSrgb == null) return image;
    final width = image.width, height = image.height;
    final Uint8List rgba;
    try {
      if (toSrgb.embedded && await _engineConverts(tiff: tiff)) return image.clone();
      rgba = Uint8List(width * height * 4);
      // 一条一条读回来换算：多占的内存只有结果这一份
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

  /// 后台换算。单独一个函数：交给那边的闭包只带着这两样
  static Future<Uint8List> _convert(Uint8List rgba, IccToSrgb toSrgb) => Isolate.run(() {
    toSrgb.apply(rgba);
    return rgba;
  });

  /// [image] 从 [top] 起的 [rows] 行画进渲染的中间图之后的像素（预乘的 RGBA）。不能直接读 [image]：Skia 的图带着
  /// 照片的颜色空间，读回来时照它换算，画进中间图时却不换算
  static Future<Uint8List> _pixelsAsDrawn(ui.Image image, int top, int rows) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImage(image, ui.Offset(0, -1.0 * top), ui.Paint()..blendMode = ui.BlendMode.src);
    final picture = recorder.endRecording();
    final ui.Image drawn;
    try {
      // 小图也等它画完再读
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

  /// 引擎解出来的图照没照颜色配置换算过：解一张 1×1、Display P3 的，看数变了没有，一次运行只量一次。
  /// JPEG、PNG、WebP 在引擎里是同一条路，缩不缩小也一样；TIFF 是系统解的，另量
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

  /// 测试钩子：当作引擎换算过（true）、没有换算过（false）；null = 量出来的
  @visibleForTesting
  static bool? debugEngineConverts;

  /// 1×1，Display P3 的 (90, 160, 110)，换算过是 (61, 162, 105)
  static const _p3Png =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAA3WlDQ1BQMwAAeNpjYGBcwgAELAoMDLl5JUVB7k4KEZFRCuyvGBiBEAwSk4sLGPCC'
      'b9cgai/rMpAOOFNSi5OB9AcgVkguKCphYGAUALJVyksKQGwTIFukCOgoINsDxE6HsGNA7CQIuwCsJiTIGchuAZmTjsROQmLn5pQmQ+0FuZgnNS80'
      'GOR9IJZhCGAwxiHPBpZ3BkIDBgZQ+KD7GyHWfJ+BwXb/////dyPEvPYzMGw0Z2Dg2okQ07BgYBDkZmA4sbMgsSgRLMQMxExpaQwMn5YzMPBGMjAI'
      'XwDqiQYAj8E8UwEgzU8AAAAMSURBVHjaY4hakAcAAsABaUKvo+IAAAAASUVORK5CYII=';

  /// 同一张图的 TIFF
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

  /// 引擎照文件里写的尺寸要内存。平均一个字节超过这么多像素的，是写坏的尺寸：JPEG 最多 512 个，8 位的 PNG 1032 个
  static const _maxPixelsPerByte = 1100;

  /// 不超过一亿像素的不看：内存要得不多，纯色的小图能压得更小
  static const _anyRatio = 100000000;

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
  /// 有 [targetWidth] 且比原图窄时按面积平均缩小（不放大）；没有给它时，比纹理放得下的还大才缩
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

  /// 第四项：长边超过 [maxEdge]、缩小了的，原来的宽高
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

  /// 只读第一张目录：目录一张指着下一张，坏文件能让它们连成圈，`decodeTiff` 会一直读下去
  static img_pkg.Image _decodeFirstPage(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    final endian = bytes[0] == 0x4D ? Endian.big : Endian.little;
    if (data.getUint16(2, endian) != 42) throw const FormatException('Invalid image data (TIFF)');
    final input = img_pkg.InputBuffer(bytes, bigEndian: endian == Endian.big);
    final page = img_pkg.TiffImage(img_pkg.InputBuffer.from(input)..offset = data.getUint32(4, endian));
    // 一条的行数可以写得比图高（整张图是一条），解码照它分配、循环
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

  /// RGBA 是 2 GB，Skia 一张图的上限。最大的真照片（像素位移拼出来的）约 4 亿像素
  static const _maxTiffPixels = 1 << 29;

  /// 像素比文件大这么多倍的，是写坏的尺寸：一片纯色 LZW 最多压到 1/1340，deflate 1/1032。
  /// 1 位的图不算：传真的压法一行白的只占 1 位，没有边
  static const _maxTiffRatio = 2000;

  /// JPEG 里 EXIF 那一段的拷贝，从 TIFF 头开始；图像数据之前没有它时为 null
  static Uint8List? _exifBlock(Uint8List jpeg) {
    if (jpeg.length < 2 || jpeg[0] != 0xFF || jpeg[1] != 0xD8) return null;
    var at = 2;
    while (true) {
      // 标记是 0xFF（可以重复）后面跟一个不是 0 的字节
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

  /// 从 JPG 的 EXIF 读 metadata（失败/无 EXIF 返回 null）。
  ///
  /// 只读 EXIF 段：`decodeJpg` 会完整解码一遍像素，并且把方向烘焙进像素、
  /// 清掉 `Orientation`，读出来永远是 1（spike S4 的 B2 / B3）
  static RawMetadata? readExif(Uint8List bytes) {
    try {
      final block = _exifBlock(bytes);
      if (block == null) return null;
      // 同 [_decodeFirstPage]：第一张目录末尾指向下一张的那一格写成 0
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
        // 没有，或者 16 位写满了：真的数在 RecommendedExposureIndex、ISOSpeed、StandardOutputSensitivity 里的一格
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
