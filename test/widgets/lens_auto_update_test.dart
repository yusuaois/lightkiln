// Automatic update of the lens database. Off by default, it sends no request at the start; when on,
// it checks once. The settings have a switch for it.
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/screens/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

/// Opens the main screen and returns the requests sent to the lensfun repository at the start.
Future<List<Uri>> lensRequestsAtStart(WidgetTester tester, Map<String, Object> prefs) async {
  final sent = <Uri>[];
  await http.runWithClient(
    () => DevelopHarness.pump(tester, prefs: prefs),
    () => MockClient((request) async {
      sent.add(request.url);
      return http.Response('', 500);
    }),
  );
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(sent, isNotEmpty, reason: 'the update of the app itself is still checked');
  return sent.where((u) => u.path.contains('/lensfun/')).toList();
}

void main() {
  testWidgets('never set: does not check at the start', (tester) async {
    expect(await lensRequestsAtStart(tester, {}), isEmpty);
  });

  testWidgets('switched on: checks once at the start', (tester) async {
    expect(await lensRequestsAtStart(tester, {'lensfun_auto_update': true}), hasLength(1));
  });

  testWidgets('switching it in the settings stores it and does not check right away', (tester) async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(800, 3000) * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    final sent = <Uri>[];
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(theme: appTheme(customColorScheme(0xFF888888)), home: const SettingsScreen()),
          ),
        );
        await tester.pump();
        final tile = find.byKey(const ValueKey('settingsLensfunAutoUpdate'));
        expect(tester.widget<SwitchListTile>(tile).value, isFalse);
        await tester.tap(tile);
        await tester.pump();
        expect(tester.widget<SwitchListTile>(tile).value, isTrue);
      },
      () => MockClient((request) async {
        sent.add(request.url);
        return http.Response('', 500);
      }),
    );
    expect((await SharedPreferences.getInstance()).getBool('lensfun_auto_update'), isTrue);
    expect(sent, isEmpty);
  });
}
