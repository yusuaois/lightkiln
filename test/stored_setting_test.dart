// Settings stored in the preferences. After a restart the first use already gets the stored value.
// A change made before they are read is not overwritten by the old value. Unknown values become the
// default. In a setting with several items (shortcuts, watermark) only the unknown item becomes the
// default.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/keybindings/app_action.dart';
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/render/cache/decoded_image_cache.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/state/stored_setting.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ProviderContainer open([Map<String, Object>? prefs]) {
    if (prefs != null) SharedPreferences.setMockInitialValues(prefs);
    final c = ProviderContainer();
    addTearDown(c.dispose);
    return c;
  }

  Map<String, Object?> all(ProviderContainer c) => {
    'sidecar_enabled': c.read(sidecarEnabledProvider),
    'tether_default_folder': c.read(tetherFolderProvider),
    'export_format': c.read(exportFormatProvider).name,
    'export_folder': c.read(exportFolderProvider),
    'export_template': c.read(exportTemplateProvider),
    'skip_exit_confirm': c.read(skipExitConfirmProvider),
    'update_check_on_start': c.read(updateCheckOnStartProvider),
    'preserve_history': c.read(preserveHistoryProvider),
    'lensfun_auto_update': c.read(lensfunAutoUpdateProvider),
    'import_mode': c.read(importModeProvider).name,
    'preview_quality': c.read(previewQualityProvider).name,
    'export_jpeg_quality': c.read(exportQualityProvider),
    'image_cache_capacity': c.read(imageCacheCapacityProvider),
    'theme_dynamic_color': c.read(dynamicColorEnabledProvider),
    'theme_seed_color': c.read(seedColorProvider),
    'sr_pace': c.read(srPaceProvider),
    'stroke_smoothing': c.read(strokeSmoothingProvider),
  };

  // All differ from the defaults.
  const stored = <String, Object>{
    'sidecar_enabled': false,
    'tether_default_folder': '/photos',
    'export_format': 'jpeg',
    'export_folder': '/out',
    'export_template': '{name}_x',
    'skip_exit_confirm': true,
    'update_check_on_start': false,
    'preserve_history': false,
    'lensfun_auto_update': true,
    'import_mode': 'rawOnly',
    'preview_quality': 'low',
    'export_jpeg_quality': 80,
    'image_cache_capacity': 5,
    'theme_dynamic_color': false,
    'theme_seed_color': 0xFF123456,
    'sr_pace': 31.5,
    'stroke_smoothing': 0.3,
    'watermark_config': '{"enabled":true,"imageScale":0.5}',
  };

  test('read at startup, so the first use gets the stored value', () async {
    final c = open(stored);
    await loadSettings(c);
    expect({...all(c), 'watermark_config': stored['watermark_config']}, stored);
    expect(c.read(watermarkConfigProvider).imageScale, 0.5);
    expect(c.read(watermarkConfigProvider).enabled, isFalse, reason: 'starts switched off every time the app opens');
    expect(DecodedImageCache.instance.capacity, 5);
  });

  test('never stored, or stored value unknown: the default', () async {
    final fresh = open({});
    final defaults = all(fresh);
    await loadSettings(fresh);
    expect(all(fresh), defaults);
    expect(DecodedImageCache.instance.capacity, defaults['image_cache_capacity']);

    final bad = open({
      for (final k in stored.keys) k: stored[k] is String ? 7 : 'broken',
      'import_mode': 'no such mode',
      'export_template': '',
      'watermark_config': '{',
    });
    await loadSettings(bad);
    expect(all(bad), defaults);
    expect(bad.read(watermarkConfigProvider).imageScale, const WatermarkConfig().imageScale);
  });

  test('a change is stored and read back after a restart', () async {
    final c = open({});
    await loadSettings(c);
    await c.read(tetherFolderProvider.notifier).set('/a');
    await c.read(importModeProvider.notifier).set(ImportMode.all);
    await c.read(exportQualityProvider.notifier).set(10);
    expect(c.read(exportQualityProvider), 50, reason: 'clamped to the allowed range');
    await c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig(enabled: true, customExifText: '字'));
    await c.read(imageCacheCapacityProvider.notifier).set(2);
    expect(DecodedImageCache.instance.capacity, 2);
    await c.read(strokeSmoothingProvider.notifier).set(0.256);

    final again = open();
    await loadSettings(again);
    expect(again.read(tetherFolderProvider), '/a');
    expect(again.read(importModeProvider), ImportMode.all);
    expect(again.read(exportQualityProvider), 50);
    expect(again.read(watermarkConfigProvider).customExifText, '字');
    expect(again.read(strokeSmoothingProvider), 0.26);

    await again.read(tetherFolderProvider.notifier).set(null);
    expect((await SharedPreferences.getInstance()).containsKey('tether_default_folder'), isFalse);
  });

  test('changed before it was read: the old value that is read later does not overwrite it', () async {
    final c = open(stored);
    // The preferences are already in memory, so the old value is read before the new one is stored.
    await SharedPreferences.getInstance();
    final n = c.read(importModeProvider.notifier);
    final saved = n.set(ImportMode.all);
    await n.loaded;
    await saved;
    expect(c.read(importModeProvider), ImportMode.all);
  });

  test('stored value out of range: clamped', () async {
    final c = open({'export_jpeg_quality': 300});
    await loadSettings(c);
    expect(c.read(exportQualityProvider), 100);
  });

  test('disposed before it was read: no error', () async {
    final c = ProviderContainer();
    final StoredSetting<bool> n = c.read(sidecarEnabledProvider.notifier);
    c.dispose();
    await n.loaded;
  });

  group('shortcuts', () {
    final j = LogicalKeyboardKey.keyJ.keyId, k = LogicalKeyboardKey.keyK.keyId;

    /// Opens and waits until it is read.
    Future<ProviderContainer> openKeys(String saved) async {
      final c = open({'keybindings_v1': saved});
      c.read(keybindingServiceProvider);
      await pumpEventQueue();
      return c;
    }

    Future<Object?> onDisk() async => (await SharedPreferences.getInstance()).get('keybindings_v1');

    test('one item unreadable: it gets the default key and the others stay, also after a key is changed', () async {
      final c = await openKeys(jsonEncode({'rate1': j, 'rate2': 'Ctrl+2', 'enterCrop': null, 'flagPick': 1.5, 'something else': []}));
      final keys = c.read(keybindingServiceProvider.notifier);
      expect(keys.keyFor(AppAction.rate1), LogicalKeyboardKey.keyJ);
      expect(keys.keyFor(AppAction.enterCrop), isNull, reason: 'a cleared key stays empty');
      expect(keys.keyFor(AppAction.rate2), LogicalKeyboardKey.digit2);
      expect(keys.keyFor(AppAction.flagPick), LogicalKeyboardKey.keyP);

      await keys.setBinding(AppAction.rate3, LogicalKeyboardKey.keyK);
      final saved = jsonDecode(await onDisk() as String) as Map<String, dynamic>;
      expect((saved['rate1'], saved['rate3'], saved['enterCrop']), (j, k, null));
    });

    test('everything unreadable: the default keys are used, and the stored text is unchanged when the app is only opened and closed', () async {
      const damaged = '{"rate1": 10';
      final c = await openKeys(damaged);
      expect(c.read(keybindingServiceProvider).bindings, kDefaultBindings);
      c.dispose();
      await pumpEventQueue();
      expect(await onDisk(), damaged);
    });
  });

  test('watermark: unreadable items get the default, the others are read, and numbers are clamped to the slider range', () {
    const mine = WatermarkConfig(borderWidth: 40, logoBrand: 'sony', customExifText: '文字', fontWeightIndex: 4);
    final json = mine.toJson();
    expect(WatermarkConfig.fromJson({...json, 'backgroundType': 'a kind added later', 'showExif': 'yes', 'fontSize': const []}), mine);
    expect(WatermarkConfig.fromJson(json), mine);

    const huge = 1e300;
    final far = WatermarkConfig.fromJson({
      ...json,
      for (final key in json.keys)
        if (json[key] is num && key != 'version' && key != 'backgroundColor') key: huge,
      'enabledExifFields': const ['iso', 'no such field', 3],
    });
    expect(far.enabledExifFields, {ExifField.iso});
    expect((far.borderWidth, far.fontSize, far.fontWeightIndex, far.textPadding), (200.0, 36.0, 4, 60.0));
    expect(WatermarkConfig.fromJson({...json, 'fontWeightIndex': -huge, 'fontSize': 0}).fontSize, 8);
  });
}
