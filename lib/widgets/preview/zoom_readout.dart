import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/geometry/preview_zoom.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';

/// 缩放读数：放大之后显示在预览区左下角，点它回到适应窗口。
///
/// 摆在预览的 `Stack` 里、画面的手势外面，自己听变换：缩放时只有它跟着数字重建。点一下马上生效——外面还有双击的识别器
/// （全屏里双击退出），普通的点击要等它放弃。复位之后在原地再留 [kLinger]，这期间的点击吃掉：连点两下的第二下不会落到
/// 下面的画面上
class ZoomReadout extends StatefulWidget {
  final TransformationController transform;
  final PreviewFrame frame;

  /// 回到适应窗口；没有做（一笔正在画）时返回 false
  final bool Function() onFit;

  /// 这种指针现在点它算不算（手掌压到的不算）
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
  /// 显示的百分比；null：不显示
  int? _percent;
  Timer? _linger;

  /// 正按着的这一下算不算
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
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(AppRadii.control),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: AppSpacing.xs),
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
      ),
    );
  }
}

/// 落下就赢的点击：不等外面双击的识别器
class _EagerTapRecognizer extends TapGestureRecognizer {
  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    resolve(GestureDisposition.accepted);
  }
}
