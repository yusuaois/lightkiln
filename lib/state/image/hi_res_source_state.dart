import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';

/// 预览区正在显示的那张图的源图（[DecodedImageState.uiImage]）：基层（整图预览）用它渲染。还在打开、或者
/// 图像状态不是当前选中的文件时为 null。不持有图，也不释放
final previewSourceProvider = Provider<ui.Image?>((ref) {
  final st = ref.watch(imageNotifierProvider).value;
  final activePath = ref.watch(activeFilePathProvider);
  if (st == null || st.path != activePath) return null;
  return st.uiImage;
});

/// 比基层细的 tile 的源图：当前这张图可以渲染全尺寸时，是它的 [DecodedImageState.uiImage]，否则 null。
///
/// 阶段 6 子步骤 g 之前这里把 RAW 的 16 位解码结果转成一整张全尺寸的 `ui.Image` 常驻到切图。现在全尺寸的像素在
/// 内存里（[DecodedImageState.pixels]，挂在 `uiImage` 上），渲染要哪一块上传哪一块：这里只是说「可以了」——
/// 标准图一直可以（`uiImage` 就是全尺寸）；RAW 要等像素（刚打开时就有；从解码缓存取回来的要等重新解码）。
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
