import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_spacing.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/rgb_curves.dart';
import '../../../../core/models/tone_curve.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../state/providers.dart';
import '../shared.dart';
import 'curve_gesture_utils.dart';

class CurveSection extends ConsumerStatefulWidget {
  final VoidCallback? onDone;

  const CurveSection({super.key, this.onDone});

  @override
  ConsumerState<CurveSection> createState() => _CurveSectionState();
}

class _CurveSectionState extends ConsumerState<CurveSection> {
  int _channel = 0; // 0 = RGB, 1 = R, 2 = G, 3 = B
  late final DocumentNotifier _docs = ref.read(documentProvider.notifier);

  /// ref.read is not allowed in dispose, so read it here
  late final CurvePointDrag _drag;

  @override
  void initState() {
    super.initState();
    _drag = CurvePointDrag(_docs, ref.read(renderSchedulerProvider));
  }

  // How far control points extend beyond the grid.
  static const double _pointOverflow = 6.0;

  Color _channelColor(BuildContext ctx) => switch (_channel) {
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
    final curve = curveOfChannel(curves, _channel);
    final lineColor = _channelColor(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(context),
        const SizedBox(height: 8),
        _buildChannelTabs(context),
        const SizedBox(height: 4),
        _buildCurveEditor(context, curve, lineColor),
      ],
    );
  }

  Widget _buildHeader(BuildContext context) {
    // In landscape the curve replaces the light sliders: "Done" on the right of the title, in the
    // accent color as the main action.
    final done = widget.onDone;
    return SectionLabel(
      title: SectionTags.curves,
      trailing: done == null
          ? null
          : TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(44, 32),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: AppTypography.label.copyWith(fontWeight: FontWeight.w600),
              ),
              onPressed: done,
              child: Text(tr('done')),
            ),
    );
  }

  Widget _buildChannelTabs(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          _chTab('RGB', 0, Theme.of(context).colorScheme.primary),
          _chTab('R', 1, AppColors.curveRed),
          _chTab('G', 2, AppColors.curveGreen),
          _chTab('B', 3, AppColors.curveBlue),
          _chTab(tr("lum"), 4, AppColors.curveLum),
        ],
      ),
    );
  }

  Widget _buildCurveEditor(
    BuildContext context,
    ToneCurve curve,
    Color lineColor,
  ) {
    void commit(ToneCurve next) => editCurve(_docs, _channel, next);

    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildCurveCanvas(curve, lineColor, commit),
            const SizedBox(height: AppSpacing.sm),
            _buildCurveFooter(curve, commit),
          ],
        ),
      ),
    );
  }

  Widget _buildCurveCanvas(
    ToneCurve curve,
    Color lineColor,
    void Function(ToneCurve) commit,
  ) {
    return Flexible(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 155),
        child: LayoutBuilder(
          builder: (ctx, outer) {
            final h = outer.maxHeight;
            final pad = 2 * _pointOverflow;
            final gridSize = Size(outer.maxWidth, h);
            return SizedBox.fromSize(
              size: Size(outer.maxWidth, h + pad),
              child: ClipRect(
                child: GestureDetector(
                  onTapUp: (d) {
                    final next = handleTapUp(d.localPosition, gridSize, curve);
                    if (next != null) commit(next);
                  },
                  onPanStart: (d) => _drag.start(hitTest(d.localPosition, gridSize, curve), _channel),
                  onPanUpdate: (d) => _drag.update(d.localPosition, gridSize, curve),
                  onPanEnd: (_) => _drag.end(),
                  onPanCancel: _drag.end,
                  onLongPressStart: (d) {
                    final next = handleLongPress(
                      d.localPosition,
                      gridSize,
                      curve,
                    );
                    if (next != null) commit(next);
                  },
                  child: CustomPaint(
                    painter: CurvePainter(
                      curve: curve,
                      lineColor: lineColor,
                      overflow: _pointOverflow,
                    ),
                    size: Size(outer.maxWidth, h + pad),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildCurveFooter(ToneCurve curve, void Function(ToneCurve) commit) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, AppSpacing.xs, 4, 10),
      child: Row(
        children: [
          // Wrap instead of pushing the buttons out.
          Expanded(
            child: Text(
              tr("curveHint"),
              style: AppTypography.caption.copyWith(color: AppColors.text3),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: curve.isIdentity
                ? null
                : () => commit(ToneCurve.identity),
            child: Text(tr("reset"), style: AppTypography.label),
          ),
        ],
      ),
    );
  }

  Widget _chTab(String label, int ch, Color color) {
    final sel = _channel == ch;
    return Expanded(
      // A transparent canvas Material: a base for the ink of press and hover, without a border.
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () {
            _drag.end();
            setState(() => _channel = ch);
          },
          borderRadius: BorderRadius.circular(6),
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 1.5),
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: sel ? color.withValues(alpha: 0.18) : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: sel ? color : AppColors.hairline,
                width: sel ? 1.5 : 1,
              ),
            ),
            alignment: Alignment.center,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.clip,
              style: AppTypography.caption.copyWith(
                color: sel ? color : AppColors.text2,
                fontWeight: sel ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class CurvePainter extends CustomPainter {
  final ToneCurve curve;
  final Color lineColor;
  final double overflow;
  final bool drawBackground;

  CurvePainter({
    required this.curve,
    required this.lineColor,
    required this.overflow,
    this.drawBackground = true,
  });

  static const double _pointR = 6.0;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final vw = w - 2 * overflow; // visible width
    final vh = h - 2 * overflow; // visible height

    // Background and grid fill the visible area.
    if (drawBackground) {
      final bg = Paint()..color = AppColors.surround;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Offset(overflow, overflow) & Size(vw, vh),
          const Radius.circular(6),
        ),
        bg,
      );
    }

    // Grid lines: translucent white in the overlay, a color of the theme in the panel.
    final grid = Paint()
      ..color = drawBackground
          ? AppColors.hairline
          : Colors.white.withAlpha(51)
      ..strokeWidth = 1;
    for (int i = 1; i < 4; i++) {
      final x = overflow + vw * i / 4;
      final y = overflow + vh * i / 4;
      canvas.drawLine(Offset(x, overflow), Offset(x, overflow + vh), grid);
      canvas.drawLine(Offset(overflow, y), Offset(overflow + vw, y), grid);
    }
    final diag = Paint()
      ..color = drawBackground
          ? AppColors.faintBorder
          : Colors.white.withAlpha(25)
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(overflow, overflow + vh),
      Offset(overflow + vw, overflow),
      diag,
    );

    // Curve inside the visible area.
    final lut = curve.toLut(count: 128);
    final path = Path();
    for (int i = 0; i < lut.length; i++) {
      final x = overflow + vw * i / (lut.length - 1);
      final y = overflow + vh * (1 - lut[i]);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = lineColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );

    // Control points, offset by the overflow.
    final pointFill = drawBackground
        ? AppColors.surround
        : Colors.transparent;
    for (final p in curve.points) {
      final c = Offset(overflow + p.x * vw, overflow + (1 - p.y) * vh);
      canvas.drawCircle(c, _pointR, Paint()..color = pointFill);
      canvas.drawCircle(
        c,
        _pointR,
        Paint()
          ..color = lineColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
      canvas.drawCircle(c, 2.5, Paint()..color = lineColor);
    }
  }

  @override
  bool shouldRepaint(CurvePainter old) =>
      old.curve != curve || old.lineColor != lineColor;
}
