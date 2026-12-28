// UI text: every key written as a literal in the code is in both translations, and both have the
// same keys. The UI shows the key itself when it is missing. System file dialogs have a title.

import 'dart:convert';
import 'dart:io';

import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/widgets/develop/tool_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers/translations.dart';

Set<String> _keys(String lang) =>
    (jsonDecode(File('assets/translations/$lang.json').readAsStringSync()) as Map<String, dynamic>).keys.toSet();

void main() {
  final zh = _keys('zh-CN'), en = _keys('en-US');

  test('both translations have the same keys', () {
    expect(zh.difference(en), isEmpty, reason: 'missing in English');
    expect(en.difference(zh), isEmpty, reason: 'missing in Chinese');
  });

  test("every key used in tr('…') in lib/ exists", () {
    // Not preceded by part of a name. Keys with $ in the quotes are composed and are not checked.
    final call = RegExp(r'''(?<![\w$])tr\(\s*(['"])([^'"$]+)\1''');
    final missing = <String>[];
    var found = 0;
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (p.extension(f.path) != '.dart') continue;
      for (final m in call.allMatches(f.readAsStringSync())) {
        found++;
        final key = m[2]!;
        if (!zh.contains(key) || !en.contains(key)) missing.add('${p.basename(f.path)}: $key');
      }
    }
    expect(found, greaterThan(300), reason: 'too few found: the way of writing it has changed');
    expect(missing, isEmpty);
  });

  // pickFolder requires one, so only calls of the package itself are left to check.
  test('every system file dialog has a title of its own: the default one is in English', () {
    final call = RegExp(r'FilePicker\.(pickFiles|getDirectoryPath)\(([^;]*);');
    final calls = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (p.extension(f.path) == '.dart')
          for (final m in call.allMatches(f.readAsStringSync())) (p.basename(f.path), m[2]!),
    ];
    expect(calls.length, greaterThan(3), reason: 'too few found: the way of writing it has changed');
    expect([for (final (file, arguments) in calls) if (!arguments.contains('dialogTitle:')) file], isEmpty);
  });

  // These two use enum names as keys, which the case above cannot find.
  for (final lang in ['zh-CN', 'en-US']) {
    test('the names of the tools and of the HSL colors are translated: $lang', () {
      loadTranslations(lang);
      for (final t in kDevelopToolOrder) {
        expect(developToolTitle(t), isNot(t.name));
      }
      final keys = _keys(lang);
      expect([for (final b in HslBand.values) if (!keys.contains(b.name)) b.name], isEmpty);
    });
  }
}
