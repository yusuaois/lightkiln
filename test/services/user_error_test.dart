// 给用户看的错误说明：认识的错误类型给翻译键和参数，翻译键在 en-US / zh-CN 里都存在、参数位个数相符；
// 不认识的错误原样显示。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/registry/display_names.dart';
import 'package:e4pix/services/app/user_error.dart';
import 'package:e4pix/services/sr/sr_service.dart';

Map<String, Object?> _translations(String locale) =>
    jsonDecode(File('assets/translations/$locale.json').readAsStringSync()) as Map<String, Object?>;

/// 翻译键在两种语言里都有，`{}` 的个数等于 [args]
void expectTranslated(String key, int args) {
  for (final locale in ['en-US', 'zh-CN']) {
    final text = _translations(locale)[key];
    expect(text, isA<String>(), reason: '$locale 缺少 $key');
    expect('{}'.allMatches(text! as String).length, args, reason: '$locale 的 $key：$text');
  }
}

void main() {
  test('超分的内存不够：说明里是「要有多少可用内存」和「现在有多少」', () {
    const gb = 1 << 30;
    final e = SrInsufficientMemoryException(requiredBytes: 3 * gb, availableBytes: 4 * gb + gb ~/ 2, reserveBytes: 2 * gb);
    expect(userErrorMessage(e), const DisplayName.key(kSuperResNotEnoughMemoryKey, ['5.0', '4.5']));
    expectTranslated(kSuperResNotEnoughMemoryKey, 2);
    // 没有加载翻译时 tr 返回键本身：只确认走的是翻译，不是 toString
    expect(userErrorText(e), isNot(contains('Super resolution failed')));
  });

  test('不认识的错误原样显示', () {
    expect(userErrorMessage(StateError('boom'), path: '/a/b.NEF'), DisplayName.literal(StateError('boom').toString()));
    expect(userErrorText(const SrFailedException('model not loaded')), 'Super resolution failed: model not loaded');
  });
}
