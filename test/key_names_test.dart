// Names of keys in the settings and in tooltips.
import 'package:lightkiln/core/keybindings/app_action.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('names of keys', () {
    for (final (key, name) in [
      (null, '—'),
      (LogicalKeyboardKey.space, 'Space'),
      (LogicalKeyboardKey.arrowDown, '↓'),
      (LogicalKeyboardKey.arrowUp, '↑'),
      (LogicalKeyboardKey.backslash, r'\'),
      (LogicalKeyboardKey.f11, 'F11'),
      (LogicalKeyboardKey.keyR, 'R'),
      (LogicalKeyboardKey.pageDown, 'Page Down'),
    ]) {
      expect(keyDisplayName(key), name);
    }
  });
}
