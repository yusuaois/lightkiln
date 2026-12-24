import 'dart:convert';
import 'dart:io';

// ignore: implementation_imports
import 'package:easy_localization/src/localization.dart';
// ignore: implementation_imports
import 'package:easy_localization/src/translations.dart';
import 'package:flutter/widgets.dart';

/// 用真的翻译文件（不加载时 `tr` 返回键名）
void loadTranslations(String lang) {
  final json = File('assets/translations/$lang.json').readAsStringSync();
  Localization.load(
    Locale(lang.split('-').first, lang.split('-').last),
    translations: Translations(jsonDecode(json) as Map<String, dynamic>),
  );
}
