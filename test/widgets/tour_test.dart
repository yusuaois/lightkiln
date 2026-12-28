// The first-run tour: every step has a button and a text. It appears once, and closes its sample at the end.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:lightkiln/screens/develop_screen.dart';
import 'package:lightkiln/screens/settings_screen.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/tour/tour.dart';
import 'package:lightkiln/widgets/tour/tour_steps.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_permissions.dart';

const _phone = Size(393, 852), _phoneFlat = Size(852, 393), _window = Size(1280, 800);

void main() {
  late FakePermissions permissions;
  setUp(() => permissions = FakePermissions());

  /// Opens the develop page with two photos, or with none. The tour is not shown yet, and its sample opens after
  /// [ready].
  Future<DevelopHarness> open(WidgetTester tester, {bool photos = true, Future<void>? ready}) async {
    final h = await DevelopHarness.pump(
      tester,
      size: _phone,
      overrides: [tourSeenProvider.overrideWithBuild((_, _) => true)],
      home: const TourStarter(child: DevelopScreen()),
    );
    if (photos) return h;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async {
        await ready;
        return p.dirname(h.a);
      },
    );
    final image = h.c.read(imageNotifierProvider.notifier) as dynamic, first = h.c.read(imageNotifierProvider);
    h.c.listen(activeFilePathProvider, (_, path) => image.state = path == null ? const AsyncData<Null>(null) : first);
    h.c.read(shotsNotifierProvider.notifier)
      ..remove(h.a)
      ..remove(h.b);
    await h.settle();
    return h;
  }

  Future<void> start(DevelopHarness h) async {
    h.c.read(tourSeenProvider.notifier).set(false);
    await h.settle();
  }

  List<String> listed(DevelopHarness h) => [for (final s in h.c.read(shotsNotifierProvider)) p.basename(s.path)];
  final tour = find.byType(TourSpotlight);

  testWidgets('every step finds its button, whichever layout has it', (tester) async {
    final h = await open(tester);
    final found = <String>{};
    for (final size in [_phone, _phoneFlat, _window]) {
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      await start(h);
      await tester.tap(find.text('tourStart'));
      while (true) {
        await h.settle();
        final step = tourSteps.firstWhere((s) => [s.name, s.text].every((t) => find.text(t).evaluate().isNotEmpty));
        found.add(step.name);
        final area = tester.widget<TourSpotlight>(tour).area!;
        expect(area.contains(tester.getCenter(find.byIcon(step.icon).first)), isTrue, reason: step.name);
        if (find.text('done').evaluate().isNotEmpty) break;
        await tester.tap(find.text('tourNext'));
      }
      await tester.tap(find.text('done'));
      await h.settle();
    }
    final missing = {for (final s in tourSteps) s.name}.difference(found);
    expect(missing, isEmpty, reason: 'no button has the icon of these steps, see docs/tour.md');
  });

  test('the icon of every step is written at a button', () {
    final code = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart') && p.basename(f.path) != 'tour_steps.dart') f.readAsStringSync(),
    ].join();
    final steps = RegExp(
      r"TourStep\((Icons\.\w+), '(\w+)'",
    ).allMatches(File('lib/widgets/tour/tour_steps.dart').readAsStringSync());
    expect(steps, hasLength(tourSteps.length));
    expect([
      for (final s in steps)
        if (!code.contains(RegExp('${s[1]}\\b'))) s[2],
    ], isEmpty);
  });

  test('the name and the text of every step are translated', () {
    for (final lang in ['zh-CN', 'en-US']) {
      final texts = jsonDecode(File('assets/translations/$lang.json').readAsStringSync()) as Map<String, dynamic>;
      expect(
        {
          'tourWelcomeText',
          'tourWelcomeTextNoCamera',
          for (final s in tourSteps) ...{s.name, s.text, ?s.textWithoutCamera},
        }.difference({...texts.keys}),
        isEmpty,
        reason: lang,
      );
    }
  });

  testWidgets('without a photo it opens the sample and closes it at the end; the next photo opens', (tester) async {
    final h = await open(tester, photos: false);
    await start(h);
    await tester.tap(find.text('tourStart'));
    await tester.pump();
    expect(find.text('tourWelcome'), findsOneWidget, reason: 'waits for the sample');
    await h.until(() => find.text('tourNext').evaluate().isNotEmpty);
    expect(listed(h), ['sample.jpg']);
    while (find.text('done').evaluate().isEmpty) {
      await tester.tap(find.text('tourNext'));
      await h.settle();
    }
    await tester.tap(find.text('done'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('done'), findsOneWidget, reason: 'fades out as it is');
    await h.until(() => h.c.read(shotsNotifierProvider).isEmpty);
    expect(tour, findsNothing);
    expect(h.c.read(activeFilePathProvider), isNull);
    expect((await SharedPreferences.getInstance()).getBool('tour_seen'), isTrue);
    h.c.read(shotsNotifierProvider.notifier).addFiles([h.a]);
    await h.until(() => h.c.read(activeFilePathProvider) == h.a);
    await h.settle();
    expect(tour, findsNothing);
  });

  testWidgets('ended before the sample is open: it closes all the same', (tester) async {
    final ready = Completer<void>();
    final h = await open(tester, photos: false, ready: ready.future);
    final seen = <List<String>>[];
    h.c.listen(shotsNotifierProvider, (_, _) => seen.add(listed(h)));
    await start(h);
    await tester.tap(find.text('tourSkip'));
    await h.settle();
    expect(tour, findsNothing);
    ready.complete();
    await h.until(() => seen.isNotEmpty && seen.last.isEmpty);
    expect(seen.first, ['sample.jpg']);
  });

  testWidgets('the sample cannot be opened: it shows the buttons that are there', (tester) async {
    for (final size in [_phone, _phoneFlat, _window]) {
      final h = await open(tester, photos: false);
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) => throw const FileSystemException('No room'),
      );
      await start(h);
      await tester.tap(find.text('tourStart'));
      await h.settle();
      expect(find.text('tourWelcome'), findsNothing, reason: '$size');
      expect(find.textContaining('1 / '), findsOneWidget, reason: '$size');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await h.settle();
      expect(tour, findsNothing);
      expect(h.c.read(tourSeenProvider), isTrue);
      expect(listed(h), isEmpty);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a photo from the camera that arrives meanwhile stays open', (tester) async {
    final h = await open(tester, photos: false);
    await start(h);
    await h.until(() => listed(h).isNotEmpty);
    h.c.read(shotsNotifierProvider.notifier).onNewShot(File(h.a));
    await h.until(() => h.c.read(activeFilePathProvider) == h.a);
    await tester.tap(find.text('tourSkip'));
    await h.until(() => listed(h).length == 1);
    expect(listed(h), ['a.jpg']);
    expect(h.c.read(activeFilePathProvider), h.a);
  });

  testWidgets('Enter goes on; Skip, Esc and Back end it', (tester) async {
    final h = await open(tester);
    for (final end in [
      () => tester.tap(find.text('tourSkip')),
      () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
      () => tester.binding.handlePopRoute(),
    ]) {
      await start(h);
      for (final count in ['1 /', '2 /']) {
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await h.settle();
        expect(find.textContaining(count), findsOneWidget);
      }
      await end();
      await h.settle();
      expect(tour, findsNothing);
      expect(h.c.read(tourSeenProvider), isTrue);
    }
    expect(listed(h), ['a.jpg', 'b.jpg'], reason: 'the photos of the user stay');
  });

  testWidgets('iOS has no camera connection, and the texts do not mention it', (tester) async {
    final h = await open(tester);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await start(h);
    expect(find.text('tourWelcomeTextNoCamera'), findsOneWidget);
    await tester.tap(find.text('tourStart'));
    final texts = <String>[];
    while (true) {
      await h.settle();
      texts.add(tourSteps.map((step) => step.textHere).firstWhere((text) => find.text(text).evaluate().isNotEmpty));
      if (find.text('done').evaluate().isNotEmpty) break;
      await tester.tap(find.text('tourNext'));
    }
    debugDefaultTargetPlatformOverride = null;
    expect(texts.first, 'tourImport');
    expect(texts.last, 'tourMoreTextNoCamera');
    expect(texts, isNot(contains('tourCamera')));
  });

  testWidgets('again from the settings', (tester) async {
    final h = await open(tester);
    Navigator.of(
      tester.element(find.byType(DevelopScreen)),
    ).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
    await h.settle();
    await tester.scrollUntilVisible(find.text('tour'), 200, scrollable: find.byType(Scrollable).last);
    await tester.ensureVisible(find.text('tour'));
    await h.settle();
    await tester.tap(find.text('tour'));
    await h.settle();
    expect(tour, findsOneWidget);
    expect(find.byType(SettingsScreen), findsNothing);
  });

  testWidgets('the welcome card asks for a permission only when tapped', (tester) async {
    final h = await open(tester);
    await start(h);
    expect(permissions.asked, isEmpty);
    for (final (i, permission) in [Permission.manageExternalStorage, Permission.notification].indexed) {
      expect(find.byIcon(Icons.check), findsNWidgets(i));
      await tester.tap(find.text('tourAllow').first);
      await h.settle();
      expect(permissions.asked.last, permission);
      for (final state in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await h.settle();
    }
    expect(find.text('tourAllow'), findsNothing);
  });
}
