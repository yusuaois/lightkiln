import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

/// 跟系统 Slider 用法完全一样，多做一件事：拖动期间自动更新
/// `isUserDraggingSliderProvider` —— 让 preview / histogram 据此降级渲染。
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
      onChanged: widget.onChanged,
      onChangeStart: (_) {
        _holding = true;
        _dragFlag.set(true);
      },
      onChangeEnd: (_) {
        _holding = false;
        _dragFlag.set(false);
      },
    );
  }
}
