import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../stored_setting.dart';

/// Preview quality.
enum PreviewQuality { low, medium, high }

extension PreviewQualitySpec on PreviewQuality {
  (int, int) edges({required bool isVertical}) {
    switch (this) {
      case PreviewQuality.low:
        return isVertical ? (800, 400) : (1000, 500);
      case PreviewQuality.medium:
        return isVertical ? (1600, 600) : (2400, 800);
      case PreviewQuality.high:
        return isVertical ? (3200, 1000) : (5000, 1600);
    }
  }
}

final previewQualityProvider = NotifierProvider<StoredSetting<PreviewQuality>, PreviewQuality>(
  () => StoredSetting.ofEnum('preview_quality', PreviewQuality.values, PreviewQuality.medium),
);

/// Longest edges for rendering the base: idle and while dragging ([PreviewQualitySpec.edges], which
/// depends on the orientation).
///
/// [matchScreen]: the base has at least as many pixels as the picture covers on screen. Off with
/// quality "Low", which is meant to save power. Written by `preview_area` during layout and read by
/// `ViewportRenderNotifier`.
typedef PreviewEdges = ({int idle, int dragging, bool matchScreen});

class PreviewEdgesNotifier extends Notifier<PreviewEdges> {
  @override
  PreviewEdges build() => (idle: 2400, dragging: 800, matchScreen: true);
  void set(PreviewEdges v) {
    if (v != state) state = v;
  }
}

final previewEdgesProvider = NotifierProvider<PreviewEdgesNotifier, PreviewEdges>(PreviewEdgesNotifier.new);

/// Default JPEG quality for exports.
final exportQualityProvider = NotifierProvider<StoredSetting<int>, int>(
  () => StoredSetting('export_jpeg_quality', 95, normalize: (v) => v.clamp(50, 100)),
);
