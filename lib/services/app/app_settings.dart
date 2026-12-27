import 'package:shared_preferences/shared_preferences.dart';

// 软件通用设置
class AppSettings {
  static const _kExportConcurrency = 'export_concurrency';

  /// 并发导出数（1-4，默认 1）
  static Future<int> getExportConcurrency() async {
    final p = await SharedPreferences.getInstance();
    return (p.getInt(_kExportConcurrency) ?? 1).clamp(1, 4);
  }

  static Future<void> setExportConcurrency(int value) async {
    final p = await SharedPreferences.getInstance();
    await p.setInt(_kExportConcurrency, value.clamp(1, 4));
  }
}
