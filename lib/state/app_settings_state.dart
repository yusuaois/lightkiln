import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../render/export/export_template.dart';
import '../render/export/exporter.dart';
import '../services/photos/photo_saver.dart';
import 'icon_style_state.dart';
import 'image/image_cache_state.dart';
import 'raw_merge_state.dart';
import 'render/quality_state.dart';
import 'stored_setting.dart';
import 'tether/tether_state.dart';
import 'theme_state.dart';
import 'tools/sr_state.dart';
import 'tools/stroke_smoothing_state.dart';
import 'watermark/watermark_state.dart';

/// Save edits automatically.
final sidecarEnabledProvider = NotifierProvider<StoredSetting<bool>, bool>(() => StoredSetting('sidecar_enabled', true));

/// Default folder for tethered photos.
final tetherFolderProvider = NotifierProvider<StoredSetting<String?>, String?>(
  () => StoredSetting('tether_default_folder', null),
);

/// Format of the last export.
final exportFormatProvider = NotifierProvider<StoredSetting<ExportFormat>, ExportFormat>(
  () => StoredSetting.ofEnum('export_format', ExportFormat.values, ExportFormat.png),
);

/// Folder of the last export.
final exportFolderProvider = NotifierProvider<StoredSetting<String?>, String?>(
  () => StoredSetting('export_folder', null),
);

/// Export into the photo library where there is one ([PhotoSaver.supported]), not into a folder.
final exportToPhotosProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('export_to_photos', true),
);

final exportTemplateProvider = NotifierProvider<StoredSetting<String>, String>(
  () => StoredSetting(
    'export_template',
    ExportTemplate.defaultTemplate,
    decode: (raw) => raw is String && raw.isNotEmpty ? raw : null,
  ),
);

/// Where photos were picked last: an album, `folder:` with a path, or empty for all photos.
final photoSourceProvider = NotifierProvider<StoredSetting<String>, String>(() => StoredSetting('photo_source', ''));

/// Unfinished text of a problem report.
final feedbackDraftProvider = NotifierProvider<StoredSetting<String>, String>(() => StoredSetting('feedback_draft', ''));

/// Exit without asking.
final skipExitConfirmProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('skip_exit_confirm', false),
);

/// Check for a new version at startup.
final updateCheckOnStartProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('update_check_on_start', true),
);

/// Whether the first-run tour was shown. Setting it to false shows the tour again.
final tourSeenProvider = NotifierProvider<StoredSetting<bool>, bool>(() => StoredSetting('tour_seen', false));

final preserveHistoryProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('preserve_history', true),
);

/// Check the lens database at startup and download a newer one.
final lensfunAutoUpdateProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('lensfun_auto_update', false),
);

/// Loads the settings needed before the app starts.
Future<void> loadSettings(ProviderContainer container) => Future.wait([
  for (final NotifierProvider<StoredSetting<Object?>, Object?> setting in [
    sidecarEnabledProvider,
    tetherFolderProvider,
    exportFormatProvider,
    exportFolderProvider,
    exportToPhotosProvider,
    exportTemplateProvider,
    photoSourceProvider,
    rawMergeDngProvider,
    rawMergeDeghostProvider,
    rawMergeAutoProvider,
    feedbackDraftProvider,
    skipExitConfirmProvider,
    updateCheckOnStartProvider,
    tourSeenProvider,
    preserveHistoryProvider,
    lensfunAutoUpdateProvider,
    importModeProvider,
    previewQualityProvider,
    exportQualityProvider,
    imageCacheCapacityProvider,
    dynamicColorEnabledProvider,
    seedColorProvider,
    watermarkConfigProvider,
    srPaceProvider,
    strokeSmoothingProvider,
  ])
    container.read(setting.notifier).loaded,
  // On Android only the settings page needs it.
  if (defaultTargetPlatform == TargetPlatform.windows) container.read(iconStyleProvider.notifier).loaded,
]);

/// Stylus mode. When on, fingers do not paint with the local adjustment and retouch tools but only
/// pan and zoom, while the stylus and the mouse paint. When off, all of them paint.
///
/// [prompted]: the hint for the first use of a stylus is done, either shown or made obsolete by the
/// user changing the switch. After that there is no hint and no automatic change.
@immutable
class StylusModeState {
  final bool enabled;
  final bool prompted;
  const StylusModeState({this.enabled = false, this.prompted = false});

  @override
  bool operator ==(Object other) => other is StylusModeState && other.enabled == enabled && other.prompted == prompted;

  @override
  int get hashCode => Object.hash(enabled, prompted);
}

final stylusModeProvider = NotifierProvider<StylusModeNotifier, StylusModeState>(StylusModeNotifier.new);

class StylusModeNotifier extends Notifier<StylusModeState> {
  static const _kEnabled = 'stylus_mode';
  static const _kPrompted = 'stylus_mode_prompted';
  Future<void>? _loaded;

  /// Changed before loading finished ([set], [penSeen]): the stored value must not overwrite it.
  bool _changed = false;

  /// Completes when the stored value is loaded, also after a failure, which leaves the default.
  Future<void> get loaded => _loaded ?? Future.value();

  @override
  StylusModeState build() {
    _loaded = _load();
    return const StylusModeState();
  }

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final enabled = p.getBool(_kEnabled), prompted = p.getBool(_kPrompted);
      if ((enabled != null || prompted != null) && !_changed && ref.mounted) {
        state = StylusModeState(enabled: enabled ?? false, prompted: prompted ?? false);
      }
    } catch (e) {
      debugPrint('[Settings] failed to load stylus mode, defaulting to off: $e');
    }
  }

  /// Set by the user. The first use of a stylus then neither shows the hint nor turns the mode on.
  Future<void> set(bool v) => _save(StylusModeState(enabled: v, prompted: true));

  /// Handles an event from a stylus (hover or down).
  ///
  /// The first time it turns stylus mode on and returns true, and the caller shows the hint.
  /// Otherwise it changes nothing and returns false. Decides only after loading.
  Future<bool> penSeen() async {
    await loaded;
    if (!ref.mounted || state.prompted) return false;
    await _save(const StylusModeState(enabled: true, prompted: true));
    return true;
  }

  Future<void> _save(StylusModeState s) async {
    _changed = true;
    state = s;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_kEnabled, s.enabled);
      await p.setBool(_kPrompted, s.prompted);
    } catch (e) {
      debugPrint('[Settings] failed to save stylus mode: $e');
    }
  }
}
