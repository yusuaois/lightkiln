import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';

/// 进入超清模式的缩放阈值（相对屏幕 fit）
const double kHiResZoomThreshold = 1.5;

/// 退出超清模式的下沿迟滞（避免在阈值附近抖动）
const double kHiResZoomHysteresis = 1.25;

/// 是否进入超清模式：缩放超过阈值 && 有已加载的图
class HiResActiveNotifier extends Notifier<bool> {
  bool _armed = false;

  @override
  bool build() {
    ref.listen(zoomScaleProvider, (_, z) => _reconcile(z));
    ref.listen(imageNotifierProvider, (_, _) =>
        _reconcile(ref.read(zoomScaleProvider)));
    return false;
  }

  void _reconcile(double z) {
    if (!_armed && z >= kHiResZoomThreshold) _armed = true;
    if (_armed && z <= kHiResZoomHysteresis) _armed = false;
    final next = _armed && ref.read(imageNotifierProvider).value != null;
    if (next != state) state = next;
  }
}

final hiResActiveProvider = NotifierProvider<HiResActiveNotifier, bool>(
  HiResActiveNotifier.new,
);

/// 超清的源图：当前这张图可以渲染全尺寸时，是它的 [DecodedImageState.uiImage]，否则 null。
///
/// 阶段 6 子步骤 g 之前这里把 RAW 的 16 位解码结果转成一整张全尺寸的 `ui.Image` 常驻到切图。现在全尺寸的像素在
/// 内存里（[DecodedImageState.pixels]，挂在 `uiImage` 上），渲染要哪一块上传哪一块：这里只是说「可以了」——
/// 标准图一直可以（`uiImage` 就是全尺寸）；RAW 要等像素（刚打开时就有；从解码缓存取回来的要等后台重新解码）。
/// 不持有图，也不释放
class HiResSourceNotifier extends Notifier<ui.Image?> {
  @override
  ui.Image? build() {
    final st = ref.watch(imageNotifierProvider).value;
    final activePath = ref.watch(activeFilePathProvider);
    if (st == null || st.path != activePath || !st.hasFullSource) return null;
    return st.uiImage;
  }
}

final hiResSourceProvider = NotifierProvider<HiResSourceNotifier, ui.Image?>(
  HiResSourceNotifier.new,
);
