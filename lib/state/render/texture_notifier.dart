import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Lifetime of a texture held by a [Notifier] of `ui.Image?`: releases the old texture a frame
/// later, because an overlay or another widget may still read it in the current frame.
///
/// Notifiers with asynchronous work must check for disposal themselves, as in
/// [CurveTextureNotifier].
mixin TextureNotifier on Notifier<ui.Image?> {
  /// Makes [newImage] the state and releases the old texture after the next frame.
  void updateTexture(ui.Image? newImage) {
    final old = state;
    state = newImage;
    if (old != null && old != newImage) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        try {
          old.dispose();
        } catch (_) {}
      });
    }
  }
}
