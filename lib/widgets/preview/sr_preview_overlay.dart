import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_colors.dart';
import '../../services/debug/error_log.dart';
import '../../services/sr/sr_service.dart';

/// Preview of super-resolution for a part of the photo, in the lower right corner of the preview. A
/// tap selects another part. Runs on the source image and does not depend on rendered results.
class SrPreviewOverlay extends ConsumerStatefulWidget {
  final Size displaySize;
  final ui.Image sourceImage;

  const SrPreviewOverlay({
    super.key,
    required this.displaySize,
    required this.sourceImage,
  });

  @override
  ConsumerState<SrPreviewOverlay> createState() => _SrPreviewOverlayState();
}

class _SrPreviewOverlayState extends ConsumerState<SrPreviewOverlay> {
  static const double _previewSize = 200;
  static const int _cropSize = 128;

  ui.Image? _srResult;
  bool _loading = false;
  bool _initialLoaded = false;
  Offset _focusNorm = const Offset(0.5, 0.5);

  @override
  void didUpdateWidget(SrPreviewOverlay old) {
    super.didUpdateWidget(old);
    if (old.sourceImage != widget.sourceImage) {
      _srResult?.dispose();
      _srResult = null;
      _initialLoaded = false;
      _loading = false;
    }
  }

  @override
  void dispose() {
    _srResult?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_initialLoaded && !_loading) {
      _initialLoaded = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _runInference();
      });
    }

    // Scale with the display area: about 100 px on phones, 200 px on desktop.
    final scale = (widget.displaySize.width / 600).clamp(0.4, 1.0);
    final size = _previewSize * scale;

    return GestureDetector(
      onTapDown: (d) => _handleTapDown(d, size),
      child: Container(
        width: size,
        height: size,
        decoration: _buildOverlayDecoration(scale),
        clipBehavior: Clip.antiAlias,
        child: _buildOverlayContent(scale),
      ),
    );
  }

  void _handleTapDown(TapDownDetails d, double size) {
    _focusNorm = Offset(
      (d.localPosition.dx / size).clamp(0.0, 1.0),
      (d.localPosition.dy / size).clamp(0.0, 1.0),
    );
    _runInference();
  }

  BoxDecoration _buildOverlayDecoration(double scale) {
    return BoxDecoration(
      color: AppColors.elevatedBg,
      borderRadius: BorderRadius.circular(8 * scale),
      border: Border.all(color: AppColors.faintBorder, width: 1),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.3),
          blurRadius: 8 * scale,
          offset: const Offset(0, 2),
        ),
      ],
    );
  }

  Widget _buildOverlayContent(double scale) {
    if (_srResult != null) {
      return RawImage(image: _srResult, fit: BoxFit.cover);
    }
    return Center(
      child: _loading
          ? SizedBox(
              width: 24 * scale,
              height: 24 * scale,
              child: const CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(
              Icons.auto_awesome,
              color: AppColors.disabledText.withValues(alpha: 0.4),
              size: 28 * scale,
            ),
    );
  }

  Future<void> _runInference() async {
    if (_loading) return;
    setState(() => _loading = true);

    try {
      final image = widget.sourceImage;
      final srcW = image.width;
      final srcH = image.height;

      // Use the whole image when it is smaller than cropSize.
      final cropW = srcW < _cropSize ? srcW : _cropSize;
      final cropH = srcH < _cropSize ? srcH : _cropSize;

      final cx = (_focusNorm.dx * srcW).round().clamp(0, srcW - 1);
      final cy = (_focusNorm.dy * srcH).round().clamp(0, srcH - 1);
      final x0 = (cx - cropW ~/ 2).clamp(0, srcW - cropW);
      final y0 = (cy - cropH ~/ 2).clamp(0, srcH - cropH);

      // Crop on the GPU.
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawImageRect(
        image,
        ui.Rect.fromLTWH(
          x0.toDouble(),
          y0.toDouble(),
          cropW.toDouble(),
          cropH.toDouble(),
        ),
        ui.Rect.fromLTWH(0, 0, cropW.toDouble(), cropH.toDouble()),
        ui.Paint(),
      );
      final picture = recorder.endRecording();
      final cropped = await picture.toImage(cropW, cropH);
      picture.dispose();

      final byteData = await cropped.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      cropped.dispose();
      if (byteData == null) {
        if (mounted) setState(() => _loading = false);
        return;
      }

      final result = await SrService.instance.upscaleRegion(
        rgbaBytes: byteData.buffer.asUint8List(),
        width: cropW,
        height: cropH,
      );

      if (mounted) {
        final old = _srResult;
        setState(() {
          _srResult = result;
          _loading = false;
        });
        old?.dispose();
      }
    } catch (e, st) {
      debugPrint('[SrPreview] Inference failed: ${describeError(e, st)}');
      if (mounted) setState(() => _loading = false);
    }
  }
}
