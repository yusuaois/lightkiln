import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// Shutter button for a tethered camera. Disabled while the camera is disconnected and expected
/// back.
class CameraShutterButton extends ConsumerWidget {
  const CameraShutterButton({super.key, required this.size, required this.iconSize});

  final double size, iconSize;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isWaiting = ref.watch(cameraNotifierProvider.select((s) => s.isWaiting));
    return SizedBox.square(
      dimension: size,
      child: IconButton(
        icon: Icon(Icons.camera, size: iconSize),
        tooltip: tr('cameraShutter'),
        onPressed: isWaiting ? null : () => ref.read(cameraNotifierProvider.notifier).triggerCapture(),
        padding: EdgeInsets.zero,
        style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
      ),
    );
  }
}
