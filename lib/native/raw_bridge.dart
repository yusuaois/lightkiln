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
import '../services/debug/file_facts.dart';
import 'raw_bridge_bindings.dart';

/// A full-size decode to 8-bit sRGB RGBA ([RawBridge.decodeRgba8]), in native memory.
///
/// `width × height × 4` bytes from [address], row by row, alpha = 255; 8 bytes per pixel for a
/// wide-range photo (`metadata.wide`). The receiver frees it with [RawBridge.freePixels], for
/// example through `SourcePixels.adopt(address, width, height, free: RawBridge.freePixels)`.
class RawNativeRgba8 {
  final int address;
  final int width;
  final int height;
  final RawMetadata metadata;
  const RawNativeRgba8({required this.address, required this.width, required this.height, required this.metadata});
}

/// A decoded image.
class RawDecodedImage {
  final int width;
  final int height;
  final int channels;
  final int bitsPerChannel;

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
  /// LibRaw flip bit field of a RAW, null for standard images.
  ///
  /// Bit 0 mirrors horizontally, bit 1 vertically, bit 2 transposes; this is not an EXIF value. The
  /// decoded pixels are already turned by it.
  final int? librawFlip;

  /// EXIF orientation 1–8 of a standard image, null for RAW and without the tag. For information
  /// only.
  ///
  /// The canonical grid is that of `ui.instantiateImageCodec`, which has applied it for JPEG and
  /// WebP but not for PNG and TIFF.
  final int? exifOrientation;

  /// Size of the canonical grid, null when unknown.
  ///
  /// For RAW the size of a full, oriented decode (`s0_width / s0_height` of `lightkiln_raw`), for
  /// standard images that of the decoded `ui.Image`.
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

  // Coefficients of the chromatic aberration correction.
  final double caRed;
  final double caBlue;

  // Lens data from the maker notes.
  final String lensMount; // Numeric id as a string
  final String lensFormat;
  final String cameraMount;
  final String focalType; // Numeric id
  final double minFocal;
  final double maxFocal;
  final double minFocusDistance;
  final double maxAperture;
  final double minAperture;
  final String lensMake;

  /// Whether this is a linear DNG with a wide range, merged from several RAW files. Decodes to
  /// `SourceInfo.wide` pixels.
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

  /// Returns 0, meaning unknown, for missing, negative and not finite values of shutter, aperture
  /// and focal length.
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

  /// Source description of a RAW. Null without the canonical size or when this is not a RAW.
  ///
  /// Demosaic quality: [Demosaic.ppg] for `lightkiln_decode_preview`, [Demosaic.ahd] for
  /// `lightkiln_decode_full`, none for [wide].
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

  /// Source description of a standard image on the grid it was decoded to. Null without the
  /// canonical size.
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

  /// Whether the shutter time is written in decimal seconds instead of a fraction.
  ///
  /// True from one second on, and for the camera steps 0.3, 0.4, 0.6 and 0.8 s, which are far from
  /// any unit fraction.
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
  /// Short summary for the info bar.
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

  /// EXIF text of the watermark, separated by ` | `. Empty [enabledFields] shows all fields.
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

  /// Creates the exception for a native error code. [kRawErrUnsupportedCompression] gives
  /// [RawUnsupportedCompressionException].
  factory RawDecodeException.of(int code, String message) => code == kRawErrUnsupportedCompression
      ? RawUnsupportedCompressionException(message)
      : RawDecodeException(code, message);

  @override
  String toString() => 'RawDecodeException($code): $message';
}

/// `LIGHTKILN_ERR_UNSUPPORTED_COMPRESSION` (native/raw_bridge/include/lightkiln_raw.h).
const int kRawErrUnsupportedCompression = -1003;

/// `LIGHTKILN_ERR_CANCELLED` (native/raw_bridge/include/lightkiln_raw.h).
const int kRawErrCancelled = -1005;

/// Thrown when [RawBridge.decodeRgba8] was cancelled by its [RawDecodeCancel].
class RawDecodeCancelled implements Exception {
  const RawDecodeCancelled();

  @override
  String toString() => 'RawDecodeCancelled';
}

/// Cancels one full-size decode (`LightkilnCancel` on the native side).
///
/// A decode is one synchronous native call in a background isolate, which Dart cannot stop. After
/// [cancel] it ends at its next checkpoint, frees its memory, and [RawBridge.decodeRgba8] throws
/// [RawDecodeCancelled]. Use one token per decode, and call [dispose] only after its Future has
/// completed: the native side uses the token until then.
final class RawDecodeCancel {
  Pointer<Void> _token = RawBridge._ensureLoaded().cancelNew();
  bool _requested = false;

  /// Requests the cancel. Can be called repeatedly; does nothing after [dispose].
  void cancel() {
    if (_requested || _token == nullptr) return;
    _requested = true;
    RawBridge._ensureLoaded().cancelRequest(_token);
  }

