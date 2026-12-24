import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// 第一次收到笔的事件（悬停或落下）时打开触控笔模式，并提示一次；每次运行第一次收到时记下「这台设备收到过笔」
/// （`penSeenProvider`）。
///
/// 任何平台、任何控件上、不管当时选着什么工具都算：听的是指针路由的全局路由，收到第一个笔的事件之后就不再听。
/// 提示过一次、或者用户在那之前自己拨过开关（[StylusModeState.prompted]）就什么都不做。提示是不挡操作的提示条：
/// 这时可能正在画一笔，开关只对下一次落下的指针起作用，这一笔照原来的路画完。
///
/// 放在 MaterialApp 的 home 里：提示条用根上的 ScaffoldMessenger
class StylusModeGuard extends ConsumerStatefulWidget {
  const StylusModeGuard({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<StylusModeGuard> createState() => _StylusModeGuardState();
}

class _StylusModeGuardState extends ConsumerState<StylusModeGuard> {
  bool _listening = false;

  @override
  void initState() {
    super.initState();
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    _listening = true;
    // 压感的选项、平滑、「收到过笔」现在就从偏好里读：落笔时读选项是同步的，等第一笔才开始读就晚了
    ref.read(pressureOptionsProvider);
    ref.read(strokeSmoothingProvider);
    ref.read(penSeenProvider);
  }

  @override
  void dispose() {
    _stopListening();
    super.dispose();
  }

  void _stopListening() {
    if (!_listening) return;
    _listening = false;
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
  }

  void _onPointer(PointerEvent e) {
    if (e.kind != PointerDeviceKind.stylus && e.kind != PointerDeviceKind.invertedStylus) return;
    if (e is! PointerHoverEvent && e is! PointerDownEvent) return;
    _stopListening();
    // 这台设备收到过笔了（压感的选项从这时起显示）：与触控笔模式提示过没有无关
    ref.read(penSeenProvider.notifier).mark();
    _prompt();
  }

  Future<void> _prompt() async {
    final show = await ref.read(stylusModeProvider.notifier).penSeen();
    if (!show || !mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        key: const ValueKey('stylusModeOnNotice'),
        content: Text('${tr('stylusModeOnNotice')}\n${tr('stylusModePressureHint')}'),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 8),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
