import 'dart:async';
import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/preview_zoom.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../state/providers.dart';
import 'brush_cursor.dart';
import 'preview_label.dart';

/// Brush hint: shows the size of the brush and the current values while size or hardness changes,
/// and fades out [kStay] after the last change. Also tells at the touch point that a history source
/// is missing. See [BrushHudNotifier] for what triggers it.
///
/// Covers the preview area without zooming with the picture, ignores pointers, and has a repaint
/// boundary, so fading does not repaint the photo. When the brush ring is visible, only the numbers
/// are added next to it. With a crosshair, no cursor or a ring centered outside the preview, the
/// hint draws the ring too. The active brush reports its cursor ([ActiveBrush.cursor]).
class BrushHud extends ConsumerStatefulWidget {
  final TransformationController transform;
  final PreviewFrame frame;

  /// Edges that the numbers must avoid, such as the system insets in fullscreen.
  final EdgeInsets inset;

  const BrushHud({
    super.key,
    required this.transform,
    required this.frame,
    this.inset = EdgeInsets.zero,
  });

  static const kStay = Duration(seconds: 1), kMessageStay = Duration(seconds: 2);
  static const kFade = Duration(milliseconds: 200);

  @override
  ConsumerState<BrushHud> createState() => _BrushHudState();
}

class _BrushHudState extends ConsumerState<BrushHud> with SingleTickerProviderStateMixin {
  late final AnimationController _fade;
  Timer? _stay;

  /// The notice shown, or null. Hiding only makes it transparent instead of rebuilding: the preview
  /// is laid out in a `LayoutBuilder`, and a rebuild here would repaint the whole photo.
  BrushHudNotice? _notice;
  String _text = '';
  ActiveBrush? _brush;

  /// Point on the photo that the hint refers to (local coordinates of the brush overlay), and the
  /// brush tip there, null when it cannot be computed.
  Offset _at = Offset.zero;
  BrushTip? _tip;

  /// Whether the ring is drawn here, and whether it is in the center of the preview instead of at
  /// the cursor.
  bool _drawsRing = false, _centered = false;

  @override
  void initState() {
    super.initState();
    _fade = AnimationController(vsync: this, duration: BrushHud.kFade)
      ..addStatusListener((s) {
        if (s == AnimationStatus.dismissed) _clear();
      });
  }

  @override
  void didUpdateWidget(BrushHud old) {
    super.didUpdateWidget(old);
    if (_notice != null && old.frame != widget.frame) _place(fresh: false);
  }

  @override
  void dispose() {
    _reset();
    _fade.dispose();
    super.dispose();
  }

  void _show(BrushHudNotice? notice) {
    final brush = ref.read(activeBrushProvider).current;
    if (notice == null || brush == null) return _clear();
    if (!identical(brush, _brush)) {
      _reset();
      _brush = brush;
      brush.cursorChanges.addListener(_moved);
      widget.transform.addListener(_moved);
    }
    _notice = notice;
    _text = switch (notice.kind) {
      BrushHudKind.size => tr('brushHudSize', args: [brush.sizeText]),
      BrushHudKind.hardness => tr('brushHudHardness', args: [brush.hardnessText]),
      BrushHudKind.noSource => tr('historyBrushNoSource'),
    };
    _place(fresh: true);
    _fade.value = 1;
    _stay?.cancel();
    _stay = Timer(
      notice.kind == BrushHudKind.noSource ? BrushHud.kMessageStay : BrushHud.kStay,
      () => _fade.reverse(),
    );
    setState(() {});
  }

  void _reset() {
    _notice = null;
    _fade.stop();
    _stay?.cancel();
    _brush?.cursorChanges.removeListener(_moved);
    if (_brush != null) widget.transform.removeListener(_moved);
    _brush = null;
  }

  void _clear() {
    if (_notice == null) return;
    _reset();
    _fade.value = 0;
  }

  /// The cursor or the picture has moved.
  void _moved() {
    if (_notice == null) return;
    // The brush is gone or a click tool is active: nothing to show.
    if (!identical(ref.read(activeBrushProvider).current, _brush)) return _clear();
    setState(() => _place(fresh: false));
  }

