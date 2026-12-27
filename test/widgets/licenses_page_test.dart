// 关于页的「开源许可」：点了打开许可页，里面有原生库的那几项
import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/services/app/third_party_licenses.dart';
import 'package:e4pix/widgets/settings/about_tiles.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

void main() {
  testWidgets('点「开源许可」打开许可页', (tester) async {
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
    // 这一页读完之前一直有转圈的，读文件又是真的在读
    for (var i = 0; i < 50 && find.text('LibRaw').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.text('LibRaw'), findsOneWidget);
    expect(find.text('EdgeSAM'), findsOneWidget);
  });
}
