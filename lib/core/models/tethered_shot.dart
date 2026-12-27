import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../native/raw_bridge.dart';
import '../../services/image/image_loader.dart';
import '../constants/raw_formats.dart';
import '../document/document.dart';

enum ShotFlag { none, pick, reject }

/// Immutable: use copyWith to change the document or the thumbnail.
@immutable
class TetheredShot {
  final String path;
  final String filename;
  final DateTime detectedAt;
  final ui.Image? thumbnail;
  final String? error;

  /// Edits of this photo. Null without edits while the source grid is unknown, because it has no
  /// sidecar and was never opened. Opening it creates [EditDocument.original] on the decoded grid.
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

  /// Whether the photo has edits. False without a document.
  bool get hasEdits => document?.hasEdits ?? false;

  /// Thumbnails are decoded at this width because they stay in memory as long as the photo is
  /// listed.
  static const _thumbnailWidth = 512;

  /// Decodes the thumbnail of [path], at most [width] wide, or returns the error.
  ///
  /// Returns only the result, not a photo: the photo may be edited meanwhile, so the caller adds
  /// the thumbnail to its current entry in the list.
  static Future<({ui.Image? thumbnail, String? error})> loadThumbnail(
    String path, {
    int width = _thumbnailWidth,
  }) async {
    ui.Image? thumbnail;
    String? error;
    try {
      // Standard images use the same decoder as the full image (TIFF needs package:image on
      // Android).
      thumbnail = RawFormats.isStandard(path)
          ? await ImageLoader.decodeThumbnail(path, maxEdge: width)
          : await decodeEmbedded(await RawBridge.extractThumbnail(path), width: width);
    } catch (e) {
      error = e.toString();
    }
    await debugThumbnailGate?.call(path, thumbnail);
    return (thumbnail: thumbnail, error: error);
  }

  /// Test hook: awaited after a thumbnail is decoded, before it is returned.
  @visibleForTesting
  static Future<void> Function(String path, ui.Image? thumbnail)? debugThumbnailGate;

  /// Makes a thumbnail from the preview embedded in a RAW: JPEG or uncompressed 8-bit RGB, null for
  /// others.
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
