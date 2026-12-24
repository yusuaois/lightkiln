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

/// 画笔的提示：改大小、硬度时，画面上显示这支笔有多大和现在的数，停下 [kStay] 之后淡出；没有历史源时画一下，
/// 在落点说一句。谁触发见 [BrushHudNotifier]。
///
/// 叠在画面外面、铺满预览区，不随画面缩放，不接指针，自己一层重绘边界：淡出时下面的照片不重画。
/// 画面上已经有画笔的圈时只加数字，跟着那个圈走；光标是十字、没有光标、圈心在预览区外面时圈也由它画。
/// 光标在哪里、是不是圈，问手里的画笔（[ActiveBrush.cursor]）
class BrushHud extends ConsumerStatefulWidget {
  final TransformationController transform;
  final PreviewFrame frame;

  /// 数字要让开的边（全屏时系统的边）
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

  /// 正在显示的；null：没有。收起时不重建，只是透明：预览的布局建在 `LayoutBuilder` 里，这里一重建，整层照片都要重画
  BrushHudNotice? _notice;
  String _text = '';
  ActiveBrush? _brush;

  /// 提示指着照片上的哪一点（画笔 overlay 的本地坐标）、笔在那里的样子（算不出来时为 null）
  Offset _at = Offset.zero;
  BrushTip? _tip;

  /// 圈由这里画；圈摆在预览区正中（不是跟着光标）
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

  /// 光标、画面动了
  void _moved() {
    if (_notice == null) return;
    // 画笔收起来了、换成点选了：没有可说的
    if (!identical(ref.read(activeBrushProvider).current, _brush)) return _clear();
    setState(() => _place(fresh: false));
  }

  /// 定位置。[fresh]：刚改过；不是时，圈没了（笔离开了）就留在原处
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
    // 变换换了，按缩放算的笔尖要等它发布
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

/// 提示画的圈：与光标同一套几何，套上画面的变换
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

/// 数字摆在圈的正下方，放不下就在上方，再收进预览区里
class _HudLabelLayout extends SingleChildLayoutDelegate {
  final Rect ring;
  final EdgeInsets inset;
  const _HudLabelLayout(this.ring, this.inset);

  static const double kGap = AppSpacing.sm;

  /// 没有圈时离那一点这么远（让开指针）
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
