// The AI settings: "Suggest automatically while tethering" takes effect at once wherever it is
// switched, the chosen model is the one that is used, and nothing is saved without "Save".
import 'package:lightkiln/services/ai/ai_providers.dart';
import 'package:lightkiln/services/ai/ai_settings.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/ai/ai_settings_dialog.dart';
import 'package:lightkiln/widgets/settings/ai_tiles.dart';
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

  /// Opens the dialog with [saved] in the settings file, chooses [label] as the model, types [name]
  /// if there is one, and saves.
  Future<void> choose(WidgetTester tester, Map<String, Object> saved, String label, [String? name]) async {
    loadTranslations('en-US');
    SharedPreferences.setMockInitialValues(saved);
    await tester.pumpWidget(
      const ProviderScope(child: MaterialApp(home: Scaffold(body: AISettingsDialog()))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<String>).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
    if (name != null) await tester.enterText(find.byType(TextField).first, name);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
  }

  testWidgets('a model picked from the list is the one that is used, for every provider', (tester) async {
    for (final preset in AIProviderPreset.all) {
      for (final model in preset.preconfiguredModels) {
        await tester.pumpWidget(const SizedBox());
        await choose(tester, {'ai_provider': preset.id, 'ai_model_${preset.id}': 'some-model'}, model.label);
        expect(await AISettings.getModel(), model.id, reason: preset.id);
      }
    }
  });

  testWidgets('a typed model name is used, and shown again the next time', (tester) async {
    await choose(tester, {}, 'Custom…', 'claude-next');
    expect(await AISettings.getModel('anthropic'), 'claude-next');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      const ProviderScope(child: MaterialApp(home: Scaffold(body: AISettingsDialog()))),
    );
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'claude-next'), findsOneWidget);
  });

  for (final (button, keys) in [
    ('Cancel', ['old', null]),
    ('Save', ['new', 'other']),
  ]) {
    testWidgets('keys typed for two providers stay while the other one is shown, and "$button" leaves $keys', (tester) async {
      loadTranslations('en-US');
      SharedPreferences.setMockInitialValues({'ai_key_anthropic': 'old'});
      await tester.pumpWidget(
        const ProviderScope(child: MaterialApp(home: Scaffold(body: AISettingsDialog()))),
      );
      await tester.pumpAndSettle();
      Future<void> show(String id) async {
        await tester.tap(find.byType(DropdownButtonFormField<String>).first);
        await tester.pumpAndSettle();
        await tester.tap(find.text(AIProviderPreset.byId(id).displayName).last);
        await tester.pumpAndSettle();
      }

      await tester.enterText(find.byType(TextField).last, 'new');
      await show('openai');
      await tester.enterText(find.byType(TextField).last, 'other');
      await show('anthropic');
      expect(find.widgetWithText(TextField, 'new'), findsOneWidget);
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
      final saved = await SharedPreferences.getInstance();
      expect([saved.getString('ai_key_anthropic'), saved.getString('ai_key_openai')], keys);
      expect(saved.getString('ai_provider'), button == 'Save' ? 'anthropic' : null);
    });
  }
}
