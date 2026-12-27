import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/geometry/source_info.dart';
import '../../native/raw_bridge.dart';
import '../../render/gpu_limits.dart';
import 'image_loader.dart';

/// Finds the canonical grid of a photo without decoding its pixels.
///
/// Needed to migrate older sidecars, to retarget synced or tethered settings, and to write a
/// sidecar for a photo that only got a rating.
/// - RAW: `lightkiln_read_metadata`, the full output size after the flip. Records AHD, the decoder of
///   exports; the preview uses PPG on the same grid.
/// - Standard images: the size from `ImageDescriptor.encoded`, reduced like the decode when too
///   large. When that fails (TIFF on Android) the image is decoded once.
///
/// Results are cached by path, because a file does not become another photo during a run. Null when
/// unreadable.
abstract final class SourceProbe {
  static final _cache = <String, SourceInfo>{};
  static final _inFlight = <String, Future<SourceInfo?>>{};

  /// Test hook: replaces the probe, since flutter_tester has no native library.
  @visibleForTesting
  static Future<SourceInfo?> Function(String path)? debugOverride;

  @visibleForTesting
  static void debugClear() {
    _cache.clear();
    _inFlight.clear();
  }

  /// The known result, from a decode or an earlier probe.
  static SourceInfo? peek(String path) => _cache[path];

  /// Records the grid of a decoded photo, which is more reliable than a probe.
  static void remember(String path, SourceInfo info) => _cache[path] = info;

  static Future<SourceInfo?> of(String path) {
    final hit = _cache[path];
    if (hit != null) return SynchronousFuture(hit);
    return _inFlight[path] ??= _probe(path).then((v) {
      _inFlight.remove(path);
      if (v != null) _cache[path] = v;
      return v;
    });
  }

  static Future<SourceInfo?> _probe(String path) async {
    final o = debugOverride;
    if (o != null) return o(path);
    try {
      if (RawFormats.isStandard(path)) return await _standard(path);
      final meta = await RawBridge.readMetadata(path);
      return meta.rawSourceInfo(
        librawVersion: librawVersion(),
        demosaic: Demosaic.ahd,
      );
    } catch (e) {
      debugPrint('[SourceProbe] $path: $e');
      return null;
    }
  }

  static Future<SourceInfo?> _standard(String path) async {
    final bytes = await File(path).readAsBytes();
    final exif = await Isolate.run(() => ImageLoader.readExif(bytes));
    int w, h;
    try {
      final buf = await ui.ImmutableBuffer.fromUint8List(bytes);
      final d = await ui.ImageDescriptor.encoded(buf);
      (w, h) = await GpuLimits.fitted(d.width, d.height);
      d.dispose();
      buf.dispose();
      // On Android package:image decodes TIFF ([ImageLoader]), so do not trust the descriptor of
      // Flutter.
      if (Platform.isAndroid && ImageLoader.isTiff(bytes)) throw StateError('tiff');
    } catch (_) {
      final img = await ImageLoader.decodeBytes(bytes);
      w = img.width;
      h = img.height;
      img.dispose();
    }
    return SourceInfo(
      w,
      h,
      orientation: SourceOrientation.flutterCodec(exif: exif?.exifOrientation),
      decoder: const SourceDecoder('flutter'),
    );
  }

  /// LibRaw version, `unknown` when the native library cannot be read, as in tests.
  static String librawVersion() {
    try {
      return RawBridge.libRawVersion();
    } catch (_) {
      return 'unknown';
    }
  }
}
