import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../render/export/export_template.dart';
import '../render/export/exporter.dart';
import 'image/image_cache_state.dart';
import 'raw_merge_state.dart';
import 'render/quality_state.dart';
import 'stored_setting.dart';
import 'tether/tether_state.dart';
import 'theme_state.dart';
import 'tools/sr_state.dart';
import 'tools/stroke_smoothing_state.dart';
import 'watermark/watermark_state.dart';

/// 自动保存编辑
final sidecarEnabledProvider = NotifierProvider<StoredSetting<bool>, bool>(() => StoredSetting('sidecar_enabled', true));

/// 联机拍摄默认存到的文件夹
final tetherFolderProvider = NotifierProvider<StoredSetting<String?>, String?>(
  () => StoredSetting('tether_default_folder', null),
);

/// 上次导出的格式
final exportFormatProvider = NotifierProvider<StoredSetting<ExportFormat>, ExportFormat>(
  () => StoredSetting.ofEnum('export_format', ExportFormat.values, ExportFormat.png),
);

/// 上次导出到的文件夹
final exportFolderProvider = NotifierProvider<StoredSetting<String?>, String?>(
  () => StoredSetting('export_folder', null),
);

final exportTemplateProvider = NotifierProvider<StoredSetting<String>, String>(
  () => StoredSetting(
    'export_template',
    ExportTemplate.defaultTemplate,
    decode: (raw) => raw is String && raw.isNotEmpty ? raw : null,
  ),
);

/// 反馈问题写到一半的字
final feedbackDraftProvider = NotifierProvider<StoredSetting<String>, String>(() => StoredSetting('feedback_draft', ''));

/// 退出时不再询问
final skipExitConfirmProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('skip_exit_confirm', false),
);

/// 启动时查有没有新版本
final updateCheckOnStartProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('update_check_on_start', true),
);

final preserveHistoryProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('preserve_history', true),
);

/// 启动时检查镜头库，有新的就下载
final lensfunAutoUpdateProvider = NotifierProvider<StoredSetting<bool>, bool>(
  () => StoredSetting('lensfun_auto_update', false),
);

/// 启动时先读完的设置
Future<void> loadSettings(ProviderContainer container) => Future.wait([
  for (final NotifierProvider<StoredSetting<Object?>, Object?> setting in [
    sidecarEnabledProvider,
    tetherFolderProvider,
    exportFormatProvider,
    exportFolderProvider,
    exportTemplateProvider,
    rawMergeDngProvider,
    rawMergeDeghostProvider,
    rawMergeAutoProvider,
    feedbackDraftProvider,
    skipExitConfirmProvider,
    updateCheckOnStartProvider,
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
]);

/// 触控笔模式。开着时画面上的局部调整、修饰工具里手指不画（只移动、缩放画面），笔落下即画，鼠标照常；关着时手指、
/// 鼠标、笔都能画。[prompted]：第一次用笔时的提示已经处理过——提示过一次，或者用户在那之前自己拨过开关；之后不再
/// 提示、不再自动改开关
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

  /// 读完之前改过（[set]、[penSeen]）：读回来的旧值不再盖上去
  bool _changed = false;

  /// 保存的偏好读完时完成（读失败也算完成，按默认值）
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
      debugPrint('[Settings] 读取「触控笔模式」失败，按默认值「关」：$e');
    }
  }

  /// 用户拨开关：之后第一次用笔不再提示、不再自动打开
  Future<void> set(bool v) => _save(StylusModeState(enabled: v, prompted: true));

  /// 收到了笔的事件（悬停或落下）。还没提示过（偏好读完才判断）：打开触控笔模式，返回 true，由调用方提示一次；
  /// 否则什么都不改，返回 false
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
      debugPrint('[Settings] 保存「触控笔模式」失败：$e');
    }
  }
}
