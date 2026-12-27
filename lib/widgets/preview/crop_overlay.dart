import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/vec.dart';
import '../../core/geometry/view_transform.dart';
import '../../core/models/crop_params.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../state/providers.dart';
import '../../utils/signed_text.dart';

/// Frame, handles and rotation knob of the crop editor. Fills the preview area, with the photo of
/// [imageDisplaySize] in the middle, so that a handle on the edge of the photo can be grabbed from
/// both sides.
class CropOverlay extends ConsumerStatefulWidget {
  /// Room to leave around the photo for the handles, less where the preview [area] is small. At the sides also the room
  /// of the back gesture of Android, given by [systemGestures].
  static EdgeInsets marginIn(Size area, EdgeInsets systemGestures) {
    final margin = ((area.shortestSide - 120) / 2).clamp(0.0, 16.0);
    return EdgeInsets.symmetric(
      horizontal: math.max(margin, math.max(systemGestures.left, systemGestures.right)),
      vertical: margin,
    );
  }

  final Size imageDisplaySize;

  const CropOverlay({super.key, required this.imageDisplaySize});

  @override
  ConsumerState<CropOverlay> createState() => _CropOverlayState();
}

enum _Handle { none, body, tl, tr, bl, br, t, b, l, r, rotationKnob }

class _CropOverlayState extends ConsumerState<CropOverlay> {
  _Handle _drag = _Handle.none;
  Offset _dragStart = Offset.zero;
  CropParams _cropAtDragStart = CropParams.identity;

  /// Whether this overlay has set the drag flag. Reset in dispose when unmounted during a drag, for
  /// example because cropping is closed from elsewhere (see [IsUserDraggingSliderNotifier]).
  late final IsUserDraggingSliderNotifier _dragFlag = ref.read(
    isUserDraggingSliderProvider.notifier,
  );
  bool _holdingDragFlag = false;

  @override
  void initState() {
    super.initState();
    _dragFlag; // ref.read is not allowed in dispose, so read it here
  }

  @override
  void dispose() {
    if (_holdingDragFlag) _dragFlag.releaseAfterUnmount();
    super.dispose();
  }

  void _releaseDragFlag() {
    if (!_holdingDragFlag) return;
    _holdingDragFlag = false;
    _dragFlag.set(false);
  }

  /// Distance from which a side or a corner of the frame can be grabbed.
  static const double _reach = 24;
  static const double _minSize = 0.05;
  static const double _knobRadius = 14;
  static const double _knobOffset = 36;

  /// The crop frame is a normalized rectangle in oriented space, and cropping shows the whole
  /// oriented image to scale.
  ViewTransform get _view =>
      ViewTransform.normalized(displaySize: widget.imageDisplaySize);

  Rect _cropToScreen(CropParams c) => _cropRectOnDisplay(_view, c);

  /// From the overlay to the photo.
  Offset _onPhoto(Offset p) => p - (context.size! - widget.imageDisplaySize as Offset) / 2;

  // Position of the rotation knob, always inside the display.
  Offset _knobPosition(Rect screenRect) {
    final dW = widget.imageDisplaySize.width;
    final dH = widget.imageDisplaySize.height;
    final spaceBelow = dH - screenRect.bottom;
    final margin = _knobRadius + 4; // Smallest distance of the knob center from the edge.
    final cx = (screenRect.left + screenRect.right) / 2;
    final knobY = spaceBelow >= _knobOffset + 28
        ? screenRect.bottom + _knobOffset
        : screenRect.top - _knobOffset;
    // Center it when the picture is smaller than both margins.
    double inside(double v, double size) => size < 2 * margin ? size / 2 : v.clamp(margin, size - margin);
    return Offset(inside(cx, dW), inside(knobY, dH));
  }

