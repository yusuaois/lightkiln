// 界面文字：代码里写成字面量的键两份翻译里都有，两份翻译的键一样。缺了的，界面上显示的是键名

import 'dart:convert';
import 'dart:io';

import 'package:e4pix/core/models/hsl_bands.dart';
import 'package:e4pix/widgets/develop/tool_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers/translations.dart';

Set<String> _keys(String lang) =>
    (jsonDecode(File('assets/translations/$lang.json').readAsStringSync()) as Map<String, dynamic>).keys.toSet();

void main() {
  final zh = _keys('zh-CN'), en = _keys('en-US');

  test('两份翻译的键一样', () {
    expect(zh.difference(en), isEmpty, reason: '英文里没有');
    expect(en.difference(zh), isEmpty, reason: '中文里没有');
  });

  test("lib/ 里 tr('…') 用到的键都有", () {
    // 前面不是名字的一部分；引号里有 $ 的是拼出来的，不查
    final call = RegExp(r'''(?<![\w$])tr\(\s*(['"])([^'"$]+)\1''');
    final missing = <String>[];
    var found = 0;
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (p.extension(f.path) != '.dart') continue;
      for (final m in call.allMatches(f.readAsStringSync())) {
        found++;
        final key = m[2]!;
        if (!zh.contains(key) || !en.contains(key)) missing.add('${p.basename(f.path)}：$key');
      }
    }
    expect(found, greaterThan(300), reason: '扫到的太少：写法变了');
    expect(missing, isEmpty);
  });

  // 这两处拿枚举的名字当键，上面那条扫不到
  for (final lang in ['zh-CN', 'en-US']) {
    test('工具和 HSL 各色的名字都有翻译：$lang', () {
      loadTranslations(lang);
      for (final t in kDevelopToolOrder) {
        expect(developToolTitle(t), isNot(t.name));
      }
      final keys = _keys(lang);
      expect([for (final b in HslBand.values) if (!keys.contains(b.name)) b.name], isEmpty);
    });
  }
}
