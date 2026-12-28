import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../state/photos/photo_library.dart';
import 'thumbnail_loader.dart';

/// A photo that fills [size], with rounded corners. A chosen one is smaller and has a check mark.
class PhotoPicture extends StatefulWidget {
  const PhotoPicture(
    this.photo,
    this.size, {
    super.key,
    required this.loader,
    this.radius = 6,
    this.chosen = false,
    this.showFormat = false,
  });

  final LibraryPhoto photo;
  final Size size;
  final ThumbnailLoader loader;
  final double radius;
  final bool chosen;

  /// Whether to name the format of photos that are not RAW.
  final bool showFormat;

  @override
  State<PhotoPicture> createState() => _PhotoPictureState();
}

class _PhotoPictureState extends State<PhotoPicture> with SingleTickerProviderStateMixin {
  Thumbnail? _thumbnail;

  /// Null until the choice changes, which few pictures see.
  AnimationController? _choice;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _hold();
  }

  @override
  void didUpdateWidget(PhotoPicture old) {
    super.didUpdateWidget(old);
    if (widget.photo != old.photo || widget.size != old.size) _hold();
    if (widget.chosen == old.chosen) return;
    _choice ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 140),
      value: old.chosen ? 1 : 0,
    );
    widget.chosen ? _choice!.forward() : _choice!.reverse();
  }

  void _hold() {
    final last = _thumbnail;
    final width = math.max(widget.size.width, widget.size.height * (widget.photo.ratio ?? 1));
    _thumbnail = widget.loader.hold(widget.photo, (width * MediaQuery.devicePixelRatioOf(context)).ceil());
    if (last != null) widget.loader.release(last);
  }

  @override
  void dispose() {
    widget.loader.release(_thumbnail!);
    _choice?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CustomPaint(
      size: widget.size,
      painter: _PicturePainter(
        _thumbnail!,
        _choice ?? (widget.chosen ? kAlwaysCompleteAnimation : kAlwaysDismissedAnimation),
        radius: widget.radius,
        format: widget.showFormat ? widget.photo.format : null,
        accent: scheme.primary,
        onAccent: scheme.onPrimary,
      ),
    );
  }
}

class _PicturePainter extends CustomPainter {
  _PicturePainter(
    this.thumbnail,
    this.choice, {
    required this.radius,
    required this.format,
    required this.accent,
    required this.onAccent,
  }) : super(repaint: Listenable.merge([thumbnail, choice]));

  final Thumbnail thumbnail;
  final Animation<double> choice;
  final double radius;
  final String? format;
  final Color accent, onAccent;

  @override
  void paint(Canvas canvas, Size size) {
    final chosen = Curves.easeOut.transform(choice.value);
    final cell = Offset.zero & size;
    final behind = Color.alphaBlend(accent.withValues(alpha: 0.28), AppColors.surround);
    if (chosen > 0) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(cell, Radius.circular(radius)),
        Paint()..color = behind.withValues(alpha: chosen),
      );
    }
    final box = cell.deflate(9 * chosen);
    final shape = RRect.fromRectAndRadius(box, Radius.circular(radius + 2 * chosen));
    final image = thumbnail.image;
    if (image == null) {
      canvas.drawRRect(shape, Paint()..color = AppColors.surface);
      if (thumbnail.failed) _broken.paint(canvas, box.center - _broken.size.center(Offset.zero));
    } else {
      canvas
        ..save()
        ..clipRRect(shape);
      _drawImage(canvas, image, box);
      if (format != null) _drawFormat(canvas, box, format!);
      canvas.restore();
    }
    if (chosen > 0) {
      const center = Offset(4 + CheckPainter.size / 2, 4 + CheckPainter.size / 2);
      canvas.drawCircle(center, (CheckPainter.size / 2 + 2) * chosen, Paint()..color = behind);
      CheckPainter.draw(canvas, center, chosen, accent, onAccent);
    }
  }

  static void _drawImage(Canvas canvas, ui.Image image, Rect box) {
    final whole = Size(image.width.toDouble(), image.height.toDouble());
    final part = applyBoxFit(BoxFit.cover, whole, box.size).source;
    canvas.drawImageRect(
      image,
      Alignment.center.inscribe(part, Offset.zero & whole),
      box,
      Paint()..filterQuality = FilterQuality.medium,
    );
  }

  static void _drawFormat(Canvas canvas, Rect box, String format) {
    final shade = Rect.fromLTRB(box.left, box.bottom - 32, box.right, box.bottom);
    canvas.drawRect(
      shade,
      Paint()
        ..shader = ui.Gradient.linear(shade.topLeft, shade.bottomLeft, const [Color(0x00000000), Color(0x73000000)]),
    );
    final text = _formats[format] ??= _text(
      format,
      AppTypography.caption.copyWith(color: AppColors.text, letterSpacing: 0.3),
    );
    text.paint(canvas, Offset(box.left + 6, box.bottom - 4 - text.height));
  }

  static final _formats = <String, TextPainter>{};

  static final _broken = _text(
    String.fromCharCode(Icons.broken_image_outlined.codePoint),
    TextStyle(fontSize: 20, fontFamily: Icons.broken_image_outlined.fontFamily, color: AppColors.text3),
  );

  /// Does not grow with the font size of the system, just as the photos do not.
  static TextPainter _text(String text, TextStyle style) => TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
  )..layout();

  @override
  bool shouldRepaint(_PicturePainter old) =>
      thumbnail != old.thumbnail ||
      choice != old.choice ||
      radius != old.radius ||
      format != old.format ||
      accent != old.accent ||
      onAccent != old.onAccent;
}

/// A circle, with a check mark when [on].
class CheckPainter extends CustomPainter {
  CheckPainter({required this.on, required ColorScheme scheme}) : accent = scheme.primary, onAccent = scheme.onPrimary;

  static const size = 22.0;

  final bool on;
  final Color accent, onAccent;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    if (on) return draw(canvas, center, 1, accent, onAccent);
    canvas.drawCircle(
      center,
      CheckPainter.size / 2 - 0.75,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = AppColors.outline,
    );
  }

  static void draw(Canvas canvas, Offset center, double scale, Color accent, Color onAccent) {
    canvas
      ..save()
      ..translate(center.dx, center.dy)
      ..scale(scale)
      ..drawCircle(Offset.zero, size / 2, Paint()..color = accent)
      ..drawPath(
        Path()
          ..moveTo(-4.5, 0.2)
          ..lineTo(-1.4, 3.3)
          ..lineTo(4.6, -3.2),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = onAccent,
      )
      ..restore();
  }

  @override
  bool shouldRepaint(CheckPainter old) => on != old.on || accent != old.accent || onAccent != old.onAccent;
}
