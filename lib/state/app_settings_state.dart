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
