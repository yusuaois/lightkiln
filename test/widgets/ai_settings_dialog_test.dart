// "Suggest automatically while tethering" takes effect at once wherever it is switched.
import 'package:e4pix/services/ai/ai_settings.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/settings/ai_tiles.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

void main() {
  late ProviderContainer c;

  /// With automatic suggestions on, opens the dialog from the settings page and unchecks them.
  Future<void> switchOff(WidgetTester tester) async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'ai_auto_tether': true});
    c = ProviderContainer();
    addTearDown(c.dispose);
    c.listen(aiAutoNotifierProvider, (_, _) {});
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: AISettingsLink())),
      ),
    );
    await tester.pumpAndSettle();
    expect(c.read(aiAutoNotifierProvider).enabled, isTrue);
    await tester.tap(find.byType(AISettingsLink));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(Checkbox));
    await tester.tap(find.byType(Checkbox));
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
  }

  testWidgets('switched off in the settings and saved: no more suggestions at once, and still off at the next start', (tester) async {
    await switchOff(tester);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(c.read(aiAutoNotifierProvider).enabled, isFalse);
    expect(await AISettings.getAutoAI(), isFalse);
  });

  testWidgets('cancel: nothing changes', (tester) async {
    await switchOff(tester);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(c.read(aiAutoNotifierProvider).enabled, isTrue);
    expect(await AISettings.getAutoAI(), isTrue);
  });
}
