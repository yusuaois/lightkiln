import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/geometry/preview_zoom.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import 'preview_label.dart';

/// Zoom readout in the lower left corner of the preview, shown when zoomed in. A tap goes back to
/// fit.
///
/// It lies in the `Stack` of the preview, outside its gestures, and listens to the transform
/// itself, so only the readout rebuilds while zooming. A tap works at once: a normal one would wait
/// for the double-tap recognizer around it (which leaves fullscreen). After the reset it stays for
/// [kLinger] and swallows taps, so that the second of two quick taps does not reach the picture.
class ZoomReadout extends StatefulWidget {
  final TransformationController transform;
  final PreviewFrame frame;

  /// Goes back to fit. Returns false when it did not, during a stroke.
  final bool Function() onFit;

  /// Whether a tap by this kind of pointer counts now. Not when it comes from the palm.
  final bool Function(PointerDeviceKind kind) accepts;

  const ZoomReadout({
    super.key,
    required this.transform,
    required this.frame,
    required this.onFit,
    required this.accepts,
  });

  static const kLinger = Duration(milliseconds: 400);

  @override
  State<ZoomReadout> createState() => _ZoomReadoutState();
}

class _ZoomReadoutState extends State<ZoomReadout> {
  /// Percentage shown, null when hidden.
  int? _percent;
  Timer? _linger;

  /// Whether the current press counts.
  bool _counts = false;

  @override
  void initState() {
    super.initState();
    widget.transform.addListener(_sync);
    _percent = _now();
  }

  @override
  void didUpdateWidget(ZoomReadout old) {
    super.didUpdateWidget(old);
    if (old.transform != widget.transform) {
      old.transform.removeListener(_sync);
      widget.transform.addListener(_sync);
    }
    _percent = _now();
  }

  @override
  void dispose() {
    widget.transform.removeListener(_sync);
    _linger?.cancel();
    super.dispose();
  }

  int? _now() {
    final zoom = widget.transform.value.getMaxScaleOnAxis();
    if (zoom <= kFitZoomTolerance && _linger == null) return null;
    final ratio = widget.frame.ratioOf(zoom);
    return ratio == null ? null : (ratio * 100).round();
  }

  void _sync() {
    final next = _now();
    if (next != _percent) setState(() => _percent = next);
  }

  void _onTap() {
    if (!_counts || _linger != null || !widget.onFit()) return;
    _linger = Timer(ZoomReadout.kLinger, () {
      _linger = null;
      _sync();
    });
    _sync();
  }

  @override
  Widget build(BuildContext context) {
    final percent = _percent;
    if (percent == null) return const SizedBox.shrink();
    return RepaintBoundary(
      child: Tooltip(
        message: tr('zoomFit'),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              _EagerTapRecognizer: GestureRecognizerFactoryWithHandlers<_EagerTapRecognizer>(
                _EagerTapRecognizer.new,
                (r) => r
                  ..onTapDown = ((d) => _counts = widget.accepts(d.kind ?? PointerDeviceKind.unknown))
                  ..onTapUp = ((d) => _counts = _counts && widget.accepts(d.kind))
                  ..onTap = _onTap,
              ),
            },
            child: Container(
              height: AppSpacing.hitTouch,
              padding: const EdgeInsets.fromLTRB(AppSpacing.sm, 0, AppSpacing.sm, AppSpacing.sm),
              alignment: Alignment.bottomLeft,
              child: PreviewLabel(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.fit_screen_outlined, size: 14, color: AppColors.text),
                    const SizedBox(width: AppSpacing.xs),
                    Text('$percent%', style: AppTypography.value.copyWith(color: AppColors.text)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Tap that wins the arena on press, without waiting for a double-tap recognizer around it.
class _EagerTapRecognizer extends TapGestureRecognizer {
  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    resolve(GestureDisposition.accepted);
  }
}
