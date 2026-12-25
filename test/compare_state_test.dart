import 'package:e4pix/state/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ProviderContainer c;
  late CompareModeNotifier compare;
  CompareViewMode mode() => c.read(compareViewModeProvider);

  setUp(() {
    c = ProviderContainer();
    addTearDown(c.dispose);
    compare = c.read(compareViewModeProvider.notifier);
  });

  test('收到两次长按开始：松手还是回到第一次之前', () {
    compare.toggleSplit();
    compare.startHold();
    compare.startHold();
    compare.endHold();
    expect(mode(), CompareViewMode.split);
  });

  test('没有按着时来的松手不动', () {
    compare.startHold();
    compare.endHold();
    compare.toggleSplit();
    compare.endHold();
    expect(mode(), CompareViewMode.split);
  });
}
