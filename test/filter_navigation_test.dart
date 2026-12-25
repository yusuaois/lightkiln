// 筛选开着时往哪一张走：上一张 / 下一张（stepVisible），当前这张看不见了换到哪一张（nearestVisible）
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/state/providers.dart';

void main() {
  final all = [
    for (final name in ['a', 'b', 'c', 'd', 'e']) TetheredShot(path: name, filename: name, detectedAt: DateTime(2026)),
  ];
  List<TetheredShot> only(String names) => [
    for (final s in all)
      if (names.contains(s.path)) s,
  ];

  group('stepVisible', () {
    // 看得见的、当前、下一张、上一张
    for (final (visible, active, next, prev) in [
      ('abcde', 'b', 'c', 'a'),
      ('abcde', 'e', 'a', 'd'),
      ('abcde', 'a', 'b', 'e'),
      ('bd', 'b', 'd', 'd'),
      ('bd', 'c', 'd', 'b'),
      ('bd', 'e', 'b', 'd'),
      ('bd', 'a', 'b', 'd'),
      ('c', 'c', 'c', 'c'),
      ('', 'c', null, null),
      ('abcde', 'x', null, null),
    ]) {
      test('看得见 [$visible]，当前 $active', () {
        expect(stepVisible(all, only(visible), active, 1), next);
        expect(stepVisible(all, only(visible), active, -1), prev);
      });
    }
  });

  group('nearestVisible', () {
    for (final (visible, active, to) in [
      ('abde', 'c', 'd'),
      ('ae', 'b', 'e'),
      ('abcd', 'e', 'd'),
      ('ab', 'd', 'b'),
      ('bcde', 'a', 'b'),
      ('', 'c', null),
      ('abcde', 'x', null),
    ]) {
      test('看得见 [$visible]，当前 $active', () => expect(nearestVisible(all, only(visible), active), to));
    }
  });
}
