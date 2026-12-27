// 让测试里的字和真的一样宽：西文用 Roboto，汉字和全角标点用方块字体（宽 1 em，行高同 Noto Sans SC）
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/theme/app_theme.dart';

import 'roboto.dart';

// 方块字体里没有的字落到测试字体上，也是 1 em 宽
const _fallback = ['CjkBox', 'FlutterTest'];

/// 装字体。没有 Roboto 时返回 false，测试跳过
Future<bool> loadPlainFonts(WidgetTester tester) async {
  if (!await loadRoboto(tester)) return false;
  await tester.runAsync(() {
    final bytes = File('test/fixtures/fonts/cjk_box.ttf').readAsBytesSync();
    return (FontLoader('CjkBox')..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  });
  return true;
}

/// 应用的主题，字体换成 [loadPlainFonts] 装的
ThemeData plainFontTheme() {
  final t = appTheme(customColorScheme(0xFF888888));
  TextTheme all(TextTheme s) => s.apply(fontFamily: 'Roboto', fontFamilyFallback: _fallback);
  TextStyle? one(TextStyle? s) => s?.copyWith(fontFamily: 'Roboto', fontFamilyFallback: _fallback);
  return t.copyWith(
    textTheme: all(t.textTheme),
    primaryTextTheme: all(t.primaryTextTheme),
    appBarTheme: t.appBarTheme.copyWith(titleTextStyle: one(t.appBarTheme.titleTextStyle)),
    dialogTheme: t.dialogTheme.copyWith(
      titleTextStyle: one(t.dialogTheme.titleTextStyle),
      contentTextStyle: one(t.dialogTheme.contentTextStyle),
    ),
    snackBarTheme: t.snackBarTheme.copyWith(contentTextStyle: one(t.snackBarTheme.contentTextStyle)),
    popupMenuTheme: t.popupMenuTheme.copyWith(
      textStyle: one(t.popupMenuTheme.textStyle),
      labelTextStyle: WidgetStatePropertyAll(one(t.popupMenuTheme.textStyle)),
    ),
  );
}

/// 给没有写字体的文字补上：放在 MaterialApp 的 builder 里
Widget plainFontText(Widget child) => DefaultTextStyle.merge(
  style: const TextStyle(fontFamily: 'Roboto', fontFamilyFallback: _fallback),
  child: child,
);
