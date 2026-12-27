import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/rgb_curves.dart';
import '../../../../core/models/tone_curve.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../state/providers.dart';
import 'curve_gesture_utils.dart';
import 'curve_section.dart';

/// Curve editor in portrait: a translucent scrim with a square grid over the preview. Shares its
/// gestures with [CurveSection].
class CurveOverlay extends ConsumerStatefulWidget {
  const CurveOverlay({super.key});

  @override
  ConsumerState<CurveOverlay> createState() => _CurveOverlayState();
}

class _CurveOverlayState extends ConsumerState<CurveOverlay> {
  late final DocumentNotifier _docs = ref.read(documentProvider.notifier);

  /// Fetched early, because ref.read is not allowed in dispose.
  late final CurvePointDrag _drag;

  @override
  void initState() {
    super.initState();
    _drag = CurvePointDrag(_docs, ref.read(renderSchedulerProvider));
  }

  /// How far control points extend beyond the grid.
  static const double _pointOverflow = 6.0;

  /// Channel being edited, 0 once the overlay is closed but not unmounted yet.
  static int _channelOf(ActiveOverlay overlay) => overlay is CurveActiveOverlay ? overlay.channel : 0;

  Color _channelColor(BuildContext ctx, int channel) => switch (channel) {
    1 => AppColors.curveRed,
    2 => AppColors.curveGreen,
    3 => AppColors.curveBlue,
    4 => AppColors.curveLum,
    _ => Theme.of(ctx).colorScheme.primary,
  };

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final curves = ref.watch(
      documentProvider.select(
        (s) => s.doc?.develop.curves ?? RgbCurves.identity,
      ),
    );
    // Another channel or a closed overlay: commit a running drag first.
    ref.listen(activeOverlayProvider, (_, _) => _drag.end());
    final channel = _channelOf(ref.watch(activeOverlayProvider));
    final curve = curveOfChannel(curves, channel);
    final baseColor = _channelColor(context, channel);
    final lineColor = baseColor.withValues(alpha: 0.55);

    return Stack(
      children: [
        // Transparent, but keeps gestures away from the InteractiveViewer.
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: Container(color: Colors.transparent),
          ),
        ),
        _buildCurveGrid(curve, channel, lineColor),
      ],
    );
  }

  Widget _buildCurveGrid(ToneCurve curve, int channel, Color lineColor) {
    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(48, 0, 48, 48),
        child: AspectRatio(
          aspectRatio: 1,
          child: LayoutBuilder(
            builder: (ctx, constraints) {
              final size = Size(constraints.maxWidth, constraints.maxHeight);
              return _buildGestureCurve(size, curve, channel, lineColor);
            },
          ),
        ),
      ),
    );
  }

  Widget _buildGestureCurve(Size size, ToneCurve curve, int channel, Color lineColor) {
    return GestureDetector(
      onTapUp: (d) {
        final next = handleTapUp(d.localPosition, size, curve);
        if (next != null) editCurve(_docs, channel, next);
      },
      onPanStart: (d) => _drag.start(hitTest(d.localPosition, size, curve), channel),
      onPanUpdate: (d) => _drag.update(d.localPosition, size, curve),
      onPanEnd: (_) => _drag.end(),
      onPanCancel: _drag.end,
      onLongPressStart: (d) {
        final next = handleLongPress(d.localPosition, size, curve);
        if (next != null) editCurve(_docs, channel, next);
      },
      child: OverflowBox(
        maxWidth: size.width + 2 * _pointOverflow,
        maxHeight: size.height + 2 * _pointOverflow,
        alignment: Alignment.center,
        child: SizedBox(
          width: size.width + 2 * _pointOverflow,
          height: size.height + 2 * _pointOverflow,
          child: CustomPaint(
            painter: CurvePainter(
              curve: curve,
              lineColor: lineColor,
              overflow: _pointOverflow,
              drawBackground: false,
            ),
            size: Size(
              size.width + 2 * _pointOverflow,
              size.height + 2 * _pointOverflow,
            ),
          ),
        ),
      ),
    );
  }
}