  _Handle _hitTest(Offset pos, Rect screenRect) {
    // The knob, outside the crop rectangle, has priority.
    if ((pos - _knobPosition(screenRect)).distance < _knobRadius + 4) {
      return _Handle.rotationKnob;
    }

    // [outside] is the distance from a side, negative inside the frame. The middle of a small frame
    // still moves it.
    bool near(double outside, double length) => outside < _reach && -outside < math.min(_reach, length / 4);
    final nearLeft = near(screenRect.left - pos.dx, screenRect.width);
    final nearRight = near(pos.dx - screenRect.right, screenRect.width);
    final nearTop = near(screenRect.top - pos.dy, screenRect.height);
    final nearBottom = near(pos.dy - screenRect.bottom, screenRect.height);
    if (nearLeft && nearTop) return _Handle.tl;
    if (nearRight && nearTop) return _Handle.tr;
    if (nearLeft && nearBottom) return _Handle.bl;
    if (nearRight && nearBottom) return _Handle.br;
    if (nearTop && pos.dx > screenRect.left && pos.dx < screenRect.right) {
      return _Handle.t;
    }
    if (nearBottom && pos.dx > screenRect.left && pos.dx < screenRect.right) {
      return _Handle.b;
    }
    if (nearLeft && pos.dy > screenRect.top && pos.dy < screenRect.bottom) {
      return _Handle.l;
    }
    if (nearRight && pos.dy > screenRect.top && pos.dy < screenRect.bottom) {
      return _Handle.r;
    }
    if (screenRect.contains(pos)) return _Handle.body;
    return _Handle.none;
  }

