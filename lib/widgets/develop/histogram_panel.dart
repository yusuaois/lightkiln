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

      // Hue 计算
      final maxC = ri > gi ? (ri > bi ? ri : bi) : (gi > bi ? gi : bi);
      final minC = ri < gi ? (ri < bi ? ri : bi) : (gi < bi ? gi : bi);
      final delta = maxC - minC;
      if (delta > 12) {
        // 阈值：太灰的不计入（避免噪点污染色相分布）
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
        // 按饱和度加权：越鲜艳贡献越大
        hueBuf[deg] += delta;
      }
    }
    return Histogram._(r, g, b, l, hueBuf, n);
  }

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

  /// 性能脚本 / 测试：每次直方图按一份文档算完、换上去时调用（「抬笔之后多久直方图更新」）
  @visibleForTesting
  static void Function(EditDocument doc)? debugOnComputed;

  @override
  ConsumerState<LiveHistogramPanel> createState() => _LiveHistogramPanelState();
}

class _LiveHistogramPanelState extends ConsumerState<LiveHistogramPanel> {
  Histogram _hist = Histogram.empty;
  HistogramMode _mode = HistogramMode.rgb;
  final _debounce = Debouncer();
  bool _computing = false;

  /// 正在算的时候文档又变了：算完（或者让位）之后按最新的再算一次
  bool _again = false;
  ProviderSubscription<bool>? _dragSub;
  /// 用这张图的渲染缓存（与预览共用）：每次编辑后重算直方图时不用从头画所有笔画
  late DocRenderExecutor _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));

  @override
  void initState() {
    super.initState();
    // 拖动结束后强制重算一次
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
      // 拖动期间不算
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
    // 50ms 防抖：直方图不需要逐帧更新，略长于预览渲染周期（33ms）减少 GPU 争抢
    _debounce.run(const Duration(milliseconds: 50), _recompute);
  }

  Future<void> _recompute() async {
    final doc = widget.params;
    if (!mounted || widget.sourceImage == null || doc == null) return;
    if (_computing) {
      // 上一次还没算完（它排在可见的 tile、整图预览后面，可以等上几百毫秒）：记下来，不然这一次修改之后的直方图
      // 要等到下一次修改才更新
      _again = true;
      return;
    }
    _computing = true;
    _again = false;
    final captured = widget.sourceImage!;
    // 后台一档：可见的 tile、整图预览在画的时候等它们画完（阶段 6 子步骤 h）
    final ticket = ref.read(renderSchedulerProvider).begin(RenderLane.background);
    try {
      await ticket.turn();
      final src = captured;
      if (!mounted || widget.sourceImage != captured) return;

      // 与预览同一张渲染图（用途只决定 LOD：长边 ≥ 256 的最粗一层），读数才与画面一致
      final result = await _executor.render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.histogram,
          source: CanonicalSource(src, doc.source),
          // 文档又变了：这一份不用算完（算好的中间结果留在缓存里），马上按新的算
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
        LiveHistogramPanel.debugOnComputed?.call(doc);
      } finally {
        rendered.dispose();
      }
    } on DocRenderCancelled {
      // 让位给更新的文档：下面接着算
    } on DisposedImageException {
      // 纹理已 dispose，跳过本帧
      debugPrint('[Histogram] Skipped compute: source image disposed');
    } catch (e) {
      // 缺 shader 或某个 pass 失败：保留上一次的直方图
      debugPrint('[Histogram] Render failed: $e');
    } finally {
      ticket.end();
      _computing = false;
      if (_again && mounted) _schedule();
    }
  }

  @override
  Widget build(BuildContext context) {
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
          color: AppColors.scaffoldBg,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: AppColors.subtleBorder),
        ),
        child: Stack(
          children: [
            Positioned.fill(
              child: CustomPaint(painter: _HistogramPainter(_hist, _mode)),
            ),
            // 模式标签
            Positioned(
              top: 4,
              right: 6,
              child: Text(
                switch (_mode) {
                  HistogramMode.rgb => 'RGB',
                  HistogramMode.luma => 'LUMA',
                  HistogramMode.color => 'COLOR',
                },
                style: AppTypography.labelSmall.copyWith(
                  fontFamily: 'monospace',
                  letterSpacing: 1,
                  color: AppColors.disabledText,
                ),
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

  // RGB：三通道叠加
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

  // Luma：单亮度填充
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

  // Color：Hue 分布，每个柱用对应色相的颜色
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
      ..color = AppColors.semanticError.withValues(alpha: 0.65);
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
