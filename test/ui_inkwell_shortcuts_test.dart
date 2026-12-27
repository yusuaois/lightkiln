// On Windows, after a click on a control in a panel, the shortcuts of the main screen (↓ / ↑ to
// change photos, digits for the rating, `\` to compare) still reach DevelopScreen.
import 'package:lightkiln/core/keybindings/app_action.dart';
import 'package:lightkiln/core/keybindings/keybinding_service.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const keys = KeybindingState({...kDefaultBindings});
  final screenNode = FocusNode(debugLabel: 'develop');
  final got = <String>[];

  Widget app(Widget child) => ProviderScope(
    child: MaterialApp(
      theme: appTheme(customColorScheme(0xFF888888)),
      home: Scaffold(
        body: Focus(
          focusNode: screenNode,
          autofocus: true,
          // Like DevelopScreen: a Focus outside the Scaffold handles the shortcuts.
          onKeyEvent: (node, e) {
            final a = keys.actionFor(e.logicalKey);
            if (a == null) return KeyEventResult.ignored;
            got.add(
              '${a.name}:${e is KeyDownEvent
                  ? 'down'
                  : e is KeyUpEvent
                  ? 'up'
                  : 'repeat'}',
            );
            return KeyEventResult.handled;
          },
          child: SizedBox(width: 320, child: ListView(children: [child])),
        ),
      ),
    ),
  );

  Future<void> clickThenKeys(WidgetTester tester, Finder target) async {
    await tester.tap(target, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    got.clear();
    for (final k in [
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.backslash,
    ]) {
      await tester.sendKeyDownEvent(k);
      await tester.sendKeyUpEvent(k);
    }
    await tester.pump();
  }

  const want = [
    'nextImage:down', 'nextImage:up', 'prevImage:down', 'prevImage:up', //
    'rate3:down', 'rate3:up', 'compareHold:down', 'compareHold:up',
  ];

  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  testWidgets('switch row (the whole row can be tapped)', (tester) async {
    var on = false;
    await tester.pumpWidget(
      app(
        StatefulBuilder(
          builder: (_, set) => SwitchTile.tile(label: 'row', value: on, onChanged: (v) => set(() => on = v)),
        ),
      ),
    );
    await clickThenKeys(tester, find.text('row'));
    expect(on, isTrue);
    expect(got, want);
    expect(FocusManager.instance.primaryFocus, screenNode);
  }, variant: windows);

  testWidgets('text and icon buttons in section titles', (tester) async {
    var n = 0;
    await tester.pumpWidget(
      app(
        SectionLabel(
          title: 'title',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SectionTextAction(label: 'reset', onPressed: () => n++),
              SectionAction(icon: Icons.show_chart, tooltip: 'curve', onPressed: () => n++),
            ],
          ),
        ),
      ),
    );
    await clickThenKeys(tester, find.text('reset'));
    expect(got, want);
    await clickThenKeys(tester, find.byIcon(Icons.show_chart));
    expect(got, want);
    expect(n, 2);
  }, variant: windows);

  testWidgets('slider row: tap the label, double-tap the value', (tester) async {
    var v = 10.0;
    await tester.pumpWidget(
      app(
        StatefulBuilder(
          builder: (_, set) =>
              DevelopSliderTile(label: 'exposure', value: v, min: -100, max: 100, onChanged: (x) => set(() => v = x)),
        ),
      ),
    );
    await clickThenKeys(tester, find.text('exposure'));
    expect(v, 10, reason: 'tapping the label does not change the value');
    expect(got, want);
    final value = find.text('+10');
    await tester.tap(value, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(value, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(v, 0, reason: 'a double tap on the value returns it to neutral');
    await clickThenKeys(tester, find.text('0'));
    expect(got, want);
  }, variant: windows);

  testWidgets('rounded button for sampling (PillChip)', (tester) async {
    var n = 0;
    await tester.pumpWidget(
      app(PillChip(icon: Icons.colorize_outlined, label: 'sample', isActive: false, onTap: () => n++)),
    );
    await clickThenKeys(tester, find.text('sample'));
    expect(n, 1);
    expect(got, want);
    expect(FocusManager.instance.primaryFocus, screenNode);
  }, variant: windows);

  testWidgets('buttons made of Material + InkWell (as in preset cards and segmented buttons)', (tester) async {
    var n = 0;
    await tester.pumpWidget(
      app(
        Material(
          color: Colors.black12,
          child: InkWell(
            onTap: () => n++,
            child: const SizedBox(height: 32, child: Center(child: Text('seg'))),
          ),
        ),
      ),
    );
    await clickThenKeys(tester, find.text('seg'));
    expect(n, 1);
    expect(got, want);
    expect(FocusManager.instance.primaryFocus, screenNode);
  }, variant: windows);
}
