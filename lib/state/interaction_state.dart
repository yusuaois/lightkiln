import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/geometry/preview_zoom.dart';

/// 用户是否正在拖滑块（也用于渐变手柄、裁剪框）。
///
/// 这个标志从 true 变 false 就是「松手」：`DocumentNotifier` 在那一刻提交事务，直方图、预加载、
/// 拖动时粗一层的 tile 都等它。所以**谁设成 true，谁负责复位，包括自己在拖动中被卸载的时候**
/// （手机上一根手指按着滑块、另一根手指切标签页：控件没了，松手的回调不会再来）。
/// 控件在 dispose 里用 [releaseAfterUnmount]
class IsUserDraggingSliderNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;

  /// 拖动中的控件被卸载时调用（在它的 dispose 里；notifier 要事先取好，dispose 里不能
  /// `ref.read`）。dispose 发生在控件树锁着的时候，那时不能改 provider：延后一拍复位
  void releaseAfterUnmount() => scheduleMicrotask(() {
    if (ref.mounted) state = false;
  });
}

final isUserDraggingSliderProvider =
    NotifierProvider<IsUserDraggingSliderNotifier, bool>(
      IsUserDraggingSliderNotifier.new,
    );

/// 应用是不是在前台（`AppExitGuard` 按 `AppLifecycleState` 更新：resumed / inactive 是前台，hidden / paused /
/// detached 是后台）。后台时不做「没有人在等」的重活：Android 上空闲时取回 RAW 全尺寸像素的解码不开始、
/// 正在进行的取消（`ImageNotifier`；阶段 6 审查的收尾，第 6 项）
class AppForegroundNotifier extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool v) => state = v;
}

final appForegroundProvider = NotifierProvider<AppForegroundNotifier, bool>(
  AppForegroundNotifier.new,
);

/// 全屏预览模式开关
class FullscreenPreviewNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final fullscreenPreviewProvider =
    NotifierProvider<FullscreenPreviewNotifier, bool>(
      FullscreenPreviewNotifier.new,
    );

/// 当前画面缩放比例（InteractiveViewer）
///
/// 画笔光标绘制时需要除以该值，抵消 InteractiveViewer 的缩放，保持屏幕像素固定大小
class ZoomScaleNotifier extends Notifier<double> {
  @override
  double build() => 1.0;
  void set(double v) => state = v;
}

final zoomScaleProvider = NotifierProvider<ZoomScaleNotifier, double>(
  ZoomScaleNotifier.new,
);

/// InteractiveViewer 变换矩阵，取色笔浮窗用于 image→viewport 坐标转换
class ViewportTransformNotifier extends Notifier<Matrix4> {
  @override
  Matrix4 build() => Matrix4.identity();
  void set(Matrix4 v) => state = v;

  /// 现在的变换是哪一个画面的、在多大的视口里定的（`PreviewZoomView` 记下、重建时来问）。
  /// 不是状态的一部分：它变了没有人需要重建
  PreviewViewAnchor? anchor;
}

/// 预览区的缩放 / 平移属于哪一个画面（[owner]：照片 + 输出尺寸），是在什么样的预览区里定的
@immutable
class PreviewViewAnchor {
  final Object owner;

  /// 发布出去的变换所在的预览区
  final PreviewFrame frame;

  /// 用户最后一次定的变换和那时的预览区。预览区变了以后一律从它换算，不从上一次换算的结果接着算：连着变很多次
  /// 误差不累加，中途缩到适应窗口、碰到边界，变回来还是原来的
  final Matrix4 base;
  final PreviewFrame baseFrame;

  const PreviewViewAnchor(this.owner, this.frame, this.base, this.baseFrame);
}

final viewportTransformProvider =
    NotifierProvider<ViewportTransformNotifier, Matrix4>(
      ViewportTransformNotifier.new,
    );

/// 快捷键要预览做的缩放
enum PreviewZoomCommand { fit, oneToOne, zoomIn, zoomOut, toggle }

/// 把缩放的命令交给现在挂着的预览（`PreviewZoomView` 挂上时登记、卸下时撤掉）。进出全屏时新的一个先挂上、旧的后卸下，
/// 所以认最后登记的那个
class PreviewZoomTarget {
  final _views = <bool Function(PreviewZoomCommand)>[];

  void attach(bool Function(PreviewZoomCommand) view) => _views.add(view);
  void detach(bool Function(PreviewZoomCommand) view) => _views.remove(view);

  /// 挂着能缩放的预览
  bool get isAvailable => _views.isNotEmpty;

  /// 没有能缩放的预览（左右对比、水印预览、裁剪编辑、还在加载）时返回 false
  bool run(PreviewZoomCommand command) => _views.isNotEmpty && _views.last(command);
}

final previewZoomTargetProvider = Provider<PreviewZoomTarget>((ref) => PreviewZoomTarget());

/// 按着移动画面的键（空格）：之后落下的指针都是平移，画面上的东西不接；已经按着的不受影响
class PreviewPanHoldNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final previewPanHoldProvider = NotifierProvider<PreviewPanHoldNotifier, bool>(PreviewPanHoldNotifier.new);

/// Alt 按着（取样、擦除这些「按住 Alt」的操作都看它）。Ctrl 一起按着的不算：有的键盘上 AltGr 就是 Ctrl + Alt。
///
/// 不靠界面上的焦点：对话框开着时按下、松开的也认得。松开的那一下可能收不到的有两种，之后再收到 Alt 的按下或重复
/// 之前都算松开：应用离开过前台；按了 Alt + 空格（Windows 的窗口菜单，开着时键都归它，应用没有离开前台）
class AltHeldNotifier extends Notifier<bool> {
  bool _left = false;

  @override
  bool build() {
    HardwareKeyboard.instance.addHandler(_onKey);
    ref.onDispose(() => HardwareKeyboard.instance.removeHandler(_onKey));
    return _held;
  }

  bool get _held => pressed && !HardwareKeyboard.instance.isControlPressed;

  /// Alt 按着，不管 Ctrl 是不是一起按着
  bool get pressed => !_left && HardwareKeyboard.instance.isAltPressed;

  bool _onKey(KeyEvent event) {
    final alt = event.logicalKey == LogicalKeyboardKey.altLeft || event.logicalKey == LogicalKeyboardKey.altRight;
    if (alt && event is! KeyUpEvent) _left = false;
    if (_held && event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.space) _left = true;
    state = _held;
    return false;
  }

  /// 应用离开了前台
  void appLeft() {
    _left = true;
    state = false;
  }
}

final altHeldProvider = NotifierProvider<AltHeldNotifier, bool>(AltHeldNotifier.new);