  bool get isCancelled => _requested;

  /// Frees the native token. Call it only after the decode that uses it has ended.
  void dispose() {
    if (_token == nullptr) return;
    RawBridge._ensureLoaded().cancelFree(_token);
    _token = nullptr;
  }
}

/// Thrown when LibRaw knows the file but not its compression, for example a VC-5 DNG from GoPro.
///
/// The file is not damaged: thumbnail and metadata can be read. `userErrorMessage` therefore names
/// the compression instead of reporting a failed decode.
class RawUnsupportedCompressionException extends RawDecodeException {
  RawUnsupportedCompressionException(String compression) : super(kRawErrUnsupportedCompression, compression);

  /// Name of the compression in English, from the native side, such as `JPEG XL mosaic DNG`.
  String get compression => message;

  @override
  String toString() => 'Unsupported RAW compression: $compression';
}

class RawBridge {
  RawBridge._();

  static RawBridgeBindings? _bindings;

  static RawBridgeBindings _ensureLoaded() {
    return _bindings ??= RawBridgeBindings(openLibrary());
  }

  /// Opens the native library, also for other bindings to it (`RawMergeBindings`). Each isolate opens its own.
  static DynamicLibrary openLibrary() {
    if (Platform.isWindows) {
      return DynamicLibrary.open('lightkiln_raw.dll');
    } else if (Platform.isMacOS) {
      return DynamicLibrary.open(
        '@executable_path/../Frameworks/lightkiln_raw.framework/lightkiln_raw',
      );
    } else if (Platform.isIOS) {
      return DynamicLibrary.open('lightkiln_raw.framework/lightkiln_raw');
    } else if (Platform.isLinux || Platform.isAndroid) {
      return DynamicLibrary.open('liblightkiln_raw.so');
    }
    throw UnsupportedError(
      'Platform ${Platform.operatingSystem} not supported',
    );
  }

  static String libRawVersion() {
    final b = _ensureLoaded();
    return b.version().toDartString();
  }

  /// Extracts the embedded thumbnail.
  static Future<RawDecodedImage> extractThumbnail(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(() => _extractThumbSync(path, logPath));
  }

  /// Decodes a fast preview.
  static Future<RawDecodedImage> decodePreviewFast(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(
      () => _decodeSync(path, _DecodeMode.previewFast, logPath),
    );
  }

  /// Decodes a preview.
  static Future<RawDecodedImage> decodePreview(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(() => _decodeSync(path, _DecodeMode.preview, logPath));
  }

