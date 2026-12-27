import 'dart:ui' as ui;

import '../../core/models/watermark_config.dart';
import '../../utils/image_loader_util.dart';
import '../../render/watermark_geometry.dart';

/// Loads the logo of a watermark.
class WatermarkLogoLoader {
  WatermarkLogoLoader._();

  /// Loads the logo chosen in [config], null without one.
  static Future<ui.Image?> load(WatermarkConfig config) async {
    if (config.logoSource == LogoSource.custom &&
        config.customLogoPath != null) {
      return loadWatermarkFileImage(config.customLogoPath!);
    }
    if (config.logoBrand != null) {
      final path = logoAssetPath(config.logoBrand!, config.colorMode);
      return loadAssetImage(path);
    }
    return null;
  }
}
