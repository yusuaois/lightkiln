import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// 主预览的基层：把 [viewportRenderProvider] 的整图（`ViewportRenderState.base`）画满。
///
/// 渲染不在这里：`ViewportRenderNotifier` 统一调度基层、盖在上面的 tile 和预加载（阶段 6 子步骤 h）。这个 widget
/// 只负责告诉它「主预览在画面上」（挂上 / 卸下），第一帧出来之前显示转圈
class ViewportBaseLayer extends ConsumerStatefulWidget {
  const ViewportBaseLayer({super.key});

  @override
  ConsumerState<ViewportBaseLayer> createState() => _ViewportBaseLayerState();
}

class _ViewportBaseLayerState extends ConsumerState<ViewportBaseLayer> {
  late final ViewportRenderNotifier _notifier = ref.read(viewportRenderProvider.notifier);

  @override
  void initState() {
    super.initState();
    // build 期间不能改 provider：挪到这一帧之后
    Future.microtask(() {
      if (mounted) _notifier.attachBase();
    });
    _attached = true;
  }

  bool _attached = false;

  @override
  void dispose() {
    if (_attached) {
      final n = _notifier;
      Future.microtask(n.detachBase);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final base = ref.watch(viewportRenderProvider.select((s) => s.base));
    if (base == null) {
      return const Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return SizedBox.expand(child: RawImage(image: base, fit: BoxFit.fill));
  }
}
