import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../core/document/document.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../services/debug/document_facts.dart';
import '../../utils/debouncer.dart';
import '../../utils/shader_pass_util.dart';
import '../../state/providers.dart';

class Histogram {
  final Int32List red, green, blue, luma;
  final Int32List hue;
  final int totalPixels;

  const Histogram._(
    this.red,
    this.green,
    this.blue,
    this.luma,
    this.hue,
    this.totalPixels,
  );

  factory Histogram.fromRgba(Uint8List px) {
    final r = Int32List(256), g = Int32List(256);
    final b = Int32List(256), l = Int32List(256);
    final hueBuf = Int32List(360);
    final n = px.length ~/ 4;
    for (int i = 0; i < px.length; i += 4) {
      final ri = px[i], gi = px[i + 1], bi = px[i + 2];
      r[ri]++;
      g[gi]++;
      b[bi]++;
      l[((ri * 54 + gi * 183 + bi * 19) >> 8).clamp(0, 255)]++;

      // Hue.
      final maxC = ri > gi ? (ri > bi ? ri : bi) : (gi > bi ? gi : bi);
      final minC = ri < gi ? (ri < bi ? ri : bi) : (gi < bi ? gi : bi);
      final delta = maxC - minC;
      if (delta > 12) {
        // Skip colors that are almost gray: noise would distort the hue distribution.
        double hh;
        if (maxC == ri) {
          hh = ((gi - bi) / delta) % 6;
        } else if (maxC == gi) {
          hh = (bi - ri) / delta + 2;
        } else {
          hh = (ri - gi) / delta + 4;
        }
        int deg = (hh * 60).round();
        if (deg < 0) deg += 360;
        if (deg >= 360) deg -= 360;
        // Weight by saturation.
        hueBuf[deg] += delta;
      }
    }
    return Histogram._(r, g, b, l, hueBuf, n);
  }

  /// `black` or `white` when every pixel is, otherwise null.
  String? get blank => switch (totalPixels) {
    0 => null,
    final all when luma.first == all => 'black',
    final all when luma.last == all => 'white',
    _ => null,
  };

  static final empty = Histogram._(_zero, _zero, _zero, _zero, _zero360, 0);
  static final _zero = Int32List(256);
  static final _zero360 = Int32List(360);
}

// Histogram
enum HistogramMode { rgb, luma, color }

class LiveHistogramPanel extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;
  final ui.Image? sourceImage;
  final EditDocument? params;
  final double? height;
  final EdgeInsetsGeometry? margin;

  const LiveHistogramPanel({
    super.key,
    required this.shaders,
    required this.sourceImage,
    required this.params,
    this.height,
    this.margin,
  });

  /// For performance scripts and tests: called when the histogram of a document is on screen.
  @visibleForTesting
  static void Function(EditDocument doc)? debugOnComputed;

  @override
  ConsumerState<LiveHistogramPanel> createState() => _LiveHistogramPanelState();
}

class _LiveHistogramPanelState extends ConsumerState<LiveHistogramPanel> {
  Histogram _hist = Histogram.empty;
  HistogramMode _mode = HistogramMode.rgb;

  /// [Histogram.blank] of the last one.
  String? _blank;
  final _debounce = Debouncer();
  bool _computing = false;

