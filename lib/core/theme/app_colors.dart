import 'package:flutter/material.dart';

/// 语义化颜色常量 — 中性深色主题
///
/// 新代码用「角色」那一组；下面按旧名字分的那些逐页换成角色。对比度依次是在 surround / surface / inset / raised 上的值。
class AppColors {
  AppColors._();

  // ── 角色：面（R = G = B，预览区周围不带色偏）──
  static const surround = Color(0xFF121212); // 卡片后面的底
  static const surface = Color(0xFF1E1E1E); // 卡片、面板、预览区那张卡
  static const inset = Color(0xFF242424); // 面板里的工具栏、tab 行、输入框
  static const raised = Color(0xFF2A2A2A); // 对话框、菜单、底部弹层

  // ── 角色：内容（文字和图标）──
  static const text = Color(0xFFEBEBEB); // 标题、标签、改过的数值 15.7 / 14.0 / 13.0 / 12.0
  static const text2 = Color(0xFFA8A8A8); // 滑块标签、说明、没选中的 tab 7.9 / 7.0 / 6.5 / 6.0
  static const text3 = Color(0xFF949494); // 中性的数值、提示、空状态 6.2 / 5.5 / 5.1 / 4.7
  static const textOff = Color(0x61FFFFFF); // 白 38%：只给禁用的控件

  // ── 角色：线 ──
  static const hairline = Color(0x14FFFFFF); // 白 8%：分隔线，不承载信息
  static const outline = Color(0xFF737373); // 控件的边界、滑块的轨道 4.0 / 3.5 / 3.3 / 3.0

  // ── 角色：仪表（滑块）：中性，不用强调色 ──
  static const instrumentFill = Color(0xFFD6D6D6); // 从中性点到拇指那一段
  static const instrumentThumb = Color(0xFFEBEBEB);

  // ── 角色：信号（只表示结果）──
  static const error = Color(0xFFF47067); // 6.6 / 5.8 / 5.4 / 5.0
  static const warning = Color(0xFFFFCA28);
  static const success = Color(0xFF66BB6A);

  // ── 背景（中性黑/灰梯度）──
  static const pureBlack = Color(0xFF000000); // 纯黑（预览区/全屏）
  static const scaffoldBg = Color(0xFF121212); // 主屏背景：极深炭黑
  static const panelBg = Color(0xFF1E1E1E); // 卡片/面板背景：中性深灰
  static const surfaceBg = Color(0xFF242424); // 悬浮元素背景：稍浅灰
  static const elevatedBg = Color(0xFF2A2A2A); // 高层级背景（对话框等）
  static const fallbackBg = Color(0xFF1A1A1A);

  // ── 文字（三梯度亮度）──
  static const textPrimary = Color(0xFFFFFFFF); // 主标题 / 激活态
  static const textSecondary = Color(0xFFE0E0E0); // 次要文字 / 副标题
  static const textTertiary = text3; // 占位 / 禁用态
  // 旧 API 兼容（基于白色的透明度）
  static Color get disabledText => Colors.white.withValues(alpha: 0.38);
  static Color get faintText => Colors.white.withValues(alpha: 0.50);
  static Color get mediumText => Colors.white.withValues(alpha: 0.60);
  static Color get prominentText => Colors.white.withValues(alpha: 0.87);

  // ── 激活/高亮（中性白灰，无彩色）──
  static const active = Color(0xFFFFFFFF);
  static Color get activeBg => Colors.white.withValues(alpha: 0.10);
  static Color get activeValue => Colors.white.withValues(alpha: 0.95);

  // ── 滑块专用 ──
  static const inactiveTrack = outline;

  // ── 边框/分割线 ──
  static Color get subtleBorder => Colors.white.withValues(alpha: 0.05);
  static Color get faintBorder => Colors.white.withValues(alpha: 0.12);
  static Color get lightBorder => Colors.white.withValues(alpha: 0.15);
  static Color get dividerLine => Colors.white.withValues(alpha: 0.08);

  // ── 语义色（降饱和 — 仅不可替代的语义场景使用）──
  static const semanticSuccess = Color(0xFF66BB6A);
  static const semanticWarning = Color(0xFFFFCA28);
  static const semanticError = error;

  // ── 可视化通道色（直方图 / 曲线 / HSL 色相带）──
  // 直方图 RGB
  static const histRed = Color(0xFFFF6464);
  static const histGreen = Color(0xFF60E060);
  static const histBlue = Color(0xFF6088FF);
  // 曲线 RGB + Luminance
  static const curveRed = Color(0xFFE5534B);
  static const curveGreen = Color(0xFF4CAF50);
  static const curveBlue = Color(0xFF5B8DEF);
  static const curveLum = Color(0xFFCCCCCC);
  // HSL 8 色相带
  static const hslBand0 = Color(0xFFE53935);
  static const hslBand1 = Color(0xFFFB8C00);
  static const hslBand2 = Color(0xFFFDD835);
  static const hslBand3 = Color(0xFF43A047);
  static const hslBand4 = Color(0xFF00ACC1);
  static const hslBand5 = Color(0xFF1E88E5);
  static const hslBand6 = Color(0xFF8E24AA);
  static const hslBand7 = Color(0xFFD81B60);

  // ── Debug Log 专用 ──
  // Tag 分类色（降饱和，匹配深色背景）
  static const debugInfra = Color(0xFF7986CB); // indigo-300: Core/Infra
  static const debugAi = Color(0xFFCE93D8); // purple-200: AI/ML
  static const debugImageIO = Color(0xFF80CBC4); // teal-200: Image I/O
  static const debugProcessing = Color(0xFF90CAF9); // blue-200: Processing
  static const debugExportIO = Color(0xFFFFCC80); // orange-200: Export/IO
  static const debugSystem = Color(0xFFB0BEC5); // blue-gray-200: System
  // 时间戳 + 行样式
  static const debugTimestamp = Color(0xFF666666);
  static const debugRowAlt = Color(0x05FFFFFF); // white 2%
  static const debugErrorBg = Color(0x10EF5350); // error 6%
  static const debugErrorBorder = Color(0x60EF5350); // error 38%
}
