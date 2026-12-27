// Options of the HDR merge: a bottom sheet when narrow and a dialog when wide, with room for all
// texts. Returns what was chosen and remembers it for the next time.
import 'package:lightkiln/core/theme/app_spacing.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/services/hdr/raw_merge_job.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/raw_merge_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/roboto.dart';
import '../helpers/translations.dart';

const _phone = Size(360, 740), _desktop = Size(1280, 800);

void main() {
  late ProviderContainer c;
  late Future<RawMergeOptions?> result;

  /// Opens the options with [count] RAW files selected. [prefs] is what was stored last time.
  Future<void> open(
    WidgetTester tester, {
    Size size = _desktop,
    int count = 3,
    double textScale = 1,
    Map<String, Object> prefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    c = ProviderContainer();
    addTearDown(c.dispose);
    await loadSettings(c);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          key: UniqueKey(),
          theme: appTheme(customColorScheme(0xFF888888)),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => result = showRawMergeDialog(context, count: count),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  T selected<T>(WidgetTester tester) =>
      tester.widget<SegmentedButton<T>>(find.byType(SegmentedButton<T>)).selected.single;
  bool auto(WidgetTester tester) => tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value;
  RawMergeOptions stored() =>
      (dng: c.read(rawMergeDngProvider), deghost: c.read(rawMergeDeghostProvider), auto: c.read(rawMergeAutoProvider));

  testWidgets('bottom sheet when narrow, dialog when wide; starts with DNG, medium and no auto settings', (tester) async {
    for (final size in [_phone, _desktop]) {
      await open(tester, size: size);
      expect(find.byType(BottomSheet), size == _phone ? findsOneWidget : findsNothing);
      expect(find.byType(AlertDialog), size == _phone ? findsNothing : findsOneWidget);
      expect(find.text('hdrMerge  ·  3'), findsOneWidget);
      expect(selected<bool>(tester), isTrue);
      expect(selected<RawMergeDeghost>(tester), RawMergeDeghost.medium);
      expect(auto(tester), isFalse);
      await tap(tester, 'rawMergeStart');
      expect(await result, (dng: true, deghost: RawMergeDeghost.medium, auto: false));
    }
  });

  testWidgets('returns what was chosen, which is there again the next time it opens; a canceled choice is not stored', (tester) async {
    await open(tester);
    await tap(tester, 'qualityHigh');
    await tap(tester, 'rawMergeAuto');
    await tap(tester, 'rawMergeStart');
    const chosen = (dng: true, deghost: RawMergeDeghost.high, auto: true);
    expect(await result, chosen);
    expect(stored(), chosen);

    // The stored values were really written: read them with another container.
    final prefs = await SharedPreferences.getInstance();
    await open(tester, prefs: {for (final key in prefs.getKeys()) key: prefs.get(key)!});
    expect(selected<RawMergeDeghost>(tester), RawMergeDeghost.high);
    expect(auto(tester), isTrue);
    await tap(tester, 'rawMergeDeghostOff');
    await tap(tester, 'rawMergeAuto');
    await tap(tester, 'cancel');
    expect(await result, isNull);
    expect(stored(), chosen);

    await tap(tester, 'open');
    expect(selected<RawMergeDeghost>(tester), RawMergeDeghost.high);
  });

  testWidgets('tap targets are high enough: 48 for touch, 32 for a pointer', (tester) async {
    final platform = defaultTargetPlatform;
    await open(tester, size: platform == TargetPlatform.android ? _phone : _desktop);
    for (final target in [
      find.byType(SegmentedButton<bool>),
      find.byType(SegmentedButton<RawMergeDeghost>),
      find.byType(SwitchListTile),
      find.widgetWithText(TextButton, 'cancel'),
      find.widgetWithText(FilledButton, 'rawMergeStart'),
    ]) {
      expect(tester.getSize(target).height, greaterThanOrEqualTo(AppSpacing.hitFor(platform)), reason: '$target');
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.windows}));

  testWidgets('closing with a tap beside it is a cancel too', (tester) async {
    for (final size in [_phone, _desktop]) {
      await open(tester, size: size);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    }
  });

  testWidgets('save as PNG: the other options collapse, and this is stored without changing the other two', (tester) async {
    await open(tester, prefs: {'raw_merge_deghost': 'low', 'raw_merge_auto': true});
    await tap(tester, 'rawMergePng');
    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.byType(SegmentedButton<RawMergeDeghost>), findsNothing);
    await tap(tester, 'rawMergeStart');
    expect((await result)!.dng, isFalse);
    expect(stored(), (dng: false, deghost: RawMergeDeghost.low, auto: true));

    await tap(tester, 'open');
    expect(selected<bool>(tester), isFalse);
    await tap(tester, 'rawMergeDng');
    expect(selected<RawMergeDeghost>(tester), RawMergeDeghost.low);
    expect(auto(tester), isTrue);
  });

  testWidgets('more than 9 photos: only PNG is possible, with the reason, and the stored choice does not change', (tester) async {
    await open(tester, count: 9);
    expect(find.text('rawMergeTooMany'), findsNothing);
    await open(tester, count: 10);
    expect(find.text('rawMergeTooMany'), findsOneWidget);
    expect(selected<bool>(tester), isFalse);
    await tap(tester, 'rawMergeDng');
    expect(selected<bool>(tester), isFalse);
    await tap(tester, 'rawMergeStart');
    expect((await result)!.dng, isFalse);
    expect(c.read(rawMergeDngProvider), isTrue);
  });

  for (final lang in ['zh-CN', 'en-US']) {
    testWidgets('$lang: fits when narrow, when low and with a large font, and the buttons can be tapped', (tester) async {
      if (!await loadRoboto(tester)) return;
      loadTranslations(lang);
      final start = lang == 'zh-CN' ? '合成' : 'Merge';
      for (final size in [const Size(320, 568), _phone, const Size(740, 360), _desktop]) {
        for (final scale in [1.0, 1.3, 2.0]) {
          await open(tester, size: size, textScale: scale, count: 12);
          await open(tester, size: size, textScale: scale);
          expect(tester.takeException(), isNull, reason: '$size × $scale');
          // In every segment the text stays inside the border, which is 4 smaller at the top and
          // bottom than the area of the button.
          for (final button in find.byWidgetPredicate((w) => w is SegmentedButton).evaluate()) {
            final finder = find.byWidget(button.widget);
            final box = tester.getRect(finder), top = box.top + 4, bottom = box.bottom - 4;
            for (final label in find.descendant(of: finder, matching: find.byType(Text)).evaluate()) {
              final rect = tester.getRect(find.byWidget(label.widget));
              final reason = '${(label.widget as Text).data}: $size × $scale, $rect is not inside $box';
              expect(rect.top >= top && rect.bottom <= bottom, isTrue, reason: reason);
              expect(rect.left >= box.left && rect.right <= box.right, isTrue, reason: reason);
            }
          }
          await tap(tester, start);
          expect(await result, isNotNull);
        }
      }
    });
  }
}
