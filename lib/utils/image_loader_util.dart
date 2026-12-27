import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../services/watermark/watermark_asset_manager.dart';

/// Decodes an image, null on failure.
Future<ui.Image?> decodeImageFromBytes(Uint8List bytes) async {
  try {
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    return frame.image;
  } catch (e) {
    debugPrint('[ImageUtil] decodeImageFromBytes failed: $e');
    return null;
  }
}

/// Loads an image from the assets.
Future<ui.Image?> loadAssetImage(String assetPath) async {
  try {
    final data = await rootBundle.load(assetPath);
    return decodeImageFromBytes(data.buffer.asUint8List());
  } catch (e) {
    debugPrint('[ImageUtil] loadAssetImage "$assetPath" failed: $e');
    return null;
  }
}

/// Loads an image from the watermark folder.
Future<ui.Image?> loadWatermarkFileImage(String filePath) async {
  try {
    final bytes = await WatermarkAssetManager.readImageBytes(filePath);
    if (bytes == null) return null;
    return decodeImageFromBytes(bytes);
  } catch (e) {
    debugPrint('[ImageUtil] loadWatermarkFileImage "$filePath" failed: $e');
    return null;
  }
}
