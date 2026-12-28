// What the settings leave out on iOS.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/widgets/settings/editing_tiles.dart';
import 'package:lightkiln/widgets/settings/theme_tiles.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

void main() {
  testWidgets('iOS has no color to follow, so the own color can be chosen at once, and no way to exit', (tester) async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      await tester.pumpWidget(
        ProviderScope(
          key: ValueKey(platform),
          child: const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: Column(children: [ThemeTiles(), EditingTiles()])),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final ios = platform == TargetPlatform.iOS;
      expect(find.text('动态取色（Material You）'), ios ? findsNothing : findsOneWidget);
      expect(find.text('自定义主题色'), ios ? findsOneWidget : findsNothing);
      expect(find.text('退出确认'), ios ? findsNothing : findsOneWidget);
    }
    debugDefaultTargetPlatformOverride = null;
  });
}