  @override
  Widget build(BuildContext context) {
    final crop = ref.watch(cropDraftProvider);
    final screenRect = _cropToScreen(crop);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanDown: _handlePanDown,
      onPanStart: _handlePanStart,
      onPanUpdate: _handlePanUpdate,
      onPanEnd: _handlePanEnd,
      onPanCancel: _handlePanCancel,
      child: Center(
        child: CustomPaint(
          size: widget.imageDisplaySize,
          painter: _CropPainter(
            crop: crop,
            displaySize: widget.imageDisplaySize,
            knobPosition: _knobPosition(screenRect),
            primaryColor: Theme.of(context).colorScheme.primary,
          ),
        ),
      ),
    );
  }

  void _handlePanDown(DragDownDetails d) {
    final crop = ref.read(cropDraftProvider);
    final screenRect = _cropToScreen(crop);
    _dragStart = _onPhoto(d.localPosition);
    _drag = _hitTest(_dragStart, screenRect);
    _cropAtDragStart = crop;
  }

  void _handlePanStart(DragStartDetails _) {
    if (_drag != _Handle.none) {
      _holdingDragFlag = true;
      _dragFlag.set(true);
    }
  }

  void _handlePanUpdate(DragUpdateDetails d) {
    if (_drag == _Handle.none) return;
    final at = _onPhoto(d.localPosition);

    // The knob changes an angle and not a position.
    if (_drag == _Handle.rotationKnob) {
      final c0 = _cropAtDragStart;
      final cropCenter = _cropToScreen(c0).center;
      final startAngle = math.atan2(
        _dragStart.dy - cropCenter.dy,
        _dragStart.dx - cropCenter.dx,
      );
      final currentAngle = math.atan2(
        at.dy - cropCenter.dy,
        at.dx - cropCenter.dx,
      );
      final deltaDeg = (currentAngle - startAngle) * 180.0 / math.pi;
      final newStraighten = (c0.straighten + deltaDeg).clamp(-45.0, 45.0);
      ref
          .read(cropDraftProvider.notifier)
          .update(c0.copyWith(straighten: newStraighten));
      return;
    }

    final delta = _view.displayToOutput(at - _dragStart);
    final dx = delta.x, dy = delta.y;
    final c0 = _cropAtDragStart;
    if (_drag != _Handle.body && ref.read(cropAspectProvider).locked) {
      ref.read(cropDraftProvider.notifier).update(_resizeLocked(c0, dx, dy));
      return;
    }
    var x = c0.x, y = c0.y, w = c0.width, h = c0.height;

    switch (_drag) {
      case _Handle.body:
        x = (c0.x + dx).clamp(0.0, 1.0 - c0.width);
        y = (c0.y + dy).clamp(0.0, 1.0 - c0.height);
        break;
      case _Handle.tl:
        x = (c0.x + dx).clamp(0.0, c0.x + c0.width - _minSize);
        y = (c0.y + dy).clamp(0.0, c0.y + c0.height - _minSize);
        w = c0.x + c0.width - x;
        h = c0.y + c0.height - y;
        break;
      case _Handle.tr:
        y = (c0.y + dy).clamp(0.0, c0.y + c0.height - _minSize);
        w = (c0.width + dx).clamp(_minSize, 1.0 - c0.x);
        h = c0.y + c0.height - y;
        break;
      case _Handle.bl:
        x = (c0.x + dx).clamp(0.0, c0.x + c0.width - _minSize);
        w = c0.x + c0.width - x;
        h = (c0.height + dy).clamp(_minSize, 1.0 - c0.y);
        break;
      case _Handle.br:
        w = (c0.width + dx).clamp(_minSize, 1.0 - c0.x);
        h = (c0.height + dy).clamp(_minSize, 1.0 - c0.y);
        break;
      case _Handle.t:
        y = (c0.y + dy).clamp(0.0, c0.y + c0.height - _minSize);
        h = c0.y + c0.height - y;
        break;
      case _Handle.b:
        h = (c0.height + dy).clamp(_minSize, 1.0 - c0.y);
        break;
      case _Handle.l:
        x = (c0.x + dx).clamp(0.0, c0.x + c0.width - _minSize);
        w = c0.x + c0.width - x;
        break;
      case _Handle.r:
        w = (c0.width + dx).clamp(_minSize, 1.0 - c0.x);
        break;
      case _Handle.none:
      case _Handle.rotationKnob:
        return;
    }

    // Keep orientation, flip and straighten.
    ref
        .read(cropDraftProvider.notifier)
        .update(c0.copyWith(x: x, y: y, width: w, height: h));
  }

  /// Dragging a handle with a locked aspect ratio: scales the whole frame and keeps the opposite
  /// corner, or for a side the midpoint of the opposite one. Stops at the edges of the picture and
  /// at [_minSize].
  CropParams _resizeLocked(CropParams c0, double dx, double dy) {
    final (sx, sy) = switch (_drag) {
      _Handle.tl => (-1, -1),
      _Handle.t => (0, -1),
      _Handle.tr => (1, -1),
      _Handle.l => (-1, 0),
      _Handle.r => (1, 0),
      _Handle.bl => (-1, 1),
      _Handle.b => (0, 1),
      _ => (1, 1),
    };
    // From the fixed point to the handle, in display pixels. For a pointer beside that line take
    // the nearest point on it.
    final size = widget.imageDisplaySize;
    final to = Offset(sx * c0.width * size.width, sy * c0.height * size.height);
    final moved = Offset(dx * size.width, dy * size.height);
    final wanted = 1 + (moved.dx * to.dx + moved.dy * to.dy) / to.distanceSquared;

    // Largest size towards the side of the handle. A direction that is not dragged grows on both
    // sides.
    double room(int side, double from, double length) => switch (side) {
      -1 => from + length,
      1 => 1 - from,
      _ => 2 * math.min(from + length / 2, 1 - from - length / 2),
    };
    final most = math.min(room(sx, c0.x, c0.width) / c0.width, room(sy, c0.y, c0.height) / c0.height);
    final least = math.min(1.0, _minSize / math.min(c0.width, c0.height));
    final scale = math.max(least, math.min(most, wanted));

    // At the edges use exactly 0 and 1, without rounding errors.
    (double, double) side(int side, double from, double length) {
      var l = length * scale;
      if (l > 1 - 1e-9) l = 1;
      final start = switch (side) {
        -1 => from + length - l,
        1 => from,
        _ => from + (length - l) / 2,
      };
      return (start < 1e-9 ? 0 : math.min(start, 1 - l), l);
    }

    final (x, w) = side(sx, c0.x, c0.width);
    final (y, h) = side(sy, c0.y, c0.height);
    return c0.copyWith(x: x, y: y, width: w, height: h);
  }

  void _handlePanEnd(DragEndDetails _) {
    _releaseDragFlag();
    _drag = _Handle.none;
  }

  void _handlePanCancel() {
    _releaseDragFlag();
    _drag = _Handle.none;
  }
}

