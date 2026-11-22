import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