  /// Decodes at full resolution.
  static Future<RawDecodedImage> decodeFull(String path) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(() => _decodeSync(path, _DecodeMode.full, logPath));
  }

  /// Decodes at full size to 8-bit sRGB RGBA, leaves the pixels in native memory and returns their
  /// address.
  ///
  /// Demosaics with AHD when [ahd] is set, otherwise with PPG. Byte-identical to looking up the
  /// 16-bit result of [decodePreview] or [decodeFull] in [srgbLut16To8], but the 16-bit data never
  /// leaves the native side, which lowers the peak memory.
  ///
  /// After a cancel through [cancel] it throws [RawDecodeCancelled]. The caller owns the token and
  /// disposes it once this Future has completed.
  static Future<RawNativeRgba8> decodeRgba8(String path, {required bool ahd, RawDecodeCancel? cancel}) async {
    final logPath = DebugLogService.instance.logFilePath;
    final token = cancel?._token.address ?? 0;
    final r = await Isolate.run(() => _decodeRgba8Sync(path, ahd, logPath, token));
    if (r == null) throw const RawDecodeCancelled();
    return r;
  }

  /// Function that frees [RawNativeRgba8.address] (`lightkiln_free_pixels`).
  static Pointer<NativeFinalizerFunction> get freePixels => _ensureLoaded().freePixels;

  /// Returns null when cancelled.
  static RawNativeRgba8? _decodeRgba8Sync(String path, bool ahd, String? logFilePath, int cancelToken) {
    DebugLogService.setupIsolateLogging(logFilePath: logFilePath);
    final b = _ensureLoaded();
    final done = logDecode(path, ahd ? 'ahd' : 'ppg');
    final pathPtr = path.toNativeUtf8();
    final lut = malloc<Uint8>(65536);
    Pointer<LightkilnDecodeResult>? resultPtr;
    try {
      lut.asTypedList(65536).setAll(0, srgbLut16To8);
      resultPtr = b.decodeRgba8(pathPtr, ahd ? 1 : 0, lut, Pointer<Void>.fromAddress(cancelToken));
      final r = resultPtr.ref;
      done(r);
      if (r.errorCode == kRawErrCancelled) return null;
      // Errors are thrown here; metadata is read as usual.
      final meta = _convertResult(r, isMetadataOnly: true).metadata;
      if (r.channels != (meta.wide ? 8 : 4) || r.bitsPerChannel != 8 || r.pixels == nullptr) {
        throw StateError('lightkiln_decode_rgba8 returned ${r.channels} channels with ${r.bitsPerChannel} bits');
      }
      final out = RawNativeRgba8(address: r.pixels.address, width: r.width, height: r.height, metadata: meta);
      // The pixels are handed over: clear the pointer so that freeResult does not free them.
      r.pixels = nullptr;
      return out;
    } finally {
      if (resultPtr != null) b.freeResult(resultPtr);
      malloc.free(lut);
      malloc.free(pathPtr);
    }
  }

  /// Decodes at full resolution and passes the result to [convert] in the same isolate. Returns
  /// only its result.
  ///
  /// For exports: the 16-bit result can take hundreds of MB, and this avoids copying it to a second
  /// isolate. [convert] must be a top-level function or a static method, because it is sent to the
  /// isolate.
  static Future<T> decodeFullWith<T>(
    String path,
    T Function(RawDecodedImage raw) convert,
  ) {
    final logPath = DebugLogService.instance.logFilePath;
    return Isolate.run(
      () => convert(_decodeSync(path, _DecodeMode.full, logPath)),
    );
  }

  /// Reads only the metadata.
  static Future<RawMetadata> readMetadata(String path) async {
    final logPath = DebugLogService.instance.logFilePath;
    final image = await Isolate.run(
      () => _decodeSync(path, _DecodeMode.metadata, logPath),
    );
    return image.metadata;
  }

  /// Sets the chromatic aberration correction for all later decodes.
  ///
  /// [caRed] and [caBlue] are LibRaw aber[0] and aber[2].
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

  /// Reads the lens data without decoding pixels.
  static Future<RawMetadata> readLensMetadata(String path) async {
    final logPath = DebugLogService.instance.logFilePath;
    final result = await Isolate.run(() {
      DebugLogService.setupIsolateLogging(logFilePath: logPath);
      final b = _ensureLoaded();
      final pathPtr = path.toNativeUtf8();
      Pointer<LightkilnDecodeResult>? resultPtr;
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
    Pointer<LightkilnDecodeResult>? resultPtr;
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
    final done = mode == _DecodeMode.metadata ? null : logDecode(path, mode.name);
    final pathPtr = path.toNativeUtf8();
    Pointer<LightkilnDecodeResult>? resultPtr;
    try {
      resultPtr = switch (mode) {
        _DecodeMode.previewFast => b.decodePreviewFast(pathPtr),
        _DecodeMode.preview => b.decodePreview(pathPtr),
        _DecodeMode.full => b.decodeFull(pathPtr),
        _DecodeMode.metadata => b.readMetadata(pathPtr),
      };
      done?.call(resultPtr.ref);
      return _convertResult(
        resultPtr.ref,
        isMetadataOnly: mode == _DecodeMode.metadata,
      );
    } finally {
      if (resultPtr != null) b.freeResult(resultPtr);
      malloc.free(pathPtr);
    }
  }

  /// Starts timing a decode. Call the result with the outcome, which is logged with what LibRaw says about the file.
  ///
  /// The start is not logged: the log has the photo already when it is opened, exported or merged.
  @visibleForTesting
  static void Function(LightkilnDecodeResult) logDecode(String path, String mode) {
    final watch = Stopwatch()..start();
    return (r) {
      if (r.errorCode == kRawErrCancelled) return;
      final decode = '${logName(path)}, $mode, ${watch.elapsedMilliseconds} ms';
      final description = _readFixedCString(r.descriptionBytes, 384).replaceAll(RegExp(r'\s+'), ' ');
      debugPrint(switch (r.errorCode) {
        0 => '[RawBridge] decoded $decode: $description',
        final code =>
          '[RawBridge] cannot decode $decode: ${_readFixedCString(r.errorMessageBytes, 256)} ($code), '
              '${description.isEmpty ? '' : '$description, '}${brokenFile(path)}',
      });
    };
  }

  /// Converts a native result like the decode functions do, for tests.
  @visibleForTesting
  static RawDecodedImage debugConvertResult(LightkilnDecodeResult r) => _convertResult(r, isMetadataOnly: true);

  static RawDecodedImage _convertResult(
    LightkilnDecodeResult r, {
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
      // Copy as a Uint16List.
      final ptr16 = r.pixels.cast<Uint16>();
      final count = r.pixelsSize ~/ 2;
      pixels = Uint16List.fromList(ptr16.asTypedList(count));
    } else {
      // Copy as a Uint8List.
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
      // Years have four digits: anything after 9999 is damaged and does not fit a DateTime.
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
