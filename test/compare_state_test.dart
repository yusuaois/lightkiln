import 'package:lightkiln/state/providers.dart';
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

  test('after two long-press starts, releasing restores the state from before the first', () {
    compare.toggleSplit();
    compare.startHold();
    compare.startHold();
    compare.endHold();
    expect(mode(), CompareViewMode.split);
  });

  test('a release without a press changes nothing', () {
    compare.startHold();
    compare.endHold();
    compare.toggleSplit();
    compare.endHold();
    expect(mode(), CompareViewMode.split);
  });
}
