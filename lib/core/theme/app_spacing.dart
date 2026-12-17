import 'package:flutter/foundation.dart';

/// 统一间距
class AppSpacing {
  AppSpacing._();

  /// 面板内容的左右边距：分区标题、标签、滑块轨道的起点都在这条线上
  static const inset = 16.0;

  /// 可点的一行（滑块、开关、tab）最小的高：触屏 48，鼠标指针 32
  static const hitTouch = 48.0;
  static const hitPointer = 32.0;
  static double hitFor(TargetPlatform p) =>
      p == TargetPlatform.android || p == TargetPlatform.iOS || p == TargetPlatform.fuchsia ? hitTouch : hitPointer;

  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 20.0;
  static const xxl = 24.0;

  // ── Section 标准间距 ──
  static const sectionTop = 14.0;
  static const sectionBottom = 6.0;
  static const sectionHorizontal = lg; // 16

  // ── Slider tile ──
  static const sliderHorizontal = lg; // 16
  static const sliderVertical = xs; // 4
}

/// 圆角刻度
class AppRadii {
  AppRadii._();

  static const small = 4.0; // 指示条、小标记
  static const control = 8.0; // 按钮、输入框、菜单、行
  static const card = 10.0; // 卡片（围着预览区的那一圈）
  static const sheet = 14.0; // 对话框、底部弹层
}
