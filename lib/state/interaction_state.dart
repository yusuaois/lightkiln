import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/geometry/preview_zoom.dart';

/// Whether the user is dragging a slider, gradient handle or crop frame.
///
/// Going from true to false means release: `DocumentNotifier` commits at that moment, and the
/// histogram, prefetch and coarser tiles wait for it. Whoever sets it to true must reset it, also
/// when unmounted during the drag, for example when a second finger switches the tab: the release
/// callback never comes then. Use [releaseAfterUnmount] in dispose.
class IsUserDraggingSliderNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;

  /// Resets the flag for a control unmounted during a drag.
  ///
  /// Call it from dispose with a notifier fetched before, because `ref.read` is not allowed there.
  /// It runs in a microtask: providers must not change while the widget tree is locked.
  void releaseAfterUnmount() => scheduleMicrotask(() {
    if (ref.mounted) state = false;
  });
}

final isUserDraggingSliderProvider =
    NotifierProvider<IsUserDraggingSliderNotifier, bool>(
      IsUserDraggingSliderNotifier.new,
    );

/// Whether the app is in the foreground, set by `AppExitGuard`: resumed and inactive count as
/// foreground; hidden, paused and detached as background.
///
/// In the background no heavy work runs that nobody waits for: idle decodes do not start, and
/// running ones are cancelled.
class AppForegroundNotifier extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool v) => state = v;
}

final appForegroundProvider = NotifierProvider<AppForegroundNotifier, bool>(
  AppForegroundNotifier.new,
);

/// Fullscreen preview.
class FullscreenPreviewNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final fullscreenPreviewProvider =
    NotifierProvider<FullscreenPreviewNotifier, bool>(
      FullscreenPreviewNotifier.new,
    );

/// Current zoom of the InteractiveViewer.
///
/// Divide by it when drawing the brush cursor, so that its line width stays constant on screen.
class ZoomScaleNotifier extends Notifier<double> {
  @override
  double build() => 1.0;
  void set(double v) => state = v;
}

final zoomScaleProvider = NotifierProvider<ZoomScaleNotifier, double>(
  ZoomScaleNotifier.new,
);

/// Transform of the InteractiveViewer, for image → viewport coordinates in the color picker
/// overlay.
class ViewportTransformNotifier extends Notifier<Matrix4> {
  @override
  Matrix4 build() => Matrix4.identity();
  void set(Matrix4 v) => state = v;

  /// Which picture the current transform belongs to and the viewport it was set in. Written by
  /// `PreviewZoomView` and read when it is rebuilt. Not part of the state, because nothing has to
  /// rebuild when it changes.
  PreviewViewAnchor? anchor;
}

/// Picture ([owner]: photo and output size) and preview area that a zoom and pan belong to.
@immutable
class PreviewViewAnchor {
  final Object owner;

  /// Preview area of the published transform.
  final PreviewFrame frame;

  /// The transform last set by the user and the preview area at that time.
  ///
  /// After a resize, always convert from these, not from the last converted transform: errors do
  /// not add up, and the view comes back after passing through fit or an edge.
  final Matrix4 base;
  final PreviewFrame baseFrame;

  const PreviewViewAnchor(this.owner, this.frame, this.base, this.baseFrame);
}

final viewportTransformProvider =
    NotifierProvider<ViewportTransformNotifier, Matrix4>(
      ViewportTransformNotifier.new,
    );

/// Zoom commands from the keyboard.
enum PreviewZoomCommand { fit, oneToOne, zoomIn, zoomOut, toggle }

/// Passes zoom commands to the mounted preview; `PreviewZoomView` registers and unregisters itself.
///
/// The last one registered counts, because the new view is mounted before the old one is unmounted
/// when entering or leaving fullscreen.
class PreviewZoomTarget {
  final _views = <bool Function(PreviewZoomCommand)>[];

  void attach(bool Function(PreviewZoomCommand) view) => _views.add(view);
  void detach(bool Function(PreviewZoomCommand) view) => _views.remove(view);

  /// Whether a zoomable preview is mounted.
  bool get isAvailable => _views.isNotEmpty;

  /// Returns false without a zoomable preview: side-by-side compare, watermark preview, crop
  /// editor, loading.
  bool run(PreviewZoomCommand command) => _views.isNotEmpty && _views.last(command);
}

final previewZoomTargetProvider = Provider<PreviewZoomTarget>((ref) => PreviewZoomTarget());

/// Whether the pan key (Space) is held. Pointers that go down then pan, and nothing in the picture
/// takes them. Those already down are not affected.
class PreviewPanHoldNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final previewPanHoldProvider = NotifierProvider<PreviewPanHoldNotifier, bool>(PreviewPanHoldNotifier.new);

/// Whether Alt is held, for sampling, erasing and other "hold Alt" actions. Not together with Ctrl,
/// because AltGr is Ctrl + Alt on some keyboards.
///
/// Works without focus, so also while a dialog is open. The release can get lost when the app
/// leaves the foreground, and after Alt + Space, which opens the Windows system menu that takes all
/// keys. Until the next press or repeat of Alt it then counts as released.
class AltHeldNotifier extends Notifier<bool> {
  bool _left = false;

  @override
  bool build() {
    HardwareKeyboard.instance.addHandler(_onKey);
    ref.onDispose(() => HardwareKeyboard.instance.removeHandler(_onKey));
    return _held;
  }

  bool get _held => pressed && !HardwareKeyboard.instance.isControlPressed;

  /// Whether Alt is held, with or without Ctrl.
  bool get pressed => !_left && HardwareKeyboard.instance.isAltPressed;

  bool _onKey(KeyEvent event) {
    final alt = event.logicalKey == LogicalKeyboardKey.altLeft || event.logicalKey == LogicalKeyboardKey.altRight;
    if (alt && event is! KeyUpEvent) _left = false;
    if (_held && event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.space) _left = true;
    state = _held;
    return false;
  }

  /// Called when the app leaves the foreground.
  void appLeft() {
    _left = true;
    state = false;
  }
}

final altHeldProvider = NotifierProvider<AltHeldNotifier, bool>(AltHeldNotifier.new);
