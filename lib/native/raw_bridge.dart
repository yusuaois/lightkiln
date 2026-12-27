import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../core/color/srgb_lut.dart';
import '../core/geometry/source_info.dart';
import '../core/models/watermark_config.dart';
import '../services/debug/debug_log_service.dart';
import 'raw_bridge_bindings.dart';

/// 解码成 8 位 sRGB RGBA 的全尺寸结果（[RawBridge.decodeRgba8]）：像素在原生内存里，[address] 起
/// `width × height × 4` 字节（行优先，alpha = 255；`metadata.wide` 时是宽图，每个像素 8 字节）。
/// 接收方负责用 [RawBridge.freePixels] 释放（`SourcePixels.adopt(address, width, height, free: RawBridge.freePixels)`）
class RawNativeRgba8 {
  final int address;
  final int width;
  final int height;
  final RawMetadata metadata;
  const RawNativeRgba8({required this.address, required this.width, required this.height, required this.metadata});
}

/// 解码后图像
class RawDecodedImage {
  final int width;
  final int height;
  final int channels;
  final int bitsPerChannel;

  /// 像素数据
  final TypedData pixels;

  final RawMetadata metadata;

  final bool isJpegEncoded;

  const RawDecodedImage({
    required this.width,
    required this.height,
    required this.channels,
    required this.bitsPerChannel,
    required this.pixels,
    required this.metadata,
    this.isJpegEncoded = false,
  });

  int get pixelCount => width * height;
}

class RawMetadata {
  /// RAW：LibRaw 的 flip 位域（`imgdata.sizes.flip`，bit0 水平镜像、bit1 垂直镜像、bit2 转置；
  /// 实际见到 0 / 3 / 5 / 6），**不是** EXIF 1-8。解码输出已经按它摆正（spike S4 ②）。
  /// 标准图为 null
  final int? librawFlip;

  /// 标准图：文件里的 EXIF Orientation 原值（1-8；没有时为 null）。只是记录：标准图的规范空间
  /// 是 `ui.instantiateImageCodec` 解出的网格，JPEG / WebP 已经按它摆正，PNG / TIFF 没有
  /// （spike S4 ①）。RAW 为 null
  final int? exifOrientation;

  /// 规范空间 C 的网格（S0）：RAW 是非 half-size 解码、按 flip 摆正后的尺寸
  /// （`e4pix_raw` 的 `s0_width / s0_height`，与解码输出相同）；标准图是解码出的 `ui.Image` 尺寸。
  /// 不知道时为 null（例如只读了 EXIF 的标准图）
  final int? s0Width;
  final int? s0Height;
  final int iso;
  final double shutter; // seconds
  final double aperture; // f-number
  final double focalLength; // mm
  final String cameraMake;
  final String cameraModel;
  final String lensModel;
  final DateTime? timestamp;
  final List<double> cameraWhiteBalance; // [R, G1, B, G2]

  // CA 校正系数
  final double caRed;
  final double caBlue;

  // 镜头元数据（来自 makernotes）
  final String lensMount; // 数字ID字符串
  final String lensFormat;
  final String cameraMount;
  final String focalType; // 数字ID
  final double minFocal;
  final double maxFocal;
  final double minFocusDistance;
  final double maxAperture;
  final double minAperture;
  final String lensMake;

  /// 宽范围的线性 DNG（几张 RAW 合成出来的），解出来的是 `SourceInfo.wide` 的像素
  final bool wide;

  const RawMetadata({
    this.librawFlip,
    this.exifOrientation,
    this.s0Width,
    this.s0Height,
    required this.iso,
    required this.shutter,
    required this.aperture,
    required this.focalLength,
    required this.cameraMake,
    required this.cameraModel,
    required this.lensModel,
    required this.timestamp,
    required this.cameraWhiteBalance,
    this.caRed = 0.0,
    this.caBlue = 0.0,
    this.lensMount = '',
    this.lensFormat = '',
    this.cameraMount = '',
    this.focalType = '',
    this.minFocal = 0.0,
    this.maxFocal = 0.0,
    this.minFocusDistance = 0.0,
    this.maxAperture = 0.0,
    this.minAperture = 0.0,
    this.lensMake = '',
    this.wide = false,
  });

  /// 照片里写的快门、光圈、焦距：没有的、负的、不是有限的数都是不知道，记作 0
  static double known(double? value) => value != null && value > 0 && value.isFinite ? value : 0;

