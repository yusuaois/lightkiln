// Settings stored in the preferences. After a restart the first use already gets the stored value.
// A change made before they are read is not overwritten by the old value. Unknown values become the
// default. In a setting with several items (shortcuts, watermark) only the unknown item becomes the
// default.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/keybindings/app_action.dart';
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/render/cache/decoded_image_cache.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/state/stored_setting.dart';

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

  test('启动时读完，第一次用到的就是存着的', () async {
    final c = open(stored);
    await loadSettings(c);
    expect({...all(c), 'watermark_config': stored['watermark_config']}, stored);
    expect(c.read(watermarkConfigProvider).imageScale, 0.5);
    expect(c.read(watermarkConfigProvider).enabled, isFalse, reason: '每次打开都从关着开始');
    expect(DecodedImageCache.instance.capacity, 5);
  });

  test('没有存过、存的认不出：默认值', () async {
    final fresh = open({});
    final defaults = all(fresh);
    await loadSettings(fresh);
    expect(all(fresh), defaults);
    expect(DecodedImageCache.instance.capacity, defaults['image_cache_capacity']);

    final bad = open({
      for (final k in stored.keys) k: stored[k] is String ? 7 : '坏的',
      'import_mode': '没有这一种',
      'export_template': '',
      'watermark_config': '{',
    });
    await loadSettings(bad);
    expect(all(bad), defaults);
    expect(bad.read(watermarkConfigProvider).imageScale, const WatermarkConfig().imageScale);
  });

  test('改了就存，重开读回来', () async {
    final c = open({});
    await loadSettings(c);
    await c.read(tetherFolderProvider.notifier).set('/a');
    await c.read(importModeProvider.notifier).set(ImportMode.all);
    await c.read(exportQualityProvider.notifier).set(10);
    expect(c.read(exportQualityProvider), 50, reason: '收到能选的范围里');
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

  test('读完之前改过的：读回来的旧值不盖上去', () async {
    final c = open(stored);
    // The preferences are already in memory, so the old value is read before the new one is stored.
    await SharedPreferences.getInstance();
    final n = c.read(importModeProvider.notifier);
    final saved = n.set(ImportMode.all);
    await n.loaded;
    await saved;
    expect(c.read(importModeProvider), ImportMode.all);
  });

  test('存着的超出范围的：收进来', () async {
    final c = open({'export_jpeg_quality': 300});
    await loadSettings(c);
    expect(c.read(exportQualityProvider), 100);
  });

  test('没读完就释放：不出错', () async {
    final c = ProviderContainer();
    final StoredSetting<bool> n = c.read(sidecarEnabledProvider.notifier);
    c.dispose();
    await n.loaded;
  });

  group('快捷键', () {
    final j = LogicalKeyboardKey.keyJ.keyId, k = LogicalKeyboardKey.keyK.keyId;

    /// Opens and waits until it is read.
    Future<ProviderContainer> openKeys(String saved) async {
      final c = open({'keybindings_v1': saved});
      c.read(keybindingServiceProvider);
      await pumpEventQueue();
      return c;
    }

    Future<Object?> onDisk() async => (await SharedPreferences.getInstance()).get('keybindings_v1');

    test('一项读不出：那一项用默认键，别的照旧，改一个键之后也还在', () async {
      final c = await openKeys(jsonEncode({'rate1': j, 'rate2': 'Ctrl+2', 'enterCrop': null, 'flagPick': 1.5, '别的': []}));
      final keys = c.read(keybindingServiceProvider.notifier);
      expect(keys.keyFor(AppAction.rate1), LogicalKeyboardKey.keyJ);
      expect(keys.keyFor(AppAction.enterCrop), isNull, reason: '清掉的还是空着');
      expect(keys.keyFor(AppAction.rate2), LogicalKeyboardKey.digit2);
      expect(keys.keyFor(AppAction.flagPick), LogicalKeyboardKey.keyP);

      await keys.setBinding(AppAction.rate3, LogicalKeyboardKey.keyK);
      final saved = jsonDecode(await onDisk() as String) as Map<String, dynamic>;
      expect((saved['rate1'], saved['rate3'], saved['enterCrop']), (j, k, null));
    });

    test('整份读不出：用默认键；只打开、关掉时存着的原样还在', () async {
      const damaged = '{"rate1": 10';
      final c = await openKeys(damaged);
      expect(c.read(keybindingServiceProvider).bindings, kDefaultBindings);
      c.dispose();
      await pumpEventQueue();
      expect(await onDisk(), damaged);
    });
  });

  test('水印：读不出的几项用默认值，别的照读；数收进滑块的范围', () {
    const mine = WatermarkConfig(borderWidth: 40, logoBrand: 'sony', customExifText: '文字', fontWeightIndex: 4);
    final json = mine.toJson();
    expect(WatermarkConfig.fromJson({...json, 'backgroundType': '以后才有的一种', 'showExif': 'yes', 'fontSize': const []}), mine);
    expect(WatermarkConfig.fromJson(json), mine);

    const huge = 1e300;
    final far = WatermarkConfig.fromJson({
      ...json,
      for (final key in json.keys)
        if (json[key] is num && key != 'version' && key != 'backgroundColor') key: huge,
      'enabledExifFields': const ['iso', '没有这一项', 3],
    });
    expect(far.enabledExifFields, {ExifField.iso});
    expect((far.borderWidth, far.fontSize, far.fontWeightIndex, far.textPadding), (200.0, 36.0, 4, 60.0));
    expect(WatermarkConfig.fromJson({...json, 'fontWeightIndex': -huge, 'fontSize': 0}).fontSize, 8);
  });
}
