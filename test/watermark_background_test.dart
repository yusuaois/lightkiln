// The text and logo of the watermark stand out from a new background color.
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('dark on a light background, light on a dark one; over the photo as before', () {
    const below = WatermarkConfig(enabled: true);
    for (final (color, mode) in [
      (Colors.white, WatermarkColorMode.dark),
      (const Color(0xFF808080), WatermarkColorMode.dark),
      (const Color(0xFF707070), WatermarkColorMode.light),
      (Colors.black, WatermarkColorMode.light),
    ]) {
      final config = below.withBackgroundColor(color);
      expect((config.backgroundColor, config.colorMode), (color, mode));
      expect(config.withBackgroundColor(Colors.white).colorMode, WatermarkColorMode.dark);
      final over = below.copyWith(infoPlacement: InfoPlacement.overlayTopLeft);
      expect(over.withBackgroundColor(color).colorMode, WatermarkColorMode.light);
    }
  });
}
