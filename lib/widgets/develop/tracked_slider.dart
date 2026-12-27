import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_spacing.dart';
import '../../core/theme/neutral_slider.dart';
import '../../state/providers.dart';

/// A [Slider] that also sets `isUserDraggingSliderProvider` during a drag, so that preview and
/// histogram render at lower quality.
///
/// A drag starts only when the value has changed. Slider calls onChanged once on press: with a
/// mouse it has the value at that point, on touch screens (which accept horizontal drags only, see
/// `appTheme`) the current one, because the finger usually scrolls the panel.
///
/// When unmounted during a drag, for example because another finger switches the tab, Slider never
/// calls onChangeEnd. dispose then resets the flag, or the transaction would stay open and edits
/// would not reach the history or be saved.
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
  /// ref.read is not allowed in dispose, so read it here
  late final IsUserDraggingSliderNotifier _dragFlag = ref.read(
    isUserDraggingSliderProvider.notifier,
  );

  /// Whether this slider has set the flag.
  bool _holding = false;

  /// Value on press, null once it has changed.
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

/// When both handles are at the same place and the pointer is within this distance, the direction
/// of the drag selects the handle.
const double _pickByDirectionWithin = 24;

/// Handle to move on press and drag (`SliderThemeData.thumbSelector`). Null leaves it open until
/// the next move.
///
/// - Handles at least half a handle apart: the one nearer to the pointer.
/// - Closer: beyond [_pickByDirectionWithin] from them, the left one for a pointer on the left and
///   the right one on the right; within it, by the direction of the drag.
///
/// With [slideOnly] (touch screens, see `appTheme`) only horizontal drags count, and a press
/// selects none. [trackSize] is the size of the whole widget, with the track inset by
/// [AppSpacing.inset] at both ends.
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

/// Slider with two handles. Sets the drag flag and handles unmounting like [TrackedSlider].
///
/// The handles can be dragged onto each other; [selectRangeThumb] decides which one moves. Takes no
/// focus, so shortcuts still reach the outside and no halo stays after release. Draws [feather] on
/// both sides of the range, in the unit of the values.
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
  /// ref.read is not allowed in dispose, so read it here
  late final IsUserDraggingSliderNotifier _dragFlag = ref.read(isUserDraggingSliderProvider.notifier);

  /// Whether this slider has set the flag.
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
