import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_spacing.dart';
import '../../core/theme/neutral_slider.dart';
import '../../state/providers.dart';

/// 跟系统 Slider 用法完全一样，多做一件事：拖动期间自动更新
/// `isUserDraggingSliderProvider` —— 让 preview / histogram 据此降级渲染。
///
/// 数值真的动了才算开始拖。Slider 在按下时先报一次 onChanged：电脑上是按的那一点的值，触屏上（只认横着拖，见
/// `appTheme`）是现在的值——那时手指多半是要滚面板，不能当成改动
///
/// 拖动中被移出控件树时（手机上另一根手指切了标签页）Slider 不会调 onChangeEnd：
/// 标志由 dispose 复位，否则事务一直开着，修改不进历史、不保存
class TrackedSlider extends ConsumerStatefulWidget {
  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;
  final int? divisions;

  const TrackedSlider({
    super.key,
    required this.value,
    required this.onChanged,
    this.min = 0.0,
    this.max = 1.0,
    this.divisions,
  });

  @override
  ConsumerState<TrackedSlider> createState() => _TrackedSliderState();
}

class _TrackedSliderState extends ConsumerState<TrackedSlider> {
  /// dispose 里不能再 ref.read：先取好
  late final IsUserDraggingSliderNotifier _dragFlag = ref.read(
    isUserDraggingSliderProvider.notifier,
  );

  /// 标志是不是这个滑块设成 true 的
  bool _holding = false;

  /// 按下时的值，数值动过之后是 null
  double? _pressedAt;

  void _change(double v) {
    if (v == _pressedAt) return;
    _pressedAt = null;
    if (!_holding) {
      _holding = true;
      _dragFlag.set(true);
    }
    widget.onChanged(v);
  }

  void _release() {
    _pressedAt = null;
    if (!_holding) return;
    _holding = false;
    _dragFlag.set(false);
  }

  @override
  void initState() {
    super.initState();
    _dragFlag;
  }

  @override
  void dispose() {
    if (_holding) _dragFlag.releaseAfterUnmount();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Slider(
      value: widget.value.clamp(widget.min, widget.max),
      min: widget.min,
      max: widget.max,
      divisions: widget.divisions,
      onChanged: _change,
      onChangeStart: (v) => _pressedAt = v,
      onChangeEnd: (_) => _release(),
    );
  }
}

/// 两个把手重合时，指针离它们这么近以内按拖的方向挑
const double _pickByDirectionWithin = 24;

/// 按下、拖动时动哪个把手（`SliderThemeData.thumbSelector`）。回 null 是还不挑，下一次移动时再问。
/// - 两个把手的中心隔开半个把手以上：离指针近的那个；
/// - 更近时：指针离它们 [_pickByDirectionWithin] 以上，在左边就挑左、在右边就挑右；以内按拖的方向。
///
/// [slideOnly]（触屏，见 `appTheme`）：只认横着拖，按下时不挑。[trackSize] 是整个控件的大小：轨道两端各缩进
/// [AppSpacing.inset]
Thumb? selectRangeThumb(
  TextDirection textDirection,
  RangeValues values,
  double tapValue,
  Size thumbSize,
  Size trackSize,
  double dx, {
  bool slideOnly = false,
}) {
  if (slideOnly && dx == 0) return null;
  final width = math.max(0.0, trackSize.width - 2 * AppSpacing.inset);
  final mid = (values.start + values.end) / 2;
  if ((values.end - values.start) * width >= thumbSize.width / 2) return tapValue < mid ? Thumb.start : Thumb.end;
  final fromThumbs = (tapValue - mid) * width;
  if (fromThumbs.abs() >= _pickByDirectionWithin) return fromThumbs < 0 ? Thumb.start : Thumb.end;
  final towardEnd = textDirection == TextDirection.ltr ? dx : -dx;
  if (towardEnd == 0) return null;
  return towardEnd < 0 ? Thumb.start : Thumb.end;
}

Thumb? _selectAnywhere(TextDirection d, RangeValues v, double tap, Size thumb, Size track, double dx) =>
    selectRangeThumb(d, v, tap, thumb, track, dx);

Thumb? _selectSlideOnly(TextDirection d, RangeValues v, double tap, Size thumb, Size track, double dx) =>
    selectRangeThumb(d, v, tap, thumb, track, dx, slideOnly: true);

/// 两个把手的滑块。拖动的标志、拖动中被移出控件树，和 [TrackedSlider] 一样。
///
/// 两个把手能拖到重合；动哪个把手见 [selectRangeThumb]；不拿焦点：快捷键照旧到得了外面，松手后把手周围不留光圈。
/// 轨道两边画出 [feather]（和数值同一个单位）
class TrackedRangeSlider extends ConsumerStatefulWidget {
  final RangeValues values;
  final double min;
  final double max;
  final double feather;
  final ValueChanged<RangeValues> onChanged;

  const TrackedRangeSlider({
    super.key,
    required this.values,
    required this.onChanged,
    this.min = 0.0,
    this.max = 1.0,
    this.feather = 0.0,
  });

  @override
  ConsumerState<TrackedRangeSlider> createState() => _TrackedRangeSliderState();
}

class _TrackedRangeSliderState extends ConsumerState<TrackedRangeSlider> {
  /// dispose 里不能再 ref.read：先取好
  late final IsUserDraggingSliderNotifier _dragFlag = ref.read(isUserDraggingSliderProvider.notifier);

  /// 标志是不是这个滑块设成 true 的
  bool _holding = false;

  void _change(RangeValues v) {
    if (!_holding) {
      _holding = true;
      _dragFlag.set(true);
    }
    widget.onChanged(v);
  }

  void _release() {
    if (!_holding) return;
    _holding = false;
    _dragFlag.set(false);
  }

  @override
  void initState() {
    super.initState();
    _dragFlag;
  }

  @override
  void dispose() {
    if (_holding) _dragFlag.releaseAfterUnmount();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = SliderTheme.of(context);
    final span = widget.max - widget.min;
    final overlay = theme.overlayShape;
    return SliderTheme(
      data: theme.copyWith(
        minThumbSeparation: 0,
        overlayShape: overlay is HitOverlayShape
            ? RangeHitOverlayShape(hit: overlay.hit, paintRadius: overlay.paintRadius)
            : const RangeHitOverlayShape(hit: 48, paintRadius: 24),
        thumbSelector: theme.allowedInteraction == SliderInteraction.slideOnly ? _selectSlideOnly : _selectAnywhere,
        rangeTrackShape: FeatheredRangeTrackShape(feather: span > 0 ? widget.feather / span : 0),
      ),
      child: ExcludeFocus(
        child: RangeSlider(
          values: widget.values,
          min: widget.min,
          max: widget.max,
          onChanged: _change,
          onChangeEnd: (_) => _release(),
        ),
      ),
    );
  }
}
