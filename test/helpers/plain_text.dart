// Makes text in tests as wide as in the app: Roboto for Latin, and a font of square boxes for
// Chinese characters and full-width punctuation (1 em wide, line height of Noto Sans SC).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/theme/app_theme.dart';

import 'roboto.dart';

// Glyphs missing from the box font fall back to the test font, which is 1 em wide too.
const _fallback = ['CjkBox', 'FlutterTest'];

/// Loads the fonts. Returns false when Roboto is missing; the test is then skipped.
Future<bool> loadPlainFonts(WidgetTester tester) async {
  if (!await loadRoboto(tester)) return false;
  await tester.runAsync(() {
    final bytes = File('test/fixtures/fonts/cjk_box.ttf').readAsBytesSync();
    return (FontLoader('CjkBox')..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  });
  return true;
}

/// The app theme with the fonts loaded by [loadPlainFonts].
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

/// Sets the fonts for text that names none. Use it in the builder of MaterialApp.
Widget plainFontText(Widget child) => DefaultTextStyle.merge(
  style: const TextStyle(fontFamily: 'Roboto', fontFamilyFallback: _fallback),
  child: child,
);
