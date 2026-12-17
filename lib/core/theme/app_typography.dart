import 'package:flutter/material.dart';

/// 统一字号系统 — 所有 inline TextStyle 应迁移至此
///
/// 新代码用「字号表」那一组：4 个字号（11 / 12 / 14 / 16）、两个字重；下面的旧名字逐页换掉
class AppTypography {
  AppTypography._();

  // ── 字号表 ──
  /// 提示、单位、tab 的字、次要元数据
  static const caption = TextStyle(fontSize: 11);

  /// 编辑面板的分区标识（固定的英文大写）
  static const sectionTag = TextStyle(fontSize: 11, fontWeight: FontWeight.w600, letterSpacing: 1.4);

  /// 滑块标签、行标签、小按钮的字
  static const label = TextStyle(fontSize: 12);

  /// 数值读数：等宽数字，不换字体
  static const value = TextStyle(
    fontSize: 12,
    fontWeight: FontWeight.w500,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  /// 对话框正文、设置页的行、列表
  static const body = TextStyle(fontSize: 14);

  /// 设置页的行标题、面板里的小标题（不大写、不加字距）
  static const title = TextStyle(fontSize: 14, fontWeight: FontWeight.w600);

  /// 对话框、页面的标题
  static const headline = TextStyle(fontSize: 16, fontWeight: FontWeight.w600);

  // ── 标签（Section labels, button labels, metadata）──
  static const labelSmall = TextStyle(fontSize: 10, letterSpacing: 1.4);
  static const labelMedium = TextStyle(fontSize: 10.5);

  // ── 正文（Secondary labels, dialog text, slider values）──
  static const bodySmall = TextStyle(fontSize: 11);
  static const bodyMedium = TextStyle(fontSize: 11.5);
  static const bodyLarge = TextStyle(fontSize: 12);

  // ── 标题（Section headers, settings subtitles）──
  static const titleSmall = TextStyle(fontSize: 12.5);
  static const titleMedium = TextStyle(
    fontSize: 13.5,
    fontWeight: FontWeight.w600,
  );

  // ── 大标题（Dialog titles, screen headings）──
  static const headlineSmall = TextStyle(fontSize: 15);
  static const headlineMedium = TextStyle(fontSize: 16);
}
