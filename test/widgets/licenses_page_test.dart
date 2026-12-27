// The open-source licenses on the about page: a tap opens the license page, which lists the native
// libraries.
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/services/app/third_party_licenses.dart';
import 'package:lightkiln/widgets/settings/about_tiles.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

void main() {
  testWidgets('tapping the open-source licenses opens the license page', (tester) async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    LicenseRegistry.reset();
    addTearDown(LicenseRegistry.reset);
    registerThirdPartyLicenses();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          home: const Scaffold(body: SingleChildScrollView(child: AboutTiles())),
        ),
      ),
    );
    await tester.tap(find.text('开源许可'));
    await tester.pump();
    // The page shows a spinner until everything is read, and the files are really read.
    for (var i = 0; i < 50 && find.text('LibRaw').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.text('LibRaw'), findsOneWidget);
    expect(find.text('EdgeSAM'), findsOneWidget);
  });
}
