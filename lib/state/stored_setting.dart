import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 存在偏好里的一项设置：先是默认值，读完换成存着的（[loaded]）；读完之前改过的，读回来的旧值不再盖上去。
///
/// 应用启动时先把它们读完再出界面（`loadSettings`），所以界面上第一次用到的就是存着的值。[decode]：偏好里的值 → 设置，
/// 认不出时返回 null 或抛异常（都按默认值）；[encode] 反过来，返回 null 就是不存。[normalize]：读到的、新设的都先过一遍
class StoredSetting<T> extends Notifier<T> {
  StoredSetting(this._key, this._fallback, {T? Function(Object raw)? decode, Object? Function(T v)? encode, T Function(T v)? normalize})
    : _decode = decode ?? ((raw) => raw as T),
      _encode = encode ?? ((v) => v),
      _normalize = normalize ?? ((v) => v);

  /// 枚举，存名字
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

  /// 读完时完成（读失败也算完成，按默认值）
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
      debugPrint('[Settings] 读取 $_key 失败，按默认值：$e');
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
      debugPrint('[Settings] 保存 $_key 失败：$e');
    }
  }
}