  /// Places the hint. [fresh] means the values have just changed. Otherwise a hint whose ring is
  /// gone (the stylus left) stays where it was.
  void _place({required bool fresh}) {
    final brush = _brush!, frame = widget.frame, m = widget.transform.value;
    if (_notice?.at case final at?) {
      _at = at;
      _tip = null;
      _drawsRing = false;
      return;
    }
    final cursor = brush.cursor;
    if (cursor != null && (Offset.zero & frame.viewport).contains(frame.toViewport(m, cursor.at))) {
      _at = cursor.at;
      _drawsRing = !cursor.ring;
      _centered = false;
    } else if (fresh || _centered || cursor != null) {
      _at = frame.toPicture(m, frame.nearestOnPicture(m, frame.viewport.center(Offset.zero)));
      _drawsRing = _centered = true;
    }
    _tip = brush.tipAt(_at);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(brushHudProvider, (_, notice) => _show(notice));
    ref.listen(developToolProvider, (_, _) => _clear());
    ref.listen(activeShotPathProvider, (_, _) => _clear());
    // When the transform changes, the tip depends on the zoom, which is published later.
    ref.listen(zoomScaleProvider, (_, _) => _moved());
    return IgnorePointer(child: RepaintBoundary(child: _text.isEmpty ? null : _content()));
  }

  Widget _content() {
    final frame = widget.frame, m = widget.transform.value, tip = _tip;
    final Rect avoid;
    if (tip != null) {
      avoid = Rect.fromPoints(frame.toViewport(m, tip.bounds.topLeft), frame.toViewport(m, tip.bounds.bottomRight));
    } else {
      avoid = Rect.fromCircle(center: frame.toViewport(m, _at), radius: _HudLabelLayout.kPointClear);
    }
    return FadeTransition(
      opacity: _fade,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_drawsRing && tip != null) CustomPaint(painter: BrushHudRingPainter(tip, m.clone(), frame)),
          CustomSingleChildLayout(
            delegate: _HudLabelLayout(avoid, widget.inset),
            child: PreviewLabel(
              child: Text(_text, style: AppTypography.value.copyWith(color: AppColors.text)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Draws the ring of the hint: the geometry of the cursor under the transform of the picture.
class BrushHudRingPainter extends CustomPainter {
  final BrushTip tip;
  final Matrix4 transform;
  final PreviewFrame frame;

  BrushHudRingPainter(this.tip, this.transform, this.frame);

  @override
  void paint(Canvas canvas, Size size) {
    final origin = frame.toViewport(transform, Offset.zero), scale = transform.getMaxScaleOnAxis();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(origin.dx, origin.dy);
    canvas.scale(scale);
    tip.paint(canvas, markScale: 1 / scale);
  }

  @override
  bool shouldRepaint(BrushHudRingPainter old) =>
      old.tip != tip || old.transform != transform || old.frame != frame;
}

/// Places the numbers below the ring, or above when they do not fit, and keeps them inside the
/// preview.
class _HudLabelLayout extends SingleChildLayoutDelegate {
  final Rect ring;
  final EdgeInsets inset;
  const _HudLabelLayout(this.ring, this.inset);

  static const double kGap = AppSpacing.sm;

  /// Distance from the point without a ring, to stay clear of the pointer.
  static const double kPointClear = 12;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size child) {
    final area = inset.deflateRect(Offset.zero & size).deflate(kGap);
    double fit(double v, double from, double to) => v.clamp(from, math.max(from, to));
    final below = ring.bottom + kGap;
    final top = below + child.height <= area.bottom ? below : ring.top - kGap - child.height;
    return Offset(
      fit(ring.center.dx - child.width / 2, area.left, area.right - child.width),
      fit(top, area.top, area.bottom - child.height),
    );
  }

  @override
  bool shouldRelayout(_HudLabelLayout old) => old.ring != ring || old.inset != inset;
}