  RawMetadata withS0(int width, int height) => RawMetadata(
    librawFlip: librawFlip,
    exifOrientation: exifOrientation,
    s0Width: width,
    s0Height: height,
    iso: iso,
    shutter: shutter,
    aperture: aperture,
    focalLength: focalLength,
    cameraMake: cameraMake,
    cameraModel: cameraModel,
    lensModel: lensModel,
    timestamp: timestamp,
    cameraWhiteBalance: cameraWhiteBalance,
    caRed: caRed,
    caBlue: caBlue,
    lensMount: lensMount,
    lensFormat: lensFormat,
    cameraMount: cameraMount,
    focalType: focalType,
    minFocal: minFocal,
    maxFocal: maxFocal,
    minFocusDistance: minFocusDistance,
    maxAperture: maxAperture,
    minAperture: minAperture,
    lensMake: lensMake,
    wide: wide,
  );

  /// RAW 的源图描述（规范空间 C）：S0 宽高、LibRaw 默认方向约定、解码器版本和去马赛克质量（[wide] 的没有）
  /// （[Demosaic.ppg] = `e4pix_decode_preview`，[Demosaic.ahd] = `e4pix_decode_full`）。
  /// 没有 S0 或不是 RAW 时为 null
  SourceInfo? rawSourceInfo({
    required String librawVersion,
    required String demosaic,
  }) {
    final w = s0Width, h = s0Height, flip = librawFlip;
    if (w == null || h == null || flip == null || w <= 0 || h <= 0) return null;
    return SourceInfo(
      w,
      h,
      orientation: SourceOrientation.libraw(flip),
      decoder: wide ? SourceDecoder.wide(librawVersion) : SourceDecoder.libraw(librawVersion, demosaic),
    );
  }

  /// 标准图的源图描述：S0 = 解码出的网格（`instantiateImageCodec` 的结果，Android 上的 TIFF
  /// 由 package:image 解出同样的网格），EXIF 方向只记录原值。没有 S0 时为 null
  SourceInfo? standardSourceInfo() {
    final w = s0Width, h = s0Height;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return SourceInfo(
      w,
      h,
      orientation: SourceOrientation.flutterCodec(exif: exifOrientation),
      decoder: const SourceDecoder('flutter'),
    );
  }

  String get shutterDisplay {
    if (shutter <= 0) return '—';
    if (shutterInSeconds) return '${shutter.toStringAsFixed(1)}s';
    return '1/${(1 / shutter).round()}';
  }

  /// 快门写成小数的秒，不写成几分之一：一秒以上的，和相机上 0.3、0.4、0.6、0.8 秒这几档，它们离整的几分之一差得远
  bool get shutterInSeconds {
    if (shutter >= 1) return true;
    if (shutter <= 0.26) return false;
    final parts = 1 / shutter, whole = parts.round();
    return whole == 1 || (parts / whole - 1).abs() > 0.02;
  }

  @override
  String toString() =>
      '$cameraMake $cameraModel | ISO $iso | $shutterDisplay | f/$aperture | ${focalLength.toStringAsFixed(0)}mm';
}

extension RawMetadataSummary on RawMetadata {
  /// 简短摘要（用于 Info Bar）
  String get summary {
    final parts = <String>[];
    final model = cameraModel.trim();
    if (model.isNotEmpty) parts.add(model);
    if (iso > 0) parts.add('ISO $iso');
    if (shutter > 0) parts.add(shutterDisplay);
    if (aperture > 0) parts.add('f/${aperture.toStringAsFixed(1)}');
    if (focalLength > 0) parts.add('${focalLength.toStringAsFixed(0)}mm');
    return parts.join(' · ');
  }

