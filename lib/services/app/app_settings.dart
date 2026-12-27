import 'package:shared_preferences/shared_preferences.dart';

// General settings of the app.
class AppSettings {
  static const _kExportConcurrency = 'export_concurrency';

  /// Number of concurrent exports, 1–4. Defaults to 1.
  static Future<int> getExportConcurrency() async {
    final p = await SharedPreferences.getInstance();
    return (p.getInt(_kExportConcurrency) ?? 1).clamp(1, 4);
  }

  static Future<void> setExportConcurrency(int value) async {
    final p = await SharedPreferences.getInstance();
    await p.setInt(_kExportConcurrency, value.clamp(1, 4));
  }
}
