import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/geometry/source_info.dart';
import '../../native/raw_bridge.dart';
import '../../render/gpu_limits.dart';
import 'image_loader.dart';

/// 不解码像素就拿到一张图的规范空间网格（S0，§3.1.2）：读 v1 sidecar 时迁移要用它
/// （§3.1.12「迁移链」）、同步 / 联机沿用参数要按它 retarget、只改了星级的图写 v2 文件要记下它。
///
/// - RAW：`e4pix_read_metadata`（阶段 5a 补上的 S0，按 flip 交换后的非 half-size 输出尺寸）。
///   文档记录的解码器是导出用的 AHD；预览用 PPG，网格相同（S4），几何不受影响
/// - 标准图：`ImageDescriptor.encoded` 的宽高（与 `instantiateImageCodec` 解出的网格相同，
///   S4 ①；太大的和解码时一样缩小）；读不出时（Android 上的 TIFF）完整解码一次
///
/// 结果按路径缓存（同一会话里文件不会换成另一张图）。读不出时返回 null
abstract final class SourceProbe {
  static final _cache = <String, SourceInfo>{};
  static final _inFlight = <String, Future<SourceInfo?>>{};

  /// 测试钩子：替换探测实现（flutter_tester 里没有 native 库）
  @visibleForTesting
  static Future<SourceInfo?> Function(String path)? debugOverride;

  @visibleForTesting
  static void debugClear() {
    _cache.clear();
    _inFlight.clear();
  }

  /// 已知的结果（解码过、或探测过）
  static SourceInfo? peek(String path) => _cache[path];

  /// 解码得到的网格比探测更可靠：打开图片后由图片状态记下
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
      debugPrint('[SourceProbe] $path：$e');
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
      // Android 上 TIFF 由 package:image 解码（ImageLoader），Flutter 自己的描述符不可信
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

  /// LibRaw 版本（native 库读不到时 `unknown`，例如测试）
  static String librawVersion() {
    try {
      return RawBridge.libRawVersion();
    } catch (_) {
      return 'unknown';
    }
  }
}
