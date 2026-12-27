import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// 图的某一边超过了 GPU 的最大纹理边长
///
/// 超限时引擎不报错：`decodeImageFromPixels` 悄悄把图缩小，`Picture.toImage` 给出另一个尺寸的图，
/// `Picture.toImageSync` 给出一张尺寸对、内容全黑的图（S3，Windows / Skia 和 Android / Impeller 都是
/// 这样）。所以要自己检查，检查不过就让这次渲染 / 这次打开失败，不输出一张错的图
class TextureTooLarge implements Exception {
  final int width;
  final int height;

  /// 探测到的最大纹理边长；还没探测时为 null（由「引擎给回的尺寸与请求的不同」发现）
  final int? maxSize;
  const TextureTooLarge(this.width, this.height, this.maxSize);

  @override
  String toString() =>
      'TextureTooLarge: $width×$height'
      '${maxSize == null ? '' : '，这台设备的最大纹理边长是 $maxSize'}';
}

/// GPU 的最大纹理边长。dart:ui 没有查询接口，只能探测：建一张 1 像素高的图，画出来读回最右端的像素
/// （[probe]，几毫秒）。第一帧之后由预热链调用一次（不在启动时碰 GPU）
abstract final class GpuLimits {
  /// 依次试这些边长（从大到小），取第一个读回正确的
  static const _candidates = [16384, 8192, 4096];

  /// 一个都不过时用的保守值
  static const _floor = 2048;

  static int? _maxTextureSize;
  static Future<int>? _probing;

  /// 测试钩子：强制最大纹理边长（分块路径、超限检查的测试用）
  @visibleForTesting
  static int? debugMaxTextureSize;

  /// 探测到的最大纹理边长；还没探测时为 null
  static int? get maxTextureSize => debugMaxTextureSize ?? _maxTextureSize;

  /// 探测一次（重复调用返回同一个结果）
  static Future<int> probe() => _probing ??= _probe().then((v) => _maxTextureSize = v);

  /// [width]×[height] 的渲染目标超过已知的上限时抛 [TextureTooLarge]。
  /// 还没探测时只查不过 [_candidates] 里最大的那个（任何设备都不会更大）
  static void check(int width, int height) {
    if (!fits(width, height)) throw TextureTooLarge(width, height, maxTextureSize);
  }

  /// [check] 过不过
  static bool fits(int width, int height) => math.max(width, height) <= (maxTextureSize ?? _candidates.first);

  /// [width]×[height] 按比例缩到一张纹理放得下；放得下的原样返回。
  /// 解码照片用：不自己缩的话，Android 的引擎把两条边各自压到上限，照片会变形
  static Future<(int, int)> fitted(int width, int height) async {
    if (maxTextureSize == null && math.max(width, height) <= _candidates.last) return (width, height);
    return fit(width, height, maxTextureSize ?? await probe());
  }

  /// [width]×[height] 按比例缩到长边不超过 [max]；不超过的原样返回
  static (int, int) fit(int width, int height, int max) {
    final long = math.max(width, height);
    if (long <= max) return (width, height);
    int scaled(int v) => math.max(1, (v * max / long).round());
    return (scaled(width), scaled(height));
  }

  /// 需要一张超过 4096 的渲染目标之前调用：先保证探测过，再检查
  static Future<void> ensureFits(int width, int height) async {
    if (maxTextureSize == null && (width > _candidates.last || height > _candidates.last)) {
      await probe();
    }
    check(width, height);
  }

  static Future<int> _probe() async {
    for (final size in _candidates) {
      if (await _works(size)) return size;
    }
    return _floor;
  }

  /// [size]×1 的图能不能原样建出来：尺寸没被改、最右端的像素读得回来
  static Future<bool> _works(int size) async {
    try {
      final px = Uint8List(size * 4);
      for (var i = 3; i < px.length; i += 4) {
        px[i] = 255;
      }
      final last = (size - 1) * 4;
      px[last] = 201;
      px[last + 1] = 102;
      px[last + 2] = 51;
      final c = Completer<ui.Image>();
      ui.decodeImageFromPixels(px, size, 1, ui.PixelFormat.rgba8888, c.complete);
      final img = await c.future;
      try {
        if (img.width != size || img.height != 1) return false;
        final r = ui.PictureRecorder();
        ui.Canvas(r).drawImageRect(
          img,
          ui.Rect.fromLTWH(size - 1.0, 0, 1, 1),
          const ui.Rect.fromLTWH(0, 0, 1, 1),
          ui.Paint(),
        );
        final pic = r.endRecording();
        final ui.Image one;
        try {
          one = await pic.toImage(1, 1);
        } finally {
          pic.dispose();
        }
        try {
          final bd = await one.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (bd == null) return false;
          return bd.getUint8(0) == 201 && bd.getUint8(1) == 102 && bd.getUint8(2) == 51;
        } finally {
          one.dispose();
        }
      } finally {
        img.dispose();
      }
    } catch (_) {
      return false;
    }
  }
}

/// 引擎按像素建图（`decodeImageFromPixels`）之后核对尺寸：给回的图不是请求的 [width]×[height]
/// 时（超过最大纹理边长被悄悄缩小），释放它并抛 [TextureTooLarge]
ui.Image checkDecodedSize(ui.Image image, int width, int height) {
  if (image.width == width && image.height == height) return image;
  image.dispose();
  throw TextureTooLarge(width, height, GpuLimits.maxTextureSize);
}