  /// 水印 EXIF 文本（支持字段选择）
  ///
  /// [enabledFields] 为空时显示全部字段
  /// 分隔符为 ` | `，与信息栏的 ` · ` 区分开
  String watermarkExif({Set<ExifField> enabledFields = const {}}) {
    final showAll = enabledFields.isEmpty;
    final parts = <String>[];
    final cam = cameraModel.trim();

    if ((showAll || enabledFields.contains(ExifField.cameraModel)) &&
        cam.isNotEmpty) {
      parts.add(cam);
    }
    if (showAll || enabledFields.contains(ExifField.lensModel)) {
      final lens = lensModel.trim();
      if (lens.isNotEmpty && lens != cam) parts.add(lens);
    }
    if ((showAll || enabledFields.contains(ExifField.iso)) && iso > 0) {
      parts.add('ISO $iso');
    }
    if ((showAll || enabledFields.contains(ExifField.aperture)) &&
        aperture > 0) {
      parts.add('f/${aperture.toStringAsFixed(1)}');
    }
    if ((showAll || enabledFields.contains(ExifField.shutter)) && shutter > 0) {
      parts.add(shutterDisplay);
    }
    if ((showAll || enabledFields.contains(ExifField.focalLength)) &&
        focalLength > 0) {
      parts.add('${focalLength.toStringAsFixed(0)}mm');
    }
    return parts.isEmpty ? '' : parts.join(' | ');
  }
}

class RawDecodeException implements Exception {
  final int code;
  final String message;
  RawDecodeException(this.code, this.message);

  /// 原生侧的错误码和说明 → 异常（[kRawErrUnsupportedCompression] 是 [RawUnsupportedCompressionException]）
  factory RawDecodeException.of(int code, String message) => code == kRawErrUnsupportedCompression
      ? RawUnsupportedCompressionException(message)
      : RawDecodeException(code, message);

  @override
  String toString() => 'RawDecodeException($code): $message';
}

/// `E4PIX_ERR_UNSUPPORTED_COMPRESSION`（native/raw_bridge/include/e4pix_raw.h）
const int kRawErrUnsupportedCompression = -1003;

/// `E4PIX_ERR_CANCELLED`（native/raw_bridge/include/e4pix_raw.h）
const int kRawErrCancelled = -1005;

/// [RawBridge.decodeRgba8] 被它的 [RawDecodeCancel] 取消了
class RawDecodeCancelled implements Exception {
  const RawDecodeCancelled();

  @override
  String toString() => 'RawDecodeCancelled';
}

/// 一次全尺寸解码的取消令牌（原生侧的 `E4pixCancel`）。
///
/// 解码在后台 isolate 里是一次同步的原生调用，Dart 这边停不了它；[cancel] 让原生侧在下一个检查点（unpack 的
/// 每一行、去马赛克的各个阶段之间、AHD 的每一条带、转 8 位的每 100 万像素）结束，已经分配的内存都放掉，
/// [RawBridge.decodeRgba8] 以 [RawDecodeCancelled] 结束。一个令牌只给一次解码用；那次解码的 Future 完成之后
/// 调 [dispose]（之前调的话原生侧还在用它）
final class RawDecodeCancel {
  Pointer<Void> _token = RawBridge._ensureLoaded().cancelNew();
  bool _requested = false;

  /// 请求取消。可以调多次；[dispose] 之后调没有效果
  void cancel() {
    if (_requested || _token == nullptr) return;
    _requested = true;
    RawBridge._ensureLoaded().cancelRequest(_token);
  }

  bool get isCancelled => _requested;

  /// 释放原生侧的令牌。用它的解码已经结束之后才能调
  void dispose() {
    if (_token == nullptr) return;
    RawBridge._ensureLoaded().cancelFree(_token);
    _token = nullptr;
  }
}

/// LibRaw 认得这个文件，但不支持它用的压缩格式（例：Nikon Z 8 / Z 9 / Z f 的高效压缩 HE / HE*）。
/// 文件本身没有坏：缩略图、元数据都读得出来，只是解不出像素。界面上按「文件名 + 不支持这种压缩格式」提示
/// （`userErrorMessage`），不是笼统的解码失败
class RawUnsupportedCompressionException extends RawDecodeException {
  RawUnsupportedCompressionException(String compression) : super(kRawErrUnsupportedCompression, compression);

  /// 压缩格式的名字（原生侧给的，英文），例如 `Nikon High Efficiency (HE / HE*)`
  String get compression => message;

  @override
  String toString() => 'Unsupported RAW compression: $compression';
}

class RawBridge {
  RawBridge._();

  static RawBridgeBindings? _bindings;

  static RawBridgeBindings _ensureLoaded() {
    if (_bindings != null) return _bindings!;
    debugPrint('[RawBridge] Loading native library...');
    _bindings = RawBridgeBindings(_openLibrary());
    debugPrint(
      '[RawBridge] Native library loaded. '
      'LibRaw ${_bindings!.version().toDartString()}',
    );
    return _bindings!;
  }

