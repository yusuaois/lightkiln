// The icon style: what is sent to the platform, what is stored, and what happens on a failure. Each
// style must also be known to the Android manifest, the Windows resources and the icons of iOS.
import 'dart:io';

import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/settings/icon_style_tile.dart';
import 'package:lightkiln/widgets/settings/theme_tiles.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

import 'helpers/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('lightkiln/icon');

  /// The calls so far, such as "set navy".
  late List<String> calls;

  /// The style that Android has enabled, or iOS, which calls the default null.
  late String? enabled;

  /// Shortcuts that Windows couldn't change.
  late List<String> locked;
  late bool fails;

  setUp(() {
    calls = [];
    enabled = 'fire';
    locked = [];
    fails = false;
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add([call.method, ?call.arguments].join(' '));
      if (fails) throw PlatformException(code: 'icon');
      if (defaultTargetPlatform == TargetPlatform.windows) return locked;
      if (call.method == 'get') return enabled;
      enabled = call.arguments as String?;
      return null;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
  });

  /// Reads the style, on Windows as main() does it.
  Future<ProviderContainer> start(TargetPlatform platform) async {
    debugDefaultTargetPlatformOverride = platform;
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await loadSettings(c);
    if (platform == TargetPlatform.windows) {
      await c.read(iconStyleProvider.notifier).restore();
    } else {
      await c.read(iconStyleProvider.notifier).loaded;
    }
    return c;
  }

  Future<String?> stored() async => (await SharedPreferences.getInstance()).getString('icon_style');

  test('Android: shows the enabled style, changes it, and stores nothing', () async {
    enabled = 'navy';
    final c = await start(TargetPlatform.android);
    expect(c.read(iconStyleProvider), IconStyle.navy);
    expect(await c.read(iconStyleProvider.notifier).set(IconStyle.mono), isTrue);
    expect(c.read(iconStyleProvider), IconStyle.mono);
    expect(calls, ['get', 'set mono']);
    expect(await stored(), isNull);
  });

  test('iOS: the default style is the main icon, which has no name', () async {
    enabled = null;
    final c = await start(TargetPlatform.iOS);
    expect(c.read(iconStyleProvider), IconStyle.fire);
    expect(await c.read(iconStyleProvider.notifier).set(IconStyle.navy), isTrue);
    expect((await start(TargetPlatform.iOS)).read(iconStyleProvider), IconStyle.navy);
    expect(await c.read(iconStyleProvider.notifier).set(IconStyle.fire), isTrue);
    expect(calls, ['get', 'set navy', 'get', 'set']);
    expect(await stored(), isNull);
  });

  test('Windows: the default needs nothing at the start', () async {
    final c = await start(TargetPlatform.windows);
    expect(c.read(iconStyleProvider), IconStyle.fire);
    expect(calls, isEmpty);
  });

  test('Windows: another style is stored, and applied once at the next start', () async {
    final c = await start(TargetPlatform.windows);
    expect(await c.read(iconStyleProvider.notifier).set(IconStyle.celadon), isTrue);
    expect(calls, ['set ${IconStyle.celadon.index}']);
    calls.clear();
    final next = await start(TargetPlatform.windows);
    expect(next.read(iconStyleProvider), IconStyle.celadon);
    expect(calls, ['set ${IconStyle.celadon.index}']);
    await next.read(iconStyleProvider.notifier).set(IconStyle.fire);
    calls.clear();
    await start(TargetPlatform.windows);
    expect(calls, isEmpty);
  });

  test('Windows: the style is known before the first frame', () async {
    SharedPreferences.setMockInitialValues({'icon_style': 'mono'});
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await loadSettings(c);
    expect(c.read(iconStyleProvider), IconStyle.mono);
    expect(calls, isEmpty);
  });

  test('Windows: a shortcut that cannot be changed only leaves a line in the log', () async {
    locked = [r'D:\Desktop\Lightkiln.lnk'];
    final log = <String?>[];
    final print = debugPrint;
    debugPrint = (line, {wrapWidth}) => log.add(line);
    addTearDown(() => debugPrint = print);
    final c = await start(TargetPlatform.windows);
    expect(await c.read(iconStyleProvider.notifier).set(IconStyle.navy), isTrue);
    expect(log, ['[Icon] shortcuts not changed: ${locked.single}']);
    expect(await stored(), 'navy');
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS, TargetPlatform.windows]) {
    test('${platform.name}: a failure keeps the old style', () async {
      final c = await start(platform);
      await c.read(iconStyleProvider.notifier).set(IconStyle.purple);
      final before = await stored();
      fails = true;
      expect(await c.read(iconStyleProvider.notifier).set(IconStyle.navy), isFalse);
      expect(c.read(iconStyleProvider), IconStyle.purple);
      expect(await stored(), before);
    });
  }

  test('an unknown style, or no answer: the default is shown', () async {
    enabled = 'pink';
    expect((await start(TargetPlatform.android)).read(iconStyleProvider), IconStyle.fire);
    fails = true;
    expect((await start(TargetPlatform.android)).read(iconStyleProvider), IconStyle.fire);
    fails = false;
    SharedPreferences.setMockInitialValues({'icon_style': 'pink'});
    calls.clear();
    expect((await start(TargetPlatform.windows)).read(iconStyleProvider), IconStyle.fire);
    expect(calls, isEmpty);
  });

  Future<void> settings(WidgetTester tester) async {
    loadTranslations('en-US');
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: ThemeTiles())),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('chosen in the settings; a failure is reported', (tester) async {
    await settings(tester);
    Future<void> choose(String name) async {
      await tester.tap(find.byType(IconStyleTile));
      await tester.pumpAndSettle();
      expect([
        for (final s in IconStyle.values) find.text(iconStyleName(s)).evaluate().length,
      ], everyElement(greaterThan(0)));
      await tester.tap(find.text(name).last);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
    }

    await choose('Navy');
    expect(find.text('Navy'), findsOneWidget);
    expect(calls, ['get', 'set navy']);
    // The same again changes nothing.
    await choose('Navy');
    expect(calls, hasLength(2));
    expect(find.byType(SnackBar), findsNothing);
    fails = true;
    await choose('Celadon');
    expect(find.text('Navy'), findsOneWidget);
    expect(find.text('Failed to change the icon'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('offered only where the app can change its icon', (tester) async {
    await settings(tester);
    final offered = find.byType(IconStyleTile).evaluate().isNotEmpty;
    expect(offered, {TargetPlatform.android, TargetPlatform.windows}.contains(defaultTargetPlatform));
    if (!offered) expect(calls, isEmpty);
  }, variant: TargetPlatformVariant.desktop());

  group('each style is known to', () {
    final names = [for (final s in IconStyle.values) s.name];

    test('the app', () {
      for (final s in IconStyle.values) {
        for (final path in [s.asset, s.smallAsset]) {
          expect(File(path).existsSync(), isTrue, reason: path);
        }
      }
    });

    test('the Android manifest', () {
      const main = 'android/app/src/main';
      final aliases = XmlDocument.parse(
        File('$main/AndroidManifest.xml').readAsStringSync(),
      ).findAllElements('activity-alias');
      String icon(String name) => name == names.first ? 'launcher_icon' : 'launcher_icon_$name';
      expect(
        [
          for (final a in aliases)
            [
              for (final key in ['name', 'enabled', 'icon', 'targetActivity']) a.getAttribute('android:$key'),
            ],
        ],
        [
          for (final name in names) ['.icon.$name', '${name == names.first}', '@mipmap/${icon(name)}', '.MainActivity'],
        ],
      );
      for (final name in names) {
        for (final path in ['mipmap-anydpi-v26/${icon(name)}.xml', 'mipmap-xxxhdpi/${icon(name)}.png']) {
          expect(File('$main/res/$path').existsSync(), isTrue, reason: path);
        }
      }
    });

    test('the Windows resources', () {
      const runner = 'windows/runner';
      final first = int.parse(
        RegExp(r'IDI_APP_ICON +(\d+)').firstMatch(File('$runner/resource.h').readAsStringSync())![1]!,
      );
      final icons = RegExp(
        r'^(\w+) +ICON +"resources\\\\(.+)"',
        multiLine: true,
      ).allMatches(File('$runner/Runner.rc').readAsStringSync());
      expect(
        {for (final m in icons) int.tryParse(m[1]!) ?? first: m[2]},
        {for (final s in IconStyle.values) first + s.index: s.index == 0 ? 'app_icon.ico' : 'app_icon_${s.name}.ico'},
      );
      for (final m in icons) {
        expect(File('$runner/resources/${m[2]}').existsSync(), isTrue, reason: m[2]);
      }
    });

    test('the icons of iOS', () {
      const runner = 'ios/Runner';
      final folders = [
        for (final folder in Directory('$runner/Assets.xcassets').listSync())
          if (folder.path.endsWith('.appiconset')) folder.uri.pathSegments.lastWhere((name) => name.isNotEmpty),
      ];
      expect(folders, unorderedEquals([
        for (final name in names) name == names.first ? 'AppIcon.appiconset' : 'AppIcon-$name.appiconset',
      ]));
      // Without it Xcode takes only the first.
      expect(
        File('$runner.xcodeproj/project.pbxproj').readAsStringSync(),
        contains('ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS = YES;'),
      );
    });
  });
}
