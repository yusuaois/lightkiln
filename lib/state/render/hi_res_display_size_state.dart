import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/preview_zoom.dart';
import '../document/document_state.dart';
import '../interaction_state.dart';

/// 预览里画面的 displaySize（BoxFit.contain 后的逻辑尺寸）。
///
/// 由 `preview_area` 在布局时写入（microtask 延迟，避免 build 期间改 provider），
/// 供 `ViewportRenderNotifier` 选层级（`ViewTransform.displayLod` 需要 displaySize + dpr）。
class HiResDisplaySizeNotifier extends Notifier<Size?> {
  @override
  Size? build() => null;
  void set(Size? v) => state = v;
}

final hiResDisplaySizeProvider =
    NotifierProvider<HiResDisplaySizeNotifier, Size?>(
      HiResDisplaySizeNotifier.new,
    );

/// 预览视口（InteractiveViewer）的逻辑尺寸。与 [hiResDisplaySizeProvider] 一起由 `preview_area`
/// 写入；`ViewportRenderNotifier` 用它和 `viewportTransformProvider` 算出视口里看得见哪些 tile。
/// 还不知道时（null）按整张图都可见处理
class HiResViewportSizeNotifier extends Notifier<Size?> {
  @override
  Size? build() => null;
  void set(Size? v) => state = v;
}

final hiResViewportSizeProvider =
    NotifierProvider<HiResViewportSizeNotifier, Size?>(
      HiResViewportSizeNotifier.new,
    );

/// 放大到了显示照片像素的比例（[isPixelZoom]）：一个像素就是输出的一个像素的图（L0 的 tile、蒙版 tile，本身就是 L0
/// 的整图）换成最近邻，比它粗的只是占位，照旧平滑。只在跨过门槛时变，缩放途中不让显示层重建
///
/// 适应窗口时一律为假：那是看整张照片，裁得很小的照片在适应窗口时就可能已经过了门槛
final pixelZoomProvider = Provider<bool>((ref) {
  final display = ref.watch(hiResDisplaySizeProvider);
  final output = ref.watch(debouncedDocumentProvider.select((d) => d?.chain.sizeOf(GeoSpace.output)));
  final zoom = ref.watch(zoomScaleProvider);
  if (display == null || output == null || zoom <= kFitZoomTolerance) return false;
  final ratio = PreviewFrame(
    viewport: display,
    display: display,
    output: output,
    dpr: ui.PlatformDispatcher.instance.views.first.devicePixelRatio,
  ).ratioOf(zoom);
  return ratio != null && isPixelZoom(ratio);
});
