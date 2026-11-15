import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../core/color/srgb_lut.dart';
import '../native/raw_bridge.dart';
import 'gpu_limits.dart';

/// 像素格式转换：RAW 解码结果（16-bit 线性）→ 8-bit sRGB [ui.Image]
///
/// 所有重活在后台 isolate 完成，主 isolate 仅做 ui.Image 解码回调
class PixelConvert {
  PixelConvert._();

  /// RAW（16-bit 线性）→ 8-bit sRGB ui.Image，无降噪
  static Future<ui.Image> rawToImage(RawDecodedImage raw) async {
    final bytes = await Isolate.run(() {
      final lut = Uint8List.fromList(srgbLut16To8);
      return _convertWithLut(raw, lut);
    });
    return _decode(bytes, raw.width, raw.height);
  }

  // ── 内部 ──────────────────────────────────────────────────

  static Future<ui.Image> _decode(Uint8List rgba, int w, int h) async {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      rgba,
      w,
      h,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    // 超过最大纹理边长时引擎不报错、悄悄给一张缩小的图（S3）：核对尺寸
    return checkDecodedSize(await completer.future, w, h);
  }

  /// RAW 像素（16-bit 线性或 8-bit）→ 8-bit sRGB RGBA
  static Uint8List _convertWithLut(RawDecodedImage raw, Uint8List lut) {
    final src = raw.pixels;
    final w = raw.width, h = raw.height;
    final rgba = Uint8List(w * h * 4);
    if (src is Uint16List) {
      for (int i = 0, j = 0; i < src.length; i += 3, j += 4) {
        rgba[j] = lut[src[i]];
        rgba[j + 1] = lut[src[i + 1]];
        rgba[j + 2] = lut[src[i + 2]];
        rgba[j + 3] = 255;
      }
    } else if (src is Uint8List) {
      for (int i = 0, j = 0; i < src.length; i += 3, j += 4) {
        rgba[j] = src[i];
        rgba[j + 1] = src[i + 1];
        rgba[j + 2] = src[i + 2];
        rgba[j + 3] = 255;
      }
    }
    return rgba;
  }
}
