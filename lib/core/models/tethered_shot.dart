import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../native/raw_bridge.dart';
import '../../services/image/image_loader.dart';
import '../constants/raw_formats.dart';
import '../document/document.dart';

enum ShotFlag { none, pick, reject }

/// **不可变** —— 改 document / thumbnail 需要 copyWith 返回新实例
@immutable
class TetheredShot {
  final String path;
  final String filename;
  final DateTime detectedAt;
  final ui.Image? thumbnail;
  final String? error;

  /// 这张图的编辑（文档 v2）。null = 没有编辑、也还不知道源图网格（没有 sidecar、还没打开过）：
  /// 打开时按解码出的网格建 [EditDocument.original]
  final EditDocument? document;
  final int rating;
  final ShotFlag flag;

  const TetheredShot({
    required this.path,
    required this.filename,
    required this.detectedAt,
    this.thumbnail,
    this.error,
    this.document,
    this.rating = 0,
    this.flag = ShotFlag.none,
  });

  TetheredShot copyWith({
    ui.Image? thumbnail,
    String? error,
    EditDocument? document,
    bool clearDocument = false,
    int? rating,
    ShotFlag? flag,
  }) {
    return TetheredShot(
      path: path,
      filename: filename,
      detectedAt: detectedAt,
      thumbnail: thumbnail ?? this.thumbnail,
      error: error ?? this.error,
      document: clearDocument ? null : (document ?? this.document),
      rating: rating ?? this.rating,
      flag: flag ?? this.flag,
    );
  }

  /// 有没有编辑（没有文档时视为没有）
  bool get hasEdits => document?.hasEdits ?? false;

  /// 缩略图按这个宽解码：它一直留在内存里，直到照片离开列表
  static const _thumbnailWidth = 512;

  /// 解码 [path] 的缩略图，最宽 [width]；解不出时回错误。只回结果，不回照片：解码期间这张照片可能改过，
  /// 由调用方补到列表里现在的那一条上
  static Future<({ui.Image? thumbnail, String? error})> loadThumbnail(
    String path, {
    int width = _thumbnailWidth,
  }) async {
    ui.Image? thumbnail;
    String? error;
    try {
      // 标准图片：与全图同一个解码入口（Android 上 TIFF 要走 package:image）
      thumbnail = RawFormats.isStandard(path)
          ? await ImageLoader.decodeThumbnail(path, maxEdge: width)
          : await decodeEmbedded(await RawBridge.extractThumbnail(path), width: width);
    } catch (e) {
      error = e.toString();
    }
    await debugThumbnailGate?.call(path, thumbnail);
    return (thumbnail: thumbnail, error: error);
  }

  /// 测试钩子：缩略图解完之后、交回去之前等它
  @visibleForTesting
  static Future<void> Function(String path, ui.Image? thumbnail)? debugThumbnailGate;

  /// RAW 内嵌的预览 → 缩略图：JPEG，或者没有压缩的 8 位 RGB（别的格式回 null）
  @visibleForTesting
  static Future<ui.Image?> decodeEmbedded(RawDecodedImage raw, {int width = _thumbnailWidth}) async {
    final px = raw.pixels;
    if (px is! Uint8List) return null;
    if (raw.isJpegEncoded) return ImageLoader.decodeBytes(px, targetWidth: width);
    final rgba = Uint8List(raw.width * raw.height * 4);
    for (int i = 0, j = 0; i < px.length; i += 3, j += 4) {
      rgba[j] = px[i];
      rgba[j + 1] = px[i + 1];
      rgba[j + 2] = px[i + 2];
      rgba[j + 3] = 255;
    }
    final c = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      rgba,
      raw.width,
      raw.height,
      ui.PixelFormat.rgba8888,
      c.complete,
      targetWidth: math.min(raw.width, width),
    );
    return c.future;
  }

  void disposeThumbnail() => thumbnail?.dispose();

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is TetheredShot && other.path == path);

  @override
  int get hashCode => path.hashCode;
}
