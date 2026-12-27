import 'package:shared_preferences/shared_preferences.dart';
import 'ai_providers.dart';

class AISettings {
  static const _kProvider = 'ai_provider';
  static const _kMaxEdge = 'ai_max_edge';
  static const _kAutoAI = 'ai_auto_tether';

  static String _keyOfId(String id) => 'ai_key_$id';
  static String _modelOfId(String id) => 'ai_model_$id';
  static String _endpointOfId(String id) => 'ai_endpoint_$id';

  static const defaultMaxEdge = 1568;
  // Must match the first entry of AIProviderPreset.all.
  static const _defaultProviderId = 'anthropic';

  // ---- Provider ----

  static Future<String> getProvider() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_kProvider);
    if (raw == null) return _defaultProviderId;

    if (AIProviderPreset.safeById(raw) != null) return raw;

    return _defaultProviderId;
  }

  static Future<void> setProvider(String id) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kProvider, id);
  }

  // API Key

  /// Key of provider [pid], or of the selected one.
  static Future<String?> getApiKey([String? pid]) async {
    final id = pid ?? await getProvider();
    final p = await SharedPreferences.getInstance();
    return p.getString(_keyOfId(id));
  }

  static Future<void> setApiKey(String pid, String? key) async {
    final p = await SharedPreferences.getInstance();
    if (key == null || key.isEmpty) {
      await p.remove(_keyOfId(pid));
    } else {
      await p.setString(_keyOfId(pid), key);
    }
  }

  // Model

  static Future<String> getModel([String? pid]) async {
    final preset = AIProviderPreset.byId(pid ?? await getProvider());
    final p = await SharedPreferences.getInstance();
    final saved = p.getString(_modelOfId(preset.id));
    return saved == null || preset.replacedModels.contains(saved) ? preset.defaultModelId : saved;
  }

  /// The default itself isn't saved, so that it follows later versions.
  static Future<void> setModel(String pid, String model) async {
    final p = await SharedPreferences.getInstance();
    if (model == AIProviderPreset.byId(pid).defaultModelId) {
      await p.remove(_modelOfId(pid));
    } else {
      await p.setString(_modelOfId(pid), model);
    }
  }

  // Endpoint (per-preset, falls back to preset default)

  static Future<String> getEndpoint([String? pid]) async {
    final id = pid ?? await getProvider();
    final preset = AIProviderPreset.byId(id);
    final p = await SharedPreferences.getInstance();
    return p.getString(_endpointOfId(id)) ?? preset.defaultEndpoint ?? '';
  }

  static Future<void> setEndpoint(String pid, String url) async {
    final p = await SharedPreferences.getInstance();
    if (url.isEmpty) {
      await p.remove(_endpointOfId(pid));
    } else {
      await p.setString(_endpointOfId(pid), url);
    }
  }

  /// Every stored key and custom endpoint. None may appear in an exported log.
  static Future<({List<String> keys, List<String> endpoints})> secrets() async {
    final p = await SharedPreferences.getInstance();
    final defaults = {for (final preset in AIProviderPreset.all) preset.defaultEndpoint};
    List<String> all(String prefix) => [
      for (final k in p.getKeys())
        if (k.startsWith(prefix) && p.get(k) is String) p.getString(k)!,
    ];
    return (
      keys: all(_keyOfId('')),
      endpoints: [for (final e in all(_endpointOfId(''))) if (!defaults.contains(e)) e],
    );
  }

  // Max edge

  static Future<int> getMaxEdge() async {
    final p = await SharedPreferences.getInstance();
    return p.getInt(_kMaxEdge) ?? defaultMaxEdge;
  }

  static Future<void> setMaxEdge(int v) async {
    final p = await SharedPreferences.getInstance();
    await p.setInt(_kMaxEdge, v.clamp(512, 4096));
  }

  // Auto AI

  static Future<bool> getAutoAI() async {
    final p = await SharedPreferences.getInstance();
    return p.getBool(_kAutoAI) ?? false;
  }

  static Future<void> setAutoAI(bool v) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(_kAutoAI, v);
  }
}
