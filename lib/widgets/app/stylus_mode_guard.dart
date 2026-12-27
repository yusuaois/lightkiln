import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// Turns on stylus mode at the first stylus event (hover or down) and shows a hint once. Also
/// records once per run that this device has a stylus (`penSeenProvider`).
///
/// Works on every platform, over every widget and with every tool: it listens on the global pointer
/// route until the first stylus event. Does nothing when the hint was shown before or the user has
/// changed the switch ([StylusModeState.prompted]). The hint does not block, because a stroke may
/// be running; the mode only affects the next pointer down.
///
/// Belongs into the home of MaterialApp, because the hint uses the root ScaffoldMessenger.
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
    // Load these preferences now: pointer down reads the options synchronously.
    ref.read(pressureOptionsProvider);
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
    // Show the pressure options from now on, whether or not the hint was shown.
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
