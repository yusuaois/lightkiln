// Local adjustments page. After an item is added, the panel scrolls to its row. It does not move
// when everything from the row to the mask components is visible already, nor on a tap on an
// existing item, an undo or a redo.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';

import '../helpers/translations.dart';

const _source = SourceInfo(800, 600);

void main() {
  late ProviderContainer c;

  setUp(() {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    c = ProviderContainer(overrides: [activeSourceInfoProvider.overrideWith((ref) => _source)]);
    c.listen(documentProvider, (_, _) {});
    c.read(activeShotPathProvider.notifier).set('a.jpg');
  });
  tearDown(() => c.dispose());

  /// A photo with [count] brush adjustments and a panel [height] high.
  Future<void> open(WidgetTester tester, {int count = 4, double height = 300, bool still = false}) async {
    c
        .read(documentProvider.notifier)
        .applyLoaded(
          EditDocument(
            source: _source,
            locals: [
              for (var i = 0; i < count; i++)
                LocalAdjustment(
                  id: NodeId('l_$i'),
                  components: [BrushComponent(id: NodeId('c_$i'))],
                  effect: ParamsEffect(LocalParamValues(const {})),
                ),
            ],
          ),
        );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: MediaQuery(
                data: MediaQueryData(disableAnimations: still),
                child: SizedBox(width: 360, height: height, child: const LocalPanel()),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Finder row(int index) => find.byWidgetPredicate((w) => w is LocalRow && w.index == index, skipOffstage: false);
  Rect panel(WidgetTester tester) => tester.getRect(find.byType(LocalPanel));
  ScrollPosition scroll(WidgetTester tester) => tester
      .state<ScrollableState>(find.descendant(of: find.byType(LocalPanel), matching: find.byType(Scrollable)).first)
      .position;
  bool inside(WidgetTester tester, Finder f) {
    final r = tester.getRect(f), all = panel(tester);
    return r.top >= all.top - 0.5 && r.bottom <= all.bottom + 0.5;
  }

  testWidgets('new color adjustment: its row is at the top of the panel and the sampling button is visible; tapping the first item, undo and redo do not scroll', (tester) async {
    await open(tester, height: 340);
    await tester.tap(find.text('颜色'));
    await tester.pumpAndSettle();
    expect(c.read(documentProvider).doc!.locals, hasLength(5));
    expect(tester.getRect(row(4)).top, moreOrLessEquals(panel(tester).top, epsilon: 0.5));
    expect(inside(tester, row(4)), isTrue);
    expect(inside(tester, find.widgetWithText(PillChip, '取样')), isTrue);

    final at = scroll(tester).pixels;
    c.read(documentProvider.notifier).undo();
    await tester.pumpAndSettle();
    c.read(documentProvider.notifier).redo();
    await tester.pumpAndSettle();
    expect(scroll(tester).pixels, lessThanOrEqualTo(at));

    scroll(tester).jumpTo(0);
    await tester.pump();
    await tester.tap(row(0));
    await tester.pumpAndSettle();
    expect(c.read(selectedLocalIdProvider), const NodeId('l_0'));
    expect(scroll(tester).pixels, 0);
  });

  testWidgets('new color adjustment in a panel too low for everything from the new row to the sampling button: the sampling button is visible', (tester) async {
    await open(tester, height: 240);
    await tester.tap(find.text('颜色'));
    await tester.pumpAndSettle();
    expect(inside(tester, find.widgetWithText(PillChip, '取样')), isTrue);
    expect(inside(tester, find.text('点击照片选取颜色')), isTrue);
  });

  for (final name in ['线性', '径向', '画笔']) {
    testWidgets('the same for a new "$name" adjustment', (tester) async {
      await open(tester);
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      expect(tester.getRect(row(4)).top, moreOrLessEquals(panel(tester).top, epsilon: 0.5));
    });
  }

  testWidgets('everything down to the mask components is visible: does not move, even with sliders below', (tester) async {
    await open(tester, count: 0, height: 500);
    await tester.tap(find.text('颜色'));
    await tester.pumpAndSettle();
    expect(scroll(tester).maxScrollExtent, greaterThan(0));
    expect(scroll(tester).pixels, 0);
  });

  testWidgets('animations switched off in the system: jumps there directly', (tester) async {
    await open(tester, still: true);
    await tester.tap(find.text('画笔'));
    await tester.pump();
    await tester.pump();
    expect(tester.getRect(row(4)).top, moreOrLessEquals(panel(tester).top, epsilon: 0.5));
  });
}