  /// The document changed during the computation: compute again afterwards.
  bool _again = false;
  ProviderSubscription<bool>? _dragSub;
  /// Shares the render cache of the photo with the preview, so that not every edit renders all
  /// strokes again.
  late DocRenderExecutor _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));

  @override
  void initState() {
    super.initState();
    // Compute once more after a drag.
    _dragSub = ref.listenManual<bool>(isUserDraggingSliderProvider, (
      prev,
      next,
    ) {
      if (prev == true && next == false) _schedule();
    });
    _schedule();
  }

  @override
  void didUpdateWidget(LiveHistogramPanel old) {
    super.didUpdateWidget(old);
    if (old.shaders != widget.shaders) {
      _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));
    }
    if (!identical(old.params, widget.params) ||
        old.sourceImage != widget.sourceImage ||
        old.shaders != widget.shaders) {
      // Not during a drag.
      if (ref.read(isUserDraggingSliderProvider)) return;
      _schedule();
    }
  }

  @override
  void dispose() {
    _debounce.dispose();
    _dragSub?.close();
    super.dispose();
  }

  void _schedule() {
    // A little longer than the preview interval (33 ms), to compete less for the GPU.
    _debounce.run(const Duration(milliseconds: 50), _recompute);
  }

  Future<void> _recompute() async {
    final doc = widget.params;
    if (!mounted || widget.sourceImage == null || doc == null) return;
    if (_computing) {
      // The last one is still running or waiting behind tiles and base: remember this change, or
      // the histogram would only update with the next one.
      _again = true;
      return;
    }
    _computing = true;
    _again = false;
    final captured = widget.sourceImage!;
    // In the background lane, after visible tiles and the base.
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.background);
    try {
      await ticket.turn();
      final src = captured;
      if (!mounted || widget.sourceImage != captured) return;

      // The same render graph as the preview, so that the values match the picture. The purpose
      // only sets the level: the coarsest with a long edge ≥ 256.
      final result = await _executor.render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.histogram,
          source: CanonicalSource(src, doc.source),
          // The document changed again: stop and compute the new one. Intermediate results stay in
          // the cache.
          isCancelled: () => !mounted || _again,
          pause: ticket.pause,
        ),
      );
      final rendered = result.image;
      try {
        final bd = await rendered.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        if (bd == null) return;
        if (!mounted || widget.sourceImage != captured) return;
        final hist = Histogram.fromRgba(bd.buffer.asUint8List());
        if (mounted) setState(() => _hist = hist);
        final blank = hist.blank;
        if (blank != null && blank != _blank) {
          debugPrint('[Histogram] the whole picture is $blank, edits: ${describeEdits(doc)}');
        }
        _blank = blank;
        LiveHistogramPanel.debugOnComputed?.call(doc);
      } finally {
        rendered.dispose();
      }
    } on DocRenderCancelled {
      // Yielded to a newer document, computed below.
    } on DisposedImageException {
      // The texture is gone: skip this one.
      debugPrint('[Histogram] Skipped compute: source image disposed');
    } catch (e, st) {
      // A shader is missing or a pass failed: keep the last histogram.
      debugPrint('[Histogram] Render failed: ${describeFailedRender(e, st, doc)}');
    } finally {
      ticket.end();
      _computing = false;
      if (_again && mounted) _schedule();
    }
  }

  @override
  Widget build(BuildContext context) {
    // After a failure the provider keeps the previous photo as its value: show an empty histogram.
    final failed = ref.watch(imageNotifierProvider.select((s) => s.hasError));
    return GestureDetector(
      onTap: () => setState(() {
        _mode = HistogramMode
            .values[(_mode.index + 1) % HistogramMode.values.length];
      }),
      child: Container(
        clipBehavior: Clip.antiAlias,
        height: widget.height ?? 110,
        width: double.infinity,
        margin: widget.margin ?? const EdgeInsets.fromLTRB(16, 14, 16, 6),
        decoration: BoxDecoration(
          color: AppColors.surround,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: AppColors.subtleBorder),
        ),
        child: Stack(
          children: [
            Positioned.fill(
              child: CustomPaint(painter: _HistogramPainter(failed ? Histogram.empty : _hist, _mode)),
            ),
            // Mode label.
            Positioned(
              top: 4,
              right: 6,
              child: Text(
                switch (_mode) {
                  HistogramMode.rgb => 'RGB',
                  HistogramMode.luma => 'LUMA',
                  HistogramMode.color => 'COLOR',
                },
                style: AppTypography.caption.copyWith(letterSpacing: 1, color: AppColors.text3),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Histogram Painter
class _HistogramPainter extends CustomPainter {
  final Histogram h;
  final HistogramMode mode;
  _HistogramPainter(this.h, this.mode);

  @override
  void paint(Canvas canvas, Size size) {
    if (h.totalPixels == 0) return;
    switch (mode) {
      case HistogramMode.rgb:
        _paintRgb(canvas, size);
        break;
      case HistogramMode.luma:
        _paintLuma(canvas, size);
        break;
      case HistogramMode.color:
        _paintColor(canvas, size);
        break;
    }
  }

  // RGB: the three channels over each other.
  void _paintRgb(Canvas canvas, Size size) {
    _drawSubtleGrid(canvas, size);
    int peak = 1;
    for (int i = 0; i < 256; i++) {
      if (h.red[i] > peak) peak = h.red[i];
      if (h.green[i] > peak) peak = h.green[i];
      if (h.blue[i] > peak) peak = h.blue[i];
    }
    final norm = (peak * 1.25).toDouble();

    const fillAlpha = 0.20;
    canvas.drawPath(
      _fillPath(h.blue, size, norm),
      Paint()..color = AppColors.histBlue.withValues(alpha: fillAlpha),
    );
    canvas.drawPath(
      _fillPath(h.green, size, norm),
      Paint()..color = AppColors.histGreen.withValues(alpha: fillAlpha),
    );
    canvas.drawPath(
      _fillPath(h.red, size, norm),
      Paint()..color = AppColors.histRed.withValues(alpha: fillAlpha),
    );

    const strokeAlpha = 0.95;
    const strokeWidth = 1.6;

    void drawStroke(Int32List data, Color color) {
      canvas.drawPath(
        _strokePath(data, size, norm),
        Paint()
          ..color = color.withValues(alpha: strokeAlpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..isAntiAlias = true,
      );
    }

    drawStroke(h.red, AppColors.histRed);
    drawStroke(h.green, AppColors.histGreen);
    drawStroke(h.blue, AppColors.histBlue);

    _clipWarn(canvas, size);
  }

  // Luma as one filled curve.
  void _paintLuma(Canvas canvas, Size size) {
    _drawSubtleGrid(canvas, size);
    int peak = 1;
    for (int i = 0; i < 256; i++) {
      if (h.luma[i] > peak) peak = h.luma[i];
    }
    final norm = (peak * 1.25).toDouble();
    canvas.drawPath(
      _fillPath(h.luma, size, norm),
      Paint()..color = AppColors.faintText.withValues(alpha: 0.7),
    );
    canvas.drawPath(
      _strokePath(h.luma, size, norm),
      Paint()
        ..color = AppColors.prominentText
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );
    _clipWarn(canvas, size);
  }

  // Hue distribution, each bar in its own hue.
  void _paintColor(Canvas canvas, Size size) {
    _drawSubtleGrid(canvas, size);
    int peak = 1;
    for (int i = 0; i < 360; i++) {
      if (h.hue[i] > peak) peak = h.hue[i];
    }
    final norm = (peak * 1.1).toDouble();
    final barW = size.width / 360.0;
    for (int deg = 0; deg < 360; deg++) {
      final v = (h.hue[deg] / norm).clamp(0.0, 1.0);
      if (v <= 0) continue;
      final barH = v * (size.height - 4);
      final color = HSVColor.fromAHSV(1.0, deg.toDouble(), 0.8, 0.95).toColor();
      final darkColor = HSVColor.fromAHSV(
        1.0,
        deg.toDouble(),
        0.9,
        0.4,
      ).toColor();
      canvas.drawRect(
        Rect.fromLTWH(deg * barW, size.height - barH, barW + 0.5, barH),
        Paint()
          ..color = color.withValues(alpha: 0.85)
          ..style = PaintingStyle.fill,
      );
      canvas.drawRect(
        Rect.fromLTWH(deg * barW, size.height - barH, barW + 0.5, barH),
        Paint()
          ..color = darkColor.withValues(alpha: 0.6)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.5,
      );
    }
  }

  void _drawSubtleGrid(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.06)
      ..strokeWidth = 0.6;

    for (final frac in [0.25, 0.5, 0.75]) {
      final x = frac * size.width;
      canvas.drawLine(Offset(x, 2), Offset(x, size.height - 2), gridPaint);
    }
  }

  void _clipWarn(Canvas canvas, Size size) {
    final clip = Paint()
      ..color = AppColors.error.withValues(alpha: 0.65);
    final th = h.totalPixels * 0.01;
    if (h.red[0] > th || h.green[0] > th || h.blue[0] > th) {
      canvas.drawRect(Rect.fromLTWH(0, 0, 3, size.height), clip);
    }
    if (h.red[255] > th || h.green[255] > th || h.blue[255] > th) {
      canvas.drawRect(Rect.fromLTWH(size.width - 3, 0, 3, size.height), clip);
    }
  }

  Path _fillPath(Int32List data, Size size, double norm) {
    final path = Path()..moveTo(0, size.height);
    for (int i = 0; i < 256; i++) {
      final x = i / 255.0 * size.width;
      final y =
          size.height - (data[i] / norm).clamp(0.0, 1.0) * (size.height - 4);
      path.lineTo(x, y);
    }
    path.lineTo(size.width, size.height);
    path.close();
    return path;
  }

  Path _strokePath(Int32List data, Size size, double norm) {
    final path = Path();
    for (int i = 0; i < 256; i++) {
      final x = i / 255.0 * size.width;
      final y =
          size.height - (data[i] / norm).clamp(0.0, 1.0) * (size.height - 4);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    return path;
  }

  @override
  bool shouldRepaint(_HistogramPainter old) => old.h != h || old.mode != mode;
}