  /// 原生库：同一个库的别的绑定（`RawMergeBindings`）用。每个 isolate 各开各的，不打日志
  static DynamicLibrary openLibrary() => _openLibrary(log: false);

  static DynamicLibrary _openLibrary({bool log = true}) {
    if (Platform.isWindows) {
      if (log) debugPrint('[RawBridge] Opening e4pix_raw.dll');
      return DynamicLibrary.open('e4pix_raw.dll');
    } else if (Platform.isMacOS) {
      if (log) debugPrint('[RawBridge] Opening e4pix_raw.framework');
      return DynamicLibrary.open(
        '@executable_path/../Frameworks/e4pix_raw.framework/e4pix_raw',
      );
    } else if (Platform.isLinux) {
      if (log) debugPrint('[RawBridge] Opening libe4pix_raw.so');
      return DynamicLibrary.open('libe4pix_raw.so');
    } else if (Platform.isAndroid) {
      if (log) debugPrint('[RawBridge] Opening libe4pix_raw.so (Android)');
      return DynamicLibrary.open('libe4pix_raw.so');
    }
    throw UnsupportedError(
      'Platform ${Platform.operatingSystem} not supported',
    );
  }

  static String libRawVersion() {
    final b = _ensureLoaded();
    return b.version().toDartString();
  }

  /// 提取内嵌缩略图
  static Future<RawDecodedImage> extractThumbnail(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(() => _extractThumbSync(path, logPath));
  }

  /// 快速预览
  static Future<RawDecodedImage> decodePreviewFast(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(
      () => _decodeSync(path, _DecodeMode.previewFast, logPath),
    );
  }

  /// 解码预览
  static Future<RawDecodedImage> decodePreview(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(() => _decodeSync(path, _DecodeMode.preview, logPath));
  }

  /// 解码全分辨率
  static Future<RawDecodedImage> decodeFull(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(() => _decodeSync(path, _DecodeMode.full, logPath));
  }

  /// 全尺寸解码成 8 位 sRGB 的 RGBA，像素留在原生内存里，只把地址传回来（阶段 6 子步骤 g）。
  /// [ahd]：去马赛克用 AHD（否则 PPG）。
  ///
  /// 像素与「[decodePreview] / [decodeFull] 的 16 位结果查 [srgbLut16To8]」逐字节相同（原生侧查的是同一张表），
  /// 但 16 位的那一份不离开原生侧、也不进 Dart 堆：解码阶段的峰值从每像素 22 字节降到 16，之后一直是 4
  /// （原来 16 位结果 6 字节 + 转换时发给另一个 isolate 的拷贝 6 字节 + 8 位结果 4 字节）
  ///
  /// [cancel]：可以中途取消（换图了，结果不会再用）；取消后以 [RawDecodeCancelled] 结束。令牌归调用方：这个
  /// Future 完成之后由调用方 `dispose`
  static Future<RawNativeRgba8> decodeRgba8(String path, {required bool ahd, RawDecodeCancel? cancel}) async {
    final logPath = DebugLogService.instance.logFilePath;
    final token = cancel?._token.address ?? 0;
    final r = await Isolate.run(() => _decodeRgba8Sync(path, ahd, logPath, token));
    if (r == null) throw const RawDecodeCancelled();
    return r;
  }

  /// 释放 [RawNativeRgba8.address] 的函数（`e4pix_free_pixels`）
  static Pointer<NativeFinalizerFunction> get freePixels => _ensureLoaded().freePixels;

