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

  /// 性能脚本（7b 第六段 b）：代替显示基层时的滤波（默认是 `RawImage` 的 `FilterQuality.medium`，缩小显示时要 mipmap）。
  /// 量每帧换一张新的整图带来的 mipmap 生成；**开着时画面不同**，只给测量用
  static FilterQuality? debugFilterQuality;
}

class _ViewportBaseLayerState extends ConsumerState<ViewportBaseLayer> {
  late final ViewportRenderNotifier _notifier = ref.read(viewportRenderProvider.notifier);

  /// 真的挂上了（[ViewportRenderNotifier.attachBase] 调过了）：只有这时 dispose 才卸
  bool _attached = false;

  @override
  void initState() {
    super.initState();
    final n = _notifier; // 现在取好：微任务和 dispose 里不能再 ref.read
    // build 期间不能改 provider：挪到这一帧之后。还没轮到就被卸载了（同一帧里建了又拆）就不挂——那时
    // dispose 也不能卸：卸掉的会是另一个 ViewportBaseLayer 挂的那一次
    Future.microtask(() {
      if (!mounted) return;
      n.attachBase();
      _attached = true;
    });
  }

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
    // 涂抹中（只有基层时）显示实时的那一张（阶段 7b）
    final base = ref.watch(viewportRenderProvider.select((s) => s.liveBase ?? s.base));
    if (base == null) {
      return const Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    final q = ViewportBaseLayer.debugFilterQuality;
    return SizedBox.expand(
      child: q == null ? RawImage(image: base, fit: BoxFit.fill) : RawImage(image: base, fit: BoxFit.fill, filterQuality: q),
    );
  }
}
