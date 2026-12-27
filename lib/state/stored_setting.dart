import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A setting stored in the preferences: starts with its default and takes the stored value once
/// loaded ([loaded]), unless it was changed before.
///
/// `loadSettings` loads them before the UI appears. `decode` turns a stored value into a setting;
/// null or an exception mean the default. `encode` is the reverse; null stores nothing. `normalize`
/// is applied to loaded and new values.
class StoredSetting<T> extends Notifier<T> {
  StoredSetting(this._key, this._fallback, {T? Function(Object raw)? decode, Object? Function(T v)? encode, T Function(T v)? normalize})
    : _decode = decode ?? ((raw) => raw as T),
      _encode = encode ?? ((v) => v),
      _normalize = normalize ?? ((v) => v);

  /// An enum, stored by name.
  static StoredSetting<T> ofEnum<T extends Enum>(String key, List<T> values, T fallback) => StoredSetting(
    key,
    fallback,
    decode: (raw) => values.byName(raw as String),
    encode: (v) => v.name,
  );

  final String _key;
  final T _fallback;
  final T? Function(Object raw) _decode;
  final Object? Function(T v) _encode;
  final T Function(T v) _normalize;

  Future<void>? _loaded;
  bool _changed = false;

  /// Completes when loaded, also after a failure, which leaves the default.
  Future<void> get loaded => _loaded ?? Future.value();

  @override
  T build() {
    _loaded = _load();
    return _fallback;
  }

  Future<void> _load() async {
    try {
      final raw = (await SharedPreferences.getInstance()).get(_key);
      final v = raw == null ? null : _decode(raw);
      if (v != null && !_changed) state = _normalize(v);
    } catch (e) {
      debugPrint('[Settings] failed to load $_key, using the default: $e');
    }
  }

  Future<void> set(T v) async {
    _changed = true;
    state = _normalize(v);
    try {
      final raw = _encode(state);
      final p = await SharedPreferences.getInstance();
      await switch (raw) {
        null => p.remove(_key),
        bool() => p.setBool(_key, raw),
        int() => p.setInt(_key, raw),
        double() => p.setDouble(_key, raw),
        _ => p.setString(_key, raw as String),
      };
    } catch (e) {
      debugPrint('[Settings] failed to save $_key: $e');
    }
  }
}