class _CropPainter extends CustomPainter {
  final CropParams crop;
  final Size displaySize;
  final Offset knobPosition;
  final Color primaryColor;

  _CropPainter({
    required this.crop,
    required this.displaySize,
    required this.knobPosition,
    required this.primaryColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = displaySize.width;
    final h = displaySize.height;
    final r = _cropRectOnDisplay(
      ViewTransform.normalized(displaySize: displaySize),
      crop,
    );

    // Darken the outside.
    final dark = Paint()..color = Colors.black.withValues(alpha: 0.55);
    canvas.drawRect(Rect.fromLTWH(0, 0, w, r.top), dark);
    canvas.drawRect(Rect.fromLTWH(0, r.bottom, w, h - r.bottom), dark);
    canvas.drawRect(Rect.fromLTWH(0, r.top, r.left, r.height), dark);
    canvas.drawRect(Rect.fromLTWH(r.right, r.top, w - r.right, r.height), dark);

    // Border.
    final border = Paint()
      ..color = AppColors.activeValue
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawRect(r, border);

    // Rule of thirds.
    final grid = Paint()
      ..color = AppColors.dividerLine
      ..strokeWidth = 0.5;
    for (int i = 1; i <= 2; i++) {
      final dx = r.left + r.width * i / 3;
      canvas.drawLine(Offset(dx, r.top), Offset(dx, r.bottom), grid);
      final dy = r.top + r.height * i / 3;
      canvas.drawLine(Offset(r.left, dy), Offset(r.right, dy), grid);
    }

    // Eight handles.
    final handle = Paint()..color = AppColors.textPrimary;
    void hSquare(Offset c) => canvas.drawRect(
      Rect.fromCenter(center: c, width: 10, height: 10),
      handle,
    );
    hSquare(r.topLeft);
    hSquare(r.topRight);
    hSquare(r.bottomLeft);
    hSquare(r.bottomRight);
    hSquare(Offset(r.center.dx, r.top));
    hSquare(Offset(r.center.dx, r.bottom));
    hSquare(Offset(r.left, r.center.dy));
    hSquare(Offset(r.right, r.center.dy));

    // Rotation knob.
    canvas.drawCircle(knobPosition, 14, Paint()..color = AppColors.activeValue);
    canvas.drawCircle(
      knobPosition,
      14,
      Paint()
        ..color = Colors.black54
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    // Pointer line, up from the center and rotated by the straighten angle.
    canvas.save();
    canvas.translate(knobPosition.dx, knobPosition.dy);
    canvas.rotate(crop.straighten * math.pi / 180.0);
    canvas.drawLine(
      Offset.zero,
      const Offset(0, -9),
      Paint()
        ..color = primaryColor
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawCircle(const Offset(0, -9), 2.5, Paint()..color = primaryColor);
    canvas.restore();

    // Angle as text.
    final tp = TextPainter(
      text: TextSpan(
        text: '${signedText(crop.straighten, 1, plus: true)}°',
        style: AppTypography.bodySmall.copyWith(
          color: AppColors.textPrimary,
          fontWeight: FontWeight.w500,
          shadows: [const Shadow(blurRadius: 2, color: Colors.black)],
        ),
      ),
      textDirection: TextDirection.ltr,
    );
    tp.layout();
    tp.paint(
      canvas,
      Offset(knobPosition.dx - tp.width / 2, knobPosition.dy + 18),
    );
  }

  @override
  bool shouldRepaint(_CropPainter old) =>
      old.crop != crop || old.knobPosition != knobPosition;
}

/// Crop frame (a normalized rectangle in oriented space) in display coordinates.
Rect _cropRectOnDisplay(ViewTransform view, CropParams c) => Rect.fromPoints(
  view.outputToDisplay(Vec2(c.x, c.y)),
  view.outputToDisplay(Vec2(c.x + c.width, c.y + c.height)),
);