  /// null = 被取消了
  static RawNativeRgba8? _decodeRgba8Sync(String path, bool ahd, String? logFilePath, int cancelToken) {
    DebugLogService.setupIsolateLogging(logFilePath: logFilePath);
    final b = _ensureLoaded();
    final sw = Stopwatch()..start();
    final pathPtr = path.toNativeUtf8();
    final lut = malloc<Uint8>(65536);
    Pointer<E4pixDecodeResult>? resultPtr;
    try {
      lut.asTypedList(65536).setAll(0, srgbLut16To8);
      resultPtr = b.decodeRgba8(pathPtr, ahd ? 1 : 0, lut, Pointer<Void>.fromAddress(cancelToken));
      sw.stop();
      final r = resultPtr.ref;
      debugPrint(
        '[RawBridge] rgba8 ${ahd ? 'ahd' : 'ppg'}: ${sw.elapsedMilliseconds}ms '
        '${r.errorCode == kRawErrCancelled ? 'cancelled ' : ''}(${path.split('/').last})',
      );
      if (r.errorCode == kRawErrCancelled) return null;
      // 出错时在这里抛；元数据照常读
      final meta = _convertResult(r, isMetadataOnly: true).metadata;
      if (r.channels != (meta.wide ? 8 : 4) || r.bitsPerChannel != 8 || r.pixels == nullptr) {
        throw StateError('e4pix_decode_rgba8 返回了 ${r.channels} 通道 ${r.bitsPerChannel} 位');
      }
      final out = RawNativeRgba8(address: r.pixels.address, width: r.width, height: r.height, metadata: meta);
      // 像素交出去了：结果结构里置空，freeResult 不再释放它
      r.pixels = nullptr;
      return out;
    } finally {
      if (resultPtr != null) b.freeResult(resultPtr);
      malloc.free(lut);
      malloc.free(pathPtr);
    }
  }

