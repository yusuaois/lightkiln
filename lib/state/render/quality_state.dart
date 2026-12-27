import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../stored_setting.dart';

/// 预览质量档位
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

/// 主预览（基层）渲染用的边长：静止时、拖滑块途中的长边上限（[PreviewQualitySpec.edges]，随横竖屏不同），以及
/// 要不要按屏幕补（[matchScreen]：基层不低于画面在屏幕上占的物理像素；预览质量设成「低」时不补——那是用户
/// 明确要的省电档）。由 `preview_area` 在布局时写入，`ViewportRenderNotifier` 读
typedef PreviewEdges = ({int idle, int dragging, bool matchScreen});

class PreviewEdgesNotifier extends Notifier<PreviewEdges> {
  @override
  PreviewEdges build() => (idle: 2400, dragging: 800, matchScreen: true);
  void set(PreviewEdges v) {
    if (v != state) state = v;
  }
}

final previewEdgesProvider = NotifierProvider<PreviewEdgesNotifier, PreviewEdges>(PreviewEdgesNotifier.new);

/// 默认导出 JPEG 质量
final exportQualityProvider = NotifierProvider<StoredSetting<int>, int>(
  () => StoredSetting('export_jpeg_quality', 95, normalize: (v) => v.clamp(50, 100)),
);
