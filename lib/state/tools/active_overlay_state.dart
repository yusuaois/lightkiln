import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../widgets/develop/sections/light/curve_micro_bar.dart';
import '../../widgets/develop/sections/light/curve_overlay.dart';
import 'color_picker_state.dart';
import 'compare_state.dart';
import 'crop_state.dart';

/// An overlay on the preview. Each subclass brings its UI through [buildOverlay] and
/// [buildMicroBar], so callers need not know which one it is.
sealed class ActiveOverlay {
  const ActiveOverlay();

  /// Widget over the preview, null for none.
  Widget? buildOverlay(BuildContext context) => null;

  /// Compact bar at the bottom, null for the normal TabBar.
  Widget? buildMicroBar(BuildContext context, VoidCallback onDone) => null;
}

/// No overlay.
class NoActiveOverlay extends ActiveOverlay {
  const NoActiveOverlay();
}

/// Curve editor: a translucent grid over the preview and a compact bar at the bottom.
class CurveActiveOverlay extends ActiveOverlay {
  /// Channel being edited: 0 = RGB, 1 = R, 2 = G, 3 = B, 4 = luminance.
  final int channel;

  const CurveActiveOverlay({this.channel = 0});

  @override
  Widget buildOverlay(BuildContext context) =>
      const Positioned.fill(child: CurveOverlay());

  @override
  Widget buildMicroBar(BuildContext context, VoidCallback onDone) =>
      CurveMicroBar(onDone: onDone);
}

// ---------------------------------------------------------------------------
// Notifier
// ---------------------------------------------------------------------------

class ActiveOverlayNotifier extends Notifier<ActiveOverlay> {
  /// The overlay covers the whole preview, so close it when crop, color picker or side-by-side
  /// compare open: they could not be reached.
  @override
  ActiveOverlay build() {
    void closeWhen(bool opened) {
      if (opened) close();
    }

    ref.listen(cropEditModeProvider, (_, on) => closeWhen(on));
    ref.listen(colorPickerModeProvider, (_, on) => closeWhen(on));
    ref.listen(compareViewModeProvider, (_, mode) => closeWhen(mode == CompareViewMode.split));
    return const NoActiveOverlay();
  }

  void open(ActiveOverlay overlay) => state = overlay;
  void close() => state = const NoActiveOverlay();

  /// Switches the channel while a [CurveActiveOverlay] is open.
  void setChannel(int ch) {
    if (state is CurveActiveOverlay) {
      state = CurveActiveOverlay(channel: ch);
    }
  }
}

final activeOverlayProvider =
    NotifierProvider<ActiveOverlayNotifier, ActiveOverlay>(
  ActiveOverlayNotifier.new,
);