  /// 解码全分辨率，并在同一个后台 isolate 里把结果交给 [convert]，只把它的返回值传回来。
  ///
  /// 导出用（阶段 6 子步骤 f）：16 位的解码结果（61MP 是 366 MB）不离开解码的 isolate，在那里直接转成要用的
  /// 格式。分两步的话（先 [decodeFull]，再另开 isolate 转换）这份数据要整份拷给第二个 isolate，转换和上传
  /// 纹理期间主 isolate 还一直拿着它。[convert] 必须是顶层函数或静态方法（要发给 isolate）
  static Future<T> decodeFullWith<T>(
    String path,
    T Function(RawDecodedImage raw) convert,
  ) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(
      () => convert(_decodeSync(path, _DecodeMode.full, logPath)),
    );
  }

  /// 仅元数据
  static Future<RawMetadata> readMetadata(String path) async {
    final logPath = DebugLogService.instance.logFilePath;
    final image = await Isolate.run(
      () => _decodeSync(path, _DecodeMode.metadata, logPath),
    );
    return image.metadata;
  }

  /// 设置 CA 色差校正参数（全局，影响后续所有 decode）
  /// [caRed] / [caBlue] 对应 LibRaw aber[0] / aber[2]
  static void setCaCorrection({
    required bool enabled,
    double caRed = 1.0,
    double caBlue = 1.0,
  }) {
    debugPrint(
      '[RawBridge] setCaCorrection: '
      'enabled=$enabled, caRed=$caRed, caBlue=$caBlue',
    );
    _ensureLoaded().setCaCorrection(enabled ? 1 : 0, caRed, caBlue);
  }

  /// 读取镜头元数据（不解码像素）
  static Future<RawMetadata> readLensMetadata(String path) async {
    final logPath = DebugLogService.instance.logFilePath;
    final result = await Isolate.run(() {
      DebugLogService.setupIsolateLogging(logFilePath: logPath);
      final b = _ensureLoaded();
      final pathPtr = path.toNativeUtf8();
      Pointer<E4pixDecodeResult>? resultPtr;
      try {
        resultPtr = b.readLensMetadata(pathPtr);
        return _convertResult(resultPtr.ref, isMetadataOnly: true);
      } finally {
        if (resultPtr != null) b.freeResult(resultPtr);
        malloc.free(pathPtr);
      }
    });
    return result.metadata;
  }

  static RawDecodedImage _extractThumbSync(String path, String? logFilePath) {
    DebugLogService.setupIsolateLogging(logFilePath: logFilePath);
    final b = _ensureLoaded();
    final pathPtr = path.toNativeUtf8();
    Pointer<E4pixDecodeResult>? resultPtr;
    try {
      resultPtr = b.extractThumb(pathPtr);
      return _convertResult(resultPtr.ref, isThumb: true);
    } finally {
      if (resultPtr != null) b.freeResult(resultPtr);
      malloc.free(pathPtr);
    }
  }

  static RawDecodedImage _decodeSync(
    String path,
    _DecodeMode mode,
    String? logFilePath,
  ) {
    DebugLogService.setupIsolateLogging(logFilePath: logFilePath);
    final b = _ensureLoaded();
    final sw = Stopwatch()..start();
    final pathPtr = path.toNativeUtf8();
    Pointer<E4pixDecodeResult>? resultPtr;
    try {
      resultPtr = switch (mode) {
        _DecodeMode.previewFast => b.decodePreviewFast(pathPtr),
        _DecodeMode.preview => b.decodePreview(pathPtr),
        _DecodeMode.full => b.decodeFull(pathPtr),
        _DecodeMode.metadata => b.readMetadata(pathPtr),
      };
      sw.stop();
      debugPrint(
        '[RawBridge] ${mode.name}: ${sw.elapsedMilliseconds}ms '
        '(${path.split('/').last})',
      );
      return _convertResult(
        resultPtr.ref,
        isMetadataOnly: mode == _DecodeMode.metadata,
      );
    } finally {
      if (resultPtr != null) b.freeResult(resultPtr);
      malloc.free(pathPtr);
    }
  }

  /// 测试用：原生侧返回的结构 → 解码结果或异常（与各解码入口走的是同一段）
  @visibleForTesting
  static RawDecodedImage debugConvertResult(E4pixDecodeResult r) => _convertResult(r, isMetadataOnly: true);

  static RawDecodedImage _convertResult(
    E4pixDecodeResult r, {
    bool isThumb = false,
    bool isMetadataOnly = false,
  }) {
    if (r.errorCode != 0) {
      throw RawDecodeException.of(
        r.errorCode,
        _readFixedCString(r.errorMessageBytes, 256),
      );
    }

    final TypedData pixels;
    if (isMetadataOnly) {
      pixels = Uint8List(0);
    } else if (r.bitsPerChannel == 16) {
      // 拷贝Uint16List
      final ptr16 = r.pixels.cast<Uint16>();
      final count = r.pixelsSize ~/ 2;
      pixels = Uint16List.fromList(ptr16.asTypedList(count));
    } else {
      // 拷贝Uint8List
      pixels = Uint8List.fromList(r.pixels.asTypedList(r.pixelsSize));
    }

    final metadata = RawMetadata(
      librawFlip: r.orientation,
      s0Width: r.s0Width > 0 ? r.s0Width : null,
      s0Height: r.s0Height > 0 ? r.s0Height : null,
      iso: r.iso,
      shutter: RawMetadata.known(r.shutter),
      aperture: RawMetadata.known(r.aperture),
      focalLength: RawMetadata.known(r.focalLength),
      cameraMake: _readFixedCString(r.cameraMakeBytes, 64),
      cameraModel: _readFixedCString(r.cameraModelBytes, 64),
      lensModel: _readFixedCString(r.lensModelBytes, 128),
      // 年份是四位数：9999 年以后的是写坏的，DateTime 也放不下
      timestamp: r.timestamp > 0 && r.timestamp < 253402300800
          ? DateTime.fromMillisecondsSinceEpoch(r.timestamp * 1000, isUtc: true)
          : null,
      cameraWhiteBalance: List.generate(4, (i) => r.camMul[i]),
      caRed: r.caRed,
      caBlue: r.caBlue,
      lensMount: _readFixedCString(r.lensMountBytes, 32),
      lensFormat: _readFixedCString(r.lensFormatBytes, 16),
      cameraMount: _readFixedCString(r.cameraMountBytes, 32),
      focalType: _readFixedCString(r.focalTypeBytes, 16),
      minFocal: RawMetadata.known(r.minFocal),
      maxFocal: RawMetadata.known(r.maxFocal),
      minFocusDistance: RawMetadata.known(r.minFocusDistance),
      maxAperture: RawMetadata.known(r.maxAperture),
      minAperture: RawMetadata.known(r.minAperture),
      lensMake: _readFixedCString(r.lensMakeBytes, 128),
      wide: r.wide != 0,
    );

    return RawDecodedImage(
      width: r.width,
      height: r.height,
      channels: r.channels,
      bitsPerChannel: r.bitsPerChannel,
      pixels: pixels,
      metadata: metadata,
      isJpegEncoded: isThumb && r.thumbFormat == 1,
    );
  }

  static String _readFixedCString(Array<Uint8> arr, int maxLen) {
    final bytes = <int>[];
    for (int i = 0; i < maxLen; i++) {
      final b = arr[i];
      if (b == 0) break;
      bytes.add(b);
    }
    return String.fromCharCodes(bytes);
  }
}

enum _DecodeMode { previewFast, preview, full, metadata }
