import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../render/export/export_template.dart';
import '../services/app/app_settings.dart';

final sidecarEnabledProvider = NotifierProvider<SidecarEnabledNotifier, bool>(
  SidecarEnabledNotifier.new,
);
final tetherFolderProvider = NotifierProvider<TetherFolderNotifier, String?>(
  TetherFolderNotifier.new,
);
final exportTemplateProvider = NotifierProvider<ExportTemplateNotifier, String>(
  ExportTemplateNotifier.new,
);

class TetherFolderNotifier extends Notifier<String?> {
  @override
  String? build() {
    AppSettings.getTetherFolder().then((v) {
      if (ref.mounted) state = v;
    });
    return null;
  }

  Future<void> set(String? path) async {
    state = path;
    await AppSettings.setTetherFolder(path);
  }

  Future<void> clear() => set(null);
}

final skipExitConfirmProvider = NotifierProvider<SkipExitConfirmNotifier, bool>(
  SkipExitConfirmNotifier.new,
);

class SkipExitConfirmNotifier extends Notifier<bool> {
  static const _key = 'skip_exit_confirm';

  @override
  bool build() {
    _load();
    return false; // 默认每次询问
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final v = p.getBool(_key);
    if (v != null) state = v;
  }

  Future<void> set(bool v) async {
    state = v;
    final p = await SharedPreferences.getInstance();
    await p.setBool(_key, v);
  }
}

class SidecarEnabledNotifier extends Notifier<bool> {
  static const _key = 'sidecar_enabled';
  Future<void>? _loaded;

  /// 保存的偏好读完时完成（读失败也算完成，按默认值「开」）。
  ///
  /// [build] 先返回默认值，偏好是异步读回来的，在这之前读到的开关不一定是用户设置的值。
  /// 按开关决定读不读文件的地方（导入时的 [SidecarSyncNotifier.load]）要先等它：
  /// 以前关掉自动保存后重启，第一次导入的第一个文件仍然读了 sidecar（S8 B5）
  Future<void> get loaded => _loaded ?? Future.value();

  @override
  bool build() {
    _loaded = _load();
    return true; // 默认开
  }

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final v = p.getBool(_key);
      if (v != null && ref.mounted) state = v;
    } catch (e) {
      debugPrint('[Settings] 读取「自动保存编辑」失败，按默认值「开」：$e');
    }
  }

  Future<void> set(bool v) async {
    state = v;
    final p = await SharedPreferences.getInstance();
    await p.setBool(_key, v);
  }
}

class ExportTemplateNotifier extends Notifier<String> {
  @override
  String build() {
    _load();
    return ExportTemplate.defaultTemplate; // '{name}_edited'
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString('export_template');
    if (v != null && v.isNotEmpty) state = v;
  }

  Future<void> set(String v) async {
    state = v;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('export_template', v);
  }
}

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

final preserveHistoryProvider = NotifierProvider<PreserveHistoryNotifier, bool>(
  PreserveHistoryNotifier.new,
);

class PreserveHistoryNotifier extends Notifier<bool> {
  static const _key = 'preserve_history';

  @override
  bool build() {
    _load();
    return true; // 默认保留历史
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final v = p.getBool(_key);
    if (v != null) state = v;
  }

  Future<void> set(bool v) async {
    state = v;
    final p = await SharedPreferences.getInstance();
    await p.setBool(_key, v);
  }
}
